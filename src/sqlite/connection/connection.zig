//! Engine facade: `Connection` runs SQL against file-backed schemas.
const std = @import("std");
const DatabaseFile = @import("../storage/file.zig").DatabaseFile;
const image = @import("../storage/image.zig");
const sqliteImage = @import("../storage/sqlite_image.zig");
const Schema = @import("../catalog/schema.zig").Schema;
const Table = @import("../catalog/schema.zig").Table;
const Column = @import("../catalog/schema.zig").Column;
const View = @import("../catalog/schema.zig").View;
const Index = @import("../catalog/schema.zig").Index;
const Trigger = @import("../catalog/schema.zig").Trigger;
const Value = @import("../vm/value.zig").Value;
const ast = @import("../sql/ast.zig");
const Parser = @import("../sql/parser.zig").Parser;
const Prepared = @import("statement.zig").Statement;
pub const Result = @import("result.zig").Result;
const DynamicColumn = @import("../dsl/column.zig").DynamicColumn;
const ExcludedColumn = @import("../dsl/column.zig").ExcludedColumn;
const Builder = @import("../dsl/query_builder.zig").Builder;
const Query = @import("../dsl/query_builder.zig").Query;
const DynamicQuery = @import("../dsl/query_builder.zig").DynamicQuery;
const DynamicTable = @import("../dsl/dynamic.zig").DynamicTable;
const SchemaHandle = @import("../dsl/dynamic.zig").SchemaHandle;
const keys = @import("../dsl/keys.zig");
const scopeMod = @import("../dsl/scope.zig");
const planner = @import("../plan/planner.zig");
const exprEvaluator = @import("../sql/expr.zig");
const functions = @import("../sql/functions.zig");
const limits = @import("../sql/limits.zig");
const coerce = @import("../sql/coerce.zig");
const patternLib = @import("pattern.zig");
const compareBridge = @import("compare.zig");
const fkActions = @import("fk_actions.zig");
const conflicts = @import("conflicts.zig");
const Compiler = @import("../vm/compiler.zig").Compiler;

const maxTriggerDepth: usize = 64;

const Savepoint = struct { name: []u8, schema: Schema, tempSchema: Schema, attached: std.ArrayList(AttachedBackup) };
const AttachedDb = struct { name: []u8, file: DatabaseFile, store: Schema };
const AttachedBackup = struct { name: []u8, store: Schema };
/// One table's pre-statement image (plus sqlite_sequence's), for the
/// scoped statement snapshot. `table`/`sequence` are owned clones whose
/// ownership moves back into the store on restore.
const ScopedBackup = struct { table: *Table, sequence: ?*Table = null };
const SchemaRef = union(enum) { main, temp, attached: usize };
const OuterRow = struct { table: *const Table, alias: ?[]const u8 = null, values: []const Value, prev: ?*const OuterRow = null };
const JoinSegment = struct { table: *const Table, alias: ?[]const u8, values: []const Value };
const JoinRow = struct { segments: []JoinSegment, frames: []OuterRow };
const ChainMergePair = struct { seg: usize, left: usize, right: usize };
const ChainMerge = struct { pairs: []ChainMergePair, droppedRight: []bool };
const MergeMember = struct { seg: usize, col: usize };
const MergedGroup = struct { name: []const u8, members: std.ArrayList(MergeMember) };

/// Open database handle owning the file, schemas, and transaction state.
/// See module docs for the full ownership contract. Sections below group the
/// implementation: lifecycle/persistence, schema resolution, raw execution,
/// DSL bridges, DDL/DML, transactions/savepoints, PRAGMAs, and query
/// evaluation (expression, SELECT/JOIN, compounds, triggers, FK actions).
/// Private helpers document their own invariants; public entry points carry
/// `///` docs stating ownership, errors, and SQLite notes.
pub const Connection = struct {
    /// Allocator for schemas, snapshots, AST copies, and owned results.
    /// Must outlive the connection; results cloned from it dangle after close.
    allocator: std.mem.Allocator,
    /// Backing database file (main schema). Closed by `close`.
    file: DatabaseFile,
    /// Main-schema catalog (tables/indexes/views/triggers + rows).
    store: Schema,
    /// TEMP-schema catalog, invisible to file persistence and ATTACH peers.
    tempStore: Schema,
    /// ATTACHed databases in order; each owns its file + catalog.
    attached: std.ArrayList(AttachedDb) = .empty,
    /// Transaction-level schema snapshots (rollback restores them).
    backup: ?Schema = null,
    tempBackup: ?Schema = null,
    attachedBackup: std.ArrayList(AttachedBackup) = .empty,
    /// Per-statement atomic snapshots for constraint-rollback paths.
    statementBackup: ?Schema = null,
    tempStatementBackup: ?Schema = null,
    attachedStatementBackup: std.ArrayList(AttachedBackup) = .empty,
    inAtomicStatement: bool = false,
    /// Optional scoped statement snapshot: just the one table a statement
    /// writes (plus sqlite_sequence), cloned before it runs and put back
    /// on abort — the cheap path when `statementBackup` is null but this
    /// is set. See `beginStatementAtomicTable`.
    statementScopedBackup: ?ScopedBackup = null,
    /// Cumulative nanoseconds spent cloning stores for snapshots, and
    /// encoding images for persist. Diagnostic counters for the
    /// `NORSA_SQLITE_TIMING` report in sqlite_db; always maintained
    /// (two clock reads per snapshot/persist) because they are the only
    /// way to see where write latency goes.
    timing_clone_ns: i64 = 0,
    timing_encode_ns: i64 = 0,
    timing_clone_calls: usize = 0,
    timing_persist_calls: usize = 0,
    /// Active CTE names (recursion guard); trigger recursion state follows.
    activeCtes: std.ArrayList([]const u8) = .empty,
    recursiveTriggers: bool = false,
    /// `PRAGMA case_sensitive_like`: byte-exact LIKE matching (operator and
    /// function forms); default folds ASCII case like the reference.
    caseSensitiveLike: bool = false,
    triggerStack: std.ArrayList([]const u8) = .empty,
    /// FOR EACH STATEMENT trigger names already fired in the current statement.
    statementTriggersFired: std.ArrayList([]const u8) = .empty,
    /// True inside BEGIN..COMMIT; savepoints nest inside it.
    transactionActive: bool = false,
    savepoints: std.ArrayList(Savepoint),
    /// SQLite-compatible status: last rowid / changes / total changes.
    lastRowid: i64 = 0,
    lastChanges: i64 = 0,
    totalChanges: i64 = 0,
    /// Diagnostics + PRAGMA-backed settings (cache_size, synchronous, ...).
    parseCount: usize = 0,
    cacheSize: i32 = -2000,
    synchronousLevel: u8 = 2,
    busyTimeout: u32 = 0,
    lockingModeExclusive: bool = false,
    autoVacuum: u8 = 0,

    /// Opens a database at `path`, creating it when absent.
    ///
    /// The returned handle owns the file and all schema state; call `close`
    /// exactly once. Reopens persisted images (native payload or SQLite file
    /// bytes); invalid images fail with `InvalidHeader`/decode errors.
    /// Opens a database with automatic safe copies on or off.
    ///
    /// The flag lives on the file handle: every later write copies its image
    /// to `<db-dir>/backups/` when it is on. `open` is the on-path: callers
    /// that never mention copies keep the safe default.
    pub fn openBackups(allocator: std.mem.Allocator, path: []const u8, backups: bool) !*Connection {
        const conn = try open(allocator, path);
        conn.file.backupsEnabled = backups;
        return conn;
    }

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !*Connection {
        const connection = try allocator.create(Connection);
        const file = DatabaseFile.open(allocator, path) catch |err| {
            allocator.destroy(connection);
            return err;
        };
        connection.* = .{ .allocator = allocator, .file = file, .store = Schema.init(allocator), .tempStore = Schema.init(allocator), .savepoints = .empty };
        errdefer connection.close();
        if (try connection.file.readPayload()) |payload| {
            defer allocator.free(payload);
            const decoded = try image.decode(allocator, payload);
            connection.store.deinit();
            connection.store = decoded;
            try connection.persist();
        } else {
            const bytes = try connection.file.readImage();
            defer allocator.free(bytes);
            // Decode every valid SQLite image. Page 1 of the schema can be a
            // leaf table page (0x0d) or an interior table page (0x05), and a
            // file this code cannot decode must fail instead of silently
            // opening as an empty database that later overwrites the file.
            const decoded = try sqliteImage.decode(allocator, bytes);
            connection.store.deinit();
            connection.store = decoded;
        }
        return connection;
    }

    /// Closes the handle: rolls back an open transaction, persists schemas,
    /// frees snapshots, temp/attached state, and the file, then destroys the
    /// handle. Never use the connection afterwards; owned `Result`s dangle.
    pub fn close(self: *Connection) void {
        self.closeInternal(true);
    }

    /// Closes a handle whose in-memory image is being discarded because the
    /// file changed in another process. Unlike `close`, this never writes the
    /// stale image back over the newer file.
    pub fn closeDiscarding(self: *Connection) void {
        self.closeInternal(false);
    }

    /// True while a transaction (or savepoint inside one) is open.
    pub fn hasActiveTransaction(self: *const Connection) bool {
        return self.transactionActive;
    }

    /// True when another process has committed a newer image to the file.
    /// SQLite increments the 32-bit change counter in the header on every
    /// commit, and `DatabaseFile` keeps the value it last read or wrote.
    pub fn changedOnDisk(self: *Connection) bool {
        if (self.transactionActive) return false;
        var bytes: [4]u8 = undefined;
        const io = self.file.threaded.io();
        const n = self.file.file.readPositional(io, &.{bytes[0..]}, 24) catch return true;
        if (n != bytes.len) return true;
        return std.mem.readInt(u32, &bytes, .big) != self.file.changeCounter;
    }

    fn closeInternal(self: *Connection, persist_now: bool) void {
        if (self.transactionActive) {
            self.rollback() catch {};
        }
        if (persist_now) self.persist() catch {};
        if (self.backup) |*backup| backup.deinit();
        if (self.tempBackup) |*backup| backup.deinit();
        self.deinitAttachedBackup(&self.attachedBackup);
        self.freeScopedBackup();
        if (self.statementBackup) |*backup| backup.deinit();
        if (self.tempStatementBackup) |*backup| backup.deinit();
        self.deinitAttachedBackup(&self.attachedStatementBackup);
        self.activeCtes.deinit(self.allocator);
        self.triggerStack.deinit(self.allocator);
        for (self.statementTriggersFired.items) |key| self.allocator.free(key);
        self.statementTriggersFired.deinit(self.allocator);
        self.clearSavepoints();
        self.savepoints.deinit(self.allocator);
        self.store.deinit();
        self.tempStore.deinit();
        for (self.attached.items) |*db| {
            db.store.deinit();
            db.file.close();
            self.allocator.free(db.name);
        }
        self.attached.deinit(self.allocator);
        self.file.close();
        self.allocator.destroy(self);
    }

    fn persist(self: *Connection) !void {
        try self.persistSchema(&self.file, &self.store);
        for (self.attached.items) |*db| try self.persistSchema(&db.file, &db.store);
    }

    fn persistSchema(self: *Connection, file: *DatabaseFile, store: *Schema) !void {
        const encode_start = std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds;
        const bytes = try sqliteImage.encodeWithPageSize(self.allocator, store, file.pageSize);
        self.timing_encode_ns += @intCast(std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds - encode_start);
        self.timing_persist_calls += 1;
        defer self.allocator.free(bytes);
        if (self.synchronousLevel >= 2) try file.syncImage(bytes) else try file.writeImage(bytes);
        if (self.synchronousLevel >= 3) try file.file.sync(file.threaded.io());
    }

    fn clearAttachedBackup(self: *Connection, backups: *std.ArrayList(AttachedBackup)) void {
        for (backups.items) |*item| {
            self.allocator.free(item.name);
            item.store.deinit();
        }
        backups.clearRetainingCapacity();
    }

    fn deinitAttachedBackup(self: *Connection, backups: *std.ArrayList(AttachedBackup)) void {
        self.clearAttachedBackup(backups);
        backups.deinit(self.allocator);
    }

    fn snapshotAttached(self: *Connection, backups: *std.ArrayList(AttachedBackup)) !void {
        for (self.attached.items) |db| {
            const ownedName = try self.allocator.dupe(u8, db.name);
            errdefer self.allocator.free(ownedName);
            var cloned = try db.store.clone();
            errdefer cloned.deinit();
            try backups.append(self.allocator, .{ .name = ownedName, .store = cloned });
        }
    }

    fn restoreAttached(self: *Connection, backups: *std.ArrayList(AttachedBackup)) void {
        for (self.attached.items) |*db| {
            for (backups.items) |*item| {
                if (!std.ascii.eqlIgnoreCase(item.name, db.name)) continue;
                db.store.deinit();
                db.store = item.store;
                item.store = Schema.init(self.allocator);
            }
        }
        self.clearAttachedBackup(backups);
    }

    fn snapshotSchemas(self: *Connection) !void {
        const clone_start = std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds;
        defer {
            self.timing_clone_ns += @intCast(std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds - clone_start);
            self.timing_clone_calls += 1;
        }
        self.backup = try self.store.clone();
        errdefer {
            if (self.backup) |*backup| backup.deinit();
            self.backup = null;
        }
        self.tempBackup = try self.tempStore.clone();
        errdefer {
            if (self.tempBackup) |*backup| backup.deinit();
            self.tempBackup = null;
        }
        try self.snapshotAttached(&self.attachedBackup);
    }

    fn restoreSchemas(self: *Connection) void {
        self.store.deinit();
        self.store = self.backup.?;
        self.backup = null;
        self.tempStore.deinit();
        self.tempStore = self.tempBackup.?;
        self.tempBackup = null;
        self.restoreAttached(&self.attachedBackup);
    }

    fn clearSchemaBackups(self: *Connection) void {
        if (self.backup) |*backup| backup.deinit();
        self.backup = null;
        if (self.tempBackup) |*backup| backup.deinit();
        self.tempBackup = null;
        self.clearAttachedBackup(&self.attachedBackup);
    }

    fn snapshotStatementSchemas(self: *Connection) !void {
        const clone_start = std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds;
        defer {
            self.timing_clone_ns += @intCast(std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds - clone_start);
            self.timing_clone_calls += 1;
        }
        self.statementBackup = try self.store.clone();
        errdefer {
            if (self.statementBackup) |*backup| backup.deinit();
            self.statementBackup = null;
        }
        self.tempStatementBackup = try self.tempStore.clone();
        errdefer {
            if (self.tempStatementBackup) |*backup| backup.deinit();
            self.tempStatementBackup = null;
        }
        try self.snapshotAttached(&self.attachedStatementBackup);
    }

    /// Whether a statement snapshot may clone only `target`: that
    /// table's writes (and therefore its rollback needs) stay within it
    /// when it has no triggers, is not a foreign-key child, and is not
    /// referenced as a foreign-key parent — triggers and FKs elsewhere
    /// in the schema cannot fire from a statement that writes only this
    /// table, so they don't block scoping. Temp/attached stores must be
    /// empty so no cross-store write is possible either.
    fn scopedSnapshotEligible(self: *Connection, target: []const u8) bool {
        if (self.statementBackup != null or self.statementScopedBackup != null) return false;
        if (self.tempStore.tables.items.len > 0) return false;
        if (self.attached.items.len > 0) return false;
        for (self.store.triggers.items) |trigger| {
            if (std.ascii.eqlIgnoreCase(trigger.table, target)) return false;
        }
        for (self.store.tables.items) |entry| {
            const is_target = std.ascii.eqlIgnoreCase(entry.name, target);
            for (entry.columns) |column| {
                const fk_parent = column.foreignTable orelse continue;
                if (is_target) return false;
                if (std.ascii.eqlIgnoreCase(fk_parent, target)) return false;
            }
            for (entry.constraints) |constraint| {
                if (constraint.kind != .foreignKey) continue;
                if (is_target) return false;
                if (constraint.foreignTable) |fk_parent| {
                    if (std.ascii.eqlIgnoreCase(fk_parent, target)) return false;
                }
            }
        }
        return true;
    }

    /// Moves a cloned table back into the store slot of the same name
    /// (position preserved), freeing the live version it replaces. The
    /// clone's ownership transfers to the store.
    fn restoreScopedTable(self: *Connection, cloned: *Table) void {
        for (self.store.tables.items) |*slot| {
            if (std.ascii.eqlIgnoreCase(slot.*.name, cloned.name)) {
                self.store.deinitOwnedTable(slot.*);
                slot.* = cloned;
                return;
            }
        }
        self.store.tables.append(self.allocator, cloned) catch {
            self.store.deinitOwnedTable(cloned);
        };
    }

    fn freeScopedBackup(self: *Connection) void {
        const scoped = self.statementScopedBackup orelse return;
        self.statementScopedBackup = null;
        self.store.deinitOwnedTable(scoped.table);
        if (scoped.sequence) |sequence| self.store.deinitOwnedTable(sequence);
    }

    fn restoreStatementSchemas(self: *Connection) void {
        if (self.statementScopedBackup) |*scoped| {
            self.restoreScopedTable(scoped.table);
            if (scoped.sequence) |sequence| self.restoreScopedTable(sequence);
            self.statementScopedBackup = null;
        }
        if (self.statementBackup != null) {
            self.store.deinit();
            self.store = self.statementBackup.?;
            self.statementBackup = null;
        }
        if (self.tempStatementBackup != null) {
            self.tempStore.deinit();
            self.tempStore = self.tempStatementBackup.?;
            self.tempStatementBackup = null;
        }
        self.restoreAttached(&self.attachedStatementBackup);
    }

    fn clearStatementBackups(self: *Connection) void {
        self.freeScopedBackup();
        if (self.statementBackup) |*backup| backup.deinit();
        self.statementBackup = null;
        if (self.tempStatementBackup) |*backup| backup.deinit();
        self.tempStatementBackup = null;
        self.clearAttachedBackup(&self.attachedStatementBackup);
    }

    fn splitSchemaName(name: []const u8) struct { qualifier: ?[]const u8, object: []const u8 } {
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            return .{ .qualifier = name[0..dot], .object = name[dot + 1 ..] };
        }
        return .{ .qualifier = null, .object = name };
    }

    fn resolveSchema(self: *Connection, qualifier: ?[]const u8) ?SchemaRef {
        const name = qualifier orelse return null;
        if (std.ascii.eqlIgnoreCase(name, "main")) return .main;
        if (std.ascii.eqlIgnoreCase(name, "temp")) return .temp;
        for (self.attached.items, 0..) |db, index| {
            if (std.ascii.eqlIgnoreCase(db.name, name)) return .{ .attached = index };
        }
        return null;
    }

    fn storeFor(self: *Connection, ref: SchemaRef) *Schema {
        return switch (ref) {
            .main => &self.store,
            .temp => &self.tempStore,
            .attached => |index| &self.attached.items[index].store,
        };
    }

    const ResolvedTable = struct { ref: SchemaRef, table: *Table };
    const ResolvedView = struct { ref: SchemaRef, view: *View };
    const ResolvedIndex = struct { ref: SchemaRef, index: *Index };
    const ResolvedTrigger = struct { ref: SchemaRef, trigger: *Trigger };

    fn findTableQualified(self: *Connection, qualifier: ?[]const u8, name: []const u8) ?ResolvedTable {
        const ref = self.resolveSchema(qualifier) orelse return null;
        const tbl = self.storeFor(ref).find(name) orelse return null;
        return .{ .ref = ref, .table = tbl };
    }

    fn findTableOrdered(self: *Connection, name: []const u8) ?ResolvedTable {
        if (self.cteActive(name)) {
            if (self.store.find(name)) |tbl| return .{ .ref = .main, .table = tbl };
            return null;
        }
        if (self.tempStore.find(name)) |tbl| return .{ .ref = .temp, .table = tbl };
        if (self.store.find(name)) |tbl| return .{ .ref = .main, .table = tbl };
        for (self.attached.items, 0..) |*db, index| {
            if (db.store.find(name)) |tbl| return .{ .ref = .{ .attached = index }, .table = tbl };
        }
        return null;
    }

    fn resolveTableName(self: *Connection, name: []const u8) ?ResolvedTable {
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| return self.findTableQualified(qualifier, parts.object);
        return self.findTableOrdered(parts.object);
    }

    /// True for `sqlite_master` / `sqlite_schema` (optionally `main.`-qualified).
    /// Temp/attached qualifiers do not use these aliases.
    fn isSchemaCatalogName(name: []const u8) bool {
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| {
            if (!std.ascii.eqlIgnoreCase(qualifier, "main")) return false;
        }
        return std.ascii.eqlIgnoreCase(parts.object, "sqlite_master") or
            std.ascii.eqlIgnoreCase(parts.object, "sqlite_schema");
    }

    /// Materialize the page-1 catalog shape (`type,name,tbl_name,rootpage,sql`)
    /// over `store` as an owned Result. Rootpages are 0 in memory (assigned at
    /// encode time); views/triggers match SQLite's 0 as well.
    fn buildSchemaCatalog(self: *Connection, store: *const Schema) !Result {
        const headers = [_][]const u8{ "type", "name", "tbl_name", "rootpage", "sql" };
        const columns = try self.ownedColumns(&headers);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        const appendRow = struct {
            fn go(alloc: std.mem.Allocator, list: *std.ArrayList([]Value), kind: []const u8, name: []const u8, tblName: []const u8, rootpage: i64, sql: ?[]const u8) !void {
                const row = try alloc.alloc(Value, 5);
                errdefer alloc.free(row);
                row[0] = .{ .text = try alloc.dupe(u8, kind) };
                row[1] = .{ .text = try alloc.dupe(u8, name) };
                row[2] = .{ .text = try alloc.dupe(u8, tblName) };
                row[3] = .{ .integer = rootpage };
                row[4] = if (sql) |text| .{ .text = try alloc.dupe(u8, text) } else .null;
                try list.append(alloc, row);
            }
        }.go;
        for (store.tables.items) |tbl| {
            const sql = try sqliteImage.createSql(self.allocator, tbl);
            defer self.allocator.free(sql);
            try appendRow(self.allocator, &rows, "table", tbl.name, tbl.name, 0, sql);
        }
        for (store.indexes.items) |index| {
            const sql: ?[]u8 = if (std.mem.startsWith(u8, index.name, "sqlite_autoindex_"))
                null
            else
                try sqliteImage.createIndexSql(self.allocator, index);
            defer if (sql) |owned| self.allocator.free(owned);
            try appendRow(self.allocator, &rows, "index", index.name, index.table, 0, sql);
        }
        for (store.views.items) |view| {
            const sql = try sqliteImage.createViewSql(self.allocator, view);
            defer self.allocator.free(sql);
            try appendRow(self.allocator, &rows, "view", view.name, view.name, 0, sql);
        }
        for (store.triggers.items) |trigger| {
            const sql = try sqliteImage.createTriggerSql(self.allocator, trigger);
            defer self.allocator.free(sql);
            try appendRow(self.allocator, &rows, "trigger", trigger.name, trigger.table, 0, sql);
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn resolveViewName(self: *Connection, name: []const u8) ?ResolvedView {
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| {
            const ref = self.resolveSchema(qualifier) orelse return null;
            const view = self.storeFor(ref).findView(parts.object) orelse return null;
            return .{ .ref = ref, .view = view };
        }
        if (self.tempStore.findView(parts.object)) |view| return .{ .ref = .temp, .view = view };
        if (self.store.findView(parts.object)) |view| return .{ .ref = .main, .view = view };
        for (self.attached.items, 0..) |*db, index| {
            if (db.store.findView(parts.object)) |view| return .{ .ref = .{ .attached = index }, .view = view };
        }
        return null;
    }

    fn resolveIndexName(self: *Connection, name: []const u8) ?ResolvedIndex {
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| {
            const ref = self.resolveSchema(qualifier) orelse return null;
            const index = self.storeFor(ref).findIndex(parts.object) orelse return null;
            return .{ .ref = ref, .index = index };
        }
        if (self.tempStore.findIndex(parts.object)) |index| return .{ .ref = .temp, .index = index };
        if (self.store.findIndex(parts.object)) |index| return .{ .ref = .main, .index = index };
        for (self.attached.items, 0..) |*db, index| {
            if (db.store.findIndex(parts.object)) |found| return .{ .ref = .{ .attached = index }, .index = found };
        }
        return null;
    }

    fn schemaRefName(self: *Connection, ref: SchemaRef) []const u8 {
        return switch (ref) {
            .main => "main",
            .temp => "temp",
            .attached => |index| self.attached.items[index].name,
        };
    }

    const DdlTarget = struct { store: *Schema, ref: SchemaRef, name: []const u8 };

    fn createTarget(self: *Connection, name: []const u8, temporary: bool) !DdlTarget {
        const parts = splitSchemaName(name);
        if (temporary) {
            if (parts.qualifier) |qualifier| {
                const ref = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
                if (ref != .temp) return error.InvalidSql;
            }
            return .{ .store = &self.tempStore, .ref = .temp, .name = parts.object };
        }
        if (parts.qualifier) |qualifier| {
            const ref = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
            return .{ .store = self.storeFor(ref), .ref = ref, .name = parts.object };
        }
        return .{ .store = &self.store, .ref = .main, .name = parts.object };
    }

    fn resolveTriggerName(self: *Connection, name: []const u8) ?ResolvedTrigger {
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| {
            const ref = self.resolveSchema(qualifier) orelse return null;
            const trigger = self.storeFor(ref).findTrigger(parts.object) orelse return null;
            return .{ .ref = ref, .trigger = trigger };
        }
        if (self.tempStore.findTrigger(parts.object)) |trigger| return .{ .ref = .temp, .trigger = trigger };
        if (self.store.findTrigger(parts.object)) |trigger| return .{ .ref = .main, .trigger = trigger };
        for (self.attached.items, 0..) |*db, index| {
            if (db.store.findTrigger(parts.object)) |found| return .{ .ref = .{ .attached = index }, .trigger = found };
        }
        return null;
    }

    /// Executes one raw-SQL statement and returns an OWNED `Result` (caller
    /// `deinit`s). Unrestricted entry point — no struct needed. Errors are
    /// structured (`InvalidSql`, `ConstraintViolation`, ...).
    pub fn exec(self: *Connection, sql: []const u8) !Result {
        return self.execBudgeted(sql, null);
    }

    /// `exec` with an optional cap on executed statements. Trigger bodies
    /// pass `limits.max_trigger_steps`; general scripts (migrations, user
    /// batches) stay unbounded by passing null. Over-budget input fails
    /// `SqlTooBig` before the offending statement runs.
    fn execBudgeted(self: *Connection, sql: []const u8, maxSteps: ?usize) !Result {
        var last: ?Result = null;
        errdefer if (last) |*result| result.deinit();
        var start: usize = 0;
        var index: usize = 0;
        var quote: u8 = 0;
        var triggerDefinition = false;
        var triggerDepth: usize = 0;
        var steps: usize = 0;
        while (index < sql.len) : (index += 1) {
            const byte = sql[index];
            if (quote != 0) {
                if (byte == quote) {
                    if (index + 1 < sql.len and sql[index + 1] == quote) {
                        index += 1;
                    } else quote = 0;
                }
                continue;
            }
            if (byte == '\'' or byte == '"') {
                quote = byte;
                continue;
            }
            if (std.ascii.isAlphabetic(byte)) {
                const wordStart = index;
                while (index + 1 < sql.len and (std.ascii.isAlphanumeric(sql[index + 1]) or sql[index + 1] == '_')) : (index += 1) {}
                const word = sql[wordStart .. index + 1];
                if (std.ascii.eqlIgnoreCase(word, "trigger")) triggerDefinition = true;
                if (triggerDefinition and std.ascii.eqlIgnoreCase(word, "begin")) triggerDepth += 1;
                if (triggerDefinition and std.ascii.eqlIgnoreCase(word, "end") and triggerDepth > 0) triggerDepth -= 1;
                continue;
            }
            if (byte == ';' and triggerDepth == 0) {
                const statementSql = std.mem.trim(u8, sql[start..index], " \t\r\n");
                if (statementSql.len != 0) {
                    if (maxSteps) |cap| {
                        if (steps >= cap) return error.SqlTooBig;
                    }
                    steps += 1;
                    if (last) |*result| result.deinit();
                    last = try self.execute(statementSql, &.{});
                }
                start = index + 1;
                triggerDefinition = false;
            }
        }
        const remainder = std.mem.trim(u8, sql[start..], " \t\r\n");
        if (remainder.len != 0) {
            if (maxSteps) |cap| {
                if (steps >= cap) return error.SqlTooBig;
            }
            if (last) |*result| result.deinit();
            last = try self.execute(remainder, &.{});
        }
        return last orelse error.InvalidSql;
    }

    /// Prepares a parameterized statement bound to this connection. Caller must
    /// `finalize` it before `close`; bindings are typed and owned copies.
    pub fn prepare(self: *Connection, sql: []const u8) !Prepared {
        return .{ .connection = self, .sql = try self.allocator.dupe(u8, sql), .allocator = self.allocator, .parameters = .empty, .executeFn = executePrepared, .queryFn = queryPrepared };
    }

    fn executeBytecode(self: *Connection, sql: []const u8) !Result {
        var parser = try Parser.init(self.allocator, sql);
        defer parser.deinit();
        var stmt = try parser.parse();
        defer ast.deinit(self.allocator, &stmt);
        var comp = @import("../vm/compiler.zig").Compiler.init(self.allocator, &self.store);
        var compiled = try comp.compile(stmt);
        defer compiled.deinit();
        var virtualMachine = @import("../vm/vm.zig").VirtualMachine.init(self.allocator, &self.store);
        defer virtualMachine.deinit();
        return virtualMachine.execute(&compiled.program, compiled.columnNames);
    }

    /// Typed/Dynamic query root: `db.from(User)` or `db.from(dynamicTable)`.
    /// Returns a builder converging on native AST/IR (never SQL strings).
    pub fn from(self: *Connection, source: anytype) FromOut(@TypeOf(source)) {
        const T = @TypeOf(source);
        if (comptime T != type and @typeInfo(T) == .@"struct" and @hasDecl(T, "isDynamicTable")) {
            var q = DynamicQuery.initRaw(self.allocator, self, source.name, executeForDsl, executeCompoundForDsl, executeDerivedForDsl);
            q.schema = source.schema;
            q.tableAlias = if (source.alias.len != 0) source.alias else null;
            return q;
        }
        var q = Query(T).init(self, source.tableName, executeForDsl, executeCompoundForDsl, executeDerivedForDsl);
        q.tableAlias = if (source.tableAlias.len != 0) source.tableAlias else null;
        return q;
    }

    fn FromOut(comptime T: type) type {
        if (T != type and @typeInfo(T) == .@"struct" and @hasDecl(T, "isDynamicTable")) return DynamicQuery;
        return Query(T);
    }

    // The returned handle borrows this connection; do not use it after close.
    /// Dynamic table handle for runtime table names (legacy/ad-hoc schemas).
    /// Borrowed — resolves against this connection at execution time.
    pub fn table(self: *Connection, name: []const u8) DynamicTable {
        return DynamicTable.init(self.allocator, self, executeForDsl, executeCompoundForDsl, executeDerivedForDsl, "", name);
    }

    /// Unqualified dynamic column sugar; resolved with SQLite name-resolution
    /// rules. Ambiguous references are errors, never silent picks.
    pub fn col(_: *Connection, name: []const u8) DynamicColumn {
        return .{ .name = name };
    }

    /// `excluded.<col>` reference for UPSERT DO UPDATE right-hand sides.
    /// Valid only inside an upsert clause; otherwise `InvalidSql`.
    pub fn excluded(_: *Connection, name: []const u8) ExcludedColumn {
        return .{ .name = name };
    }

    /// Schema API root: `db.schema(User).validate()` checks columns, types,
    /// affinity, PK/UNIQUE/NOT NULL/defaults, FKs, indexes, STRICT/WITHOUT ROWID.
    pub fn schema(self: *Connection, source: anytype) SchemaTarget(@TypeOf(source)) {
        const T = @TypeOf(source);
        if (comptime keys.isStringLike(T)) {
            return SchemaHandle{
                .allocator = self.allocator,
                .connection = self,
                .executeFn = executeForDsl,
                .compoundExecuteFn = executeCompoundForDsl,
                .derivedExecuteFn = executeDerivedForDsl,
                .name = keys.coerceName(source),
            };
        }
        return SchemaValidator(T){ .connection = self, .tableName = targetTableName(source) };
    }

    fn SchemaTarget(comptime T: type) type {
        if (comptime keys.isStringLike(T)) return SchemaHandle;
        return SchemaValidator(T);
    }

    /// True when the typed or named table exists in the visible schemas.
    pub fn tableExists(self: *Connection, source: anytype) bool {
        const T = @TypeOf(source);
        if (comptime @import("../dsl/table.zig").isTableValue(T)) {
            return self.store.find(source.tableName) != null;
        }
        if (T == type) {
            return self.store.find(source.tableName) != null;
        }
        return self.store.find(source) != null;
    }

    /// PRAGMA user_version getter (persisted in the file header).
    pub fn userVersion(self: *Connection) u32 {
        return self.file.getUserVersion();
    }

    /// PRAGMA user_version setter; persisted on next write/sync.
    pub fn setUserVersion(self: *Connection, version: u32) !void {
        self.file.setUserVersion(version);
        try self.persistSchema(&self.file, &self.store);
    }

    /// PRAGMA schema_version getter (schema cookie).
    pub fn schemaVersion(self: *Connection) u32 {
        return self.file.getSchemaVersion();
    }

    /// PRAGMA schema_version setter; bumped automatically on DDL.
    pub fn setSchemaVersion(self: *Connection, version: u32) !void {
        self.file.setSchemaVersion(version);
        try self.persistSchema(&self.file, &self.store);
    }

    /// PRAGMA application_id getter.
    pub fn applicationId(self: *Connection) u32 {
        return self.file.getApplicationId();
    }

    /// PRAGMA application_id setter; persisted on next write/sync.
    pub fn setApplicationId(self: *Connection, id: u32) !void {
        self.file.setApplicationId(id);
        try self.persistSchema(&self.file, &self.store);
    }

    /// Creates a table from a typed struct or dynamic spec (`IF NOT EXISTS` /
    /// STRICT / WITHOUT ROWID / TEMP via options). Persists and bumps cookie.
    pub fn createTable(self: *Connection, target: anytype, options: anytype) !void {
        const T = @TypeOf(target);
        if (comptime @import("../dsl/table.zig").isTableValue(T)) {
            if (self.store.find(target.tableName) != null) {
                if (!@hasField(@TypeOf(options), "overWrite") or !options.overWrite) return error.TableExists;
                try self.store.dropTable(target.tableName);
            }
            try self.createTypedTableValue(target, options);
        } else if (T == type) {
            if (!@hasDecl(target, "tableName") or !@hasDecl(target, "rowType")) @compileError("createTable expects a sqlite.table(...) value or a table-name string");
            if (self.tableExists(target)) {
                if (!@hasField(@TypeOf(options), "overWrite") or !options.overWrite) return error.TableExists;
                try self.store.dropTable(target.tableName);
            }
            try self.createTypedTable(target, options);
        } else {
            if (self.store.find(target) != null) {
                if (!@hasField(@TypeOf(options), "overWrite") or !options.overWrite) return error.TableExists;
                try self.store.dropTable(target);
            }
            try self.createDynamicTable(target, options);
        }
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    fn createTypedTable(self: *Connection, comptime TableType: type, options: anytype) !void {
        const Row = TableType.rowType;
        const rowFields = @typeInfo(Row).@"struct".fields;
        const colFields = @typeInfo(@TypeOf(TableType.columns)).@"struct".fields;
        if (rowFields.len != colFields.len) @compileError("table columns do not match row fields");
        var definitions: [colFields.len]ast.ColumnDef = undefined;
        inline for (colFields, 0..) |colField, index| {
            const F = colField.type.fieldType;
            if (F != rowFields[index].type) @compileError("table columns do not match row fields");
            definitions[index] = .{
                .name = colField.type.dslName,
                .typeName = keys.dslTypeName(F),
                .notNull = @typeInfo(F) != .optional,
                .defaultValue = keys.zigDefault(rowFields[index].type, rowFields[index].default_value_ptr),
            };
        }
        var expected = keys.ExpectedKeys{};
        const TO = @TypeOf(TableType.tableOptions);
        if (@hasField(@TypeOf(options), "primaryKey")) {
            try keys.parsePkInto(options.primaryKey, TableType.tableName, &expected);
        } else if (@hasField(TO, "primaryKey")) {
            try keys.parsePkInto(TableType.tableOptions.primaryKey, TableType.tableName, &expected);
        }
        if (@hasField(@TypeOf(options), "unique")) {
            try keys.parseUniqueInto(options.unique, TableType.tableName, &expected);
        } else if (@hasField(TO, "unique")) {
            try keys.parseUniqueInto(TableType.tableOptions.unique, TableType.tableName, &expected);
        }
        if (@hasField(@TypeOf(options), "foreignKeys")) {
            try keys.parseFksInto(options.foreignKeys, TableType.tableName, &expected);
        } else if (@hasField(TO, "foreignKeys")) {
            try keys.parseFksInto(TableType.tableOptions.foreignKeys, TableType.tableName, &expected);
        }
        if (@hasField(@TypeOf(options), "autoincrement")) {
            var autoNames: [16][]const u8 = undefined;
            const autoCount = try keys.normalizeKey(options.autoincrement, TableType.tableName, &autoNames);
            if (autoCount != 1) return error.InvalidSql;
            (findDefinition(definitions[0..], autoNames[0]) orelse return error.UnknownColumn).autoincrement = true;
        } else if (@hasField(TO, "autoincrement")) {
            var autoNames: [16][]const u8 = undefined;
            const autoCount = try keys.normalizeKey(TableType.tableOptions.autoincrement, TableType.tableName, &autoNames);
            if (autoCount != 1) return error.InvalidSql;
            (findDefinition(definitions[0..], autoNames[0]) orelse return error.UnknownColumn).autoincrement = true;
        }
        var constraints = std.ArrayList(ast.TableConstraint).empty;
        defer constraints.deinit(self.allocator);
        try self.applyExpectedKeys(TableType.tableName, &definitions, &constraints, &expected);
        var isStrict = false;
        var isWithoutRowid = false;
        if (@hasField(@TypeOf(options), "strict")) isStrict = options.strict;
        if (@hasField(TO, "strict")) isStrict = TableType.tableOptions.strict;
        if (@hasField(@TypeOf(options), "withoutRowid")) isWithoutRowid = options.withoutRowid;
        if (@hasField(TO, "withoutRowid")) isWithoutRowid = TableType.tableOptions.withoutRowid;
        try self.store.createTableWithOptions(TableType.tableName, &definitions, constraints.items, .{ .strict = isStrict, .withoutRowid = isWithoutRowid });
    }

    fn createTypedTableValue(self: *Connection, target: anytype, options: anytype) !void {
        const tableMod = @import("../dsl/table.zig");
        const T = @TypeOf(target);
        const Row = tableMod.rowTypeOfValue(T);
        const Cols = tableMod.columnsTypeOfValue(T);
        const tableOpts = tableMod.tableOptionsField(T).value;
        const tname: []const u8 = target.tableName;
        const rowFields = @typeInfo(Row).@"struct".fields;
        const colFields = @typeInfo(Cols).@"struct".fields;
        var definitions: [colFields.len]ast.ColumnDef = undefined;
        inline for (colFields, 0..) |colField, index| {
            const F = colField.type.fieldType;
            definitions[index] = .{
                .name = colField.type.dslName,
                .typeName = keys.dslTypeName(F),
                .notNull = @typeInfo(F) != .optional,
                .defaultValue = keys.zigDefault(rowFields[index].type, rowFields[index].default_value_ptr),
            };
        }
        var expected = keys.ExpectedKeys{};
        // Scoped key fields (`.id`) resolve against the table being defined;
        // explicit columns keep their own table identity (checked inside).
        const S = scopeMod.TypeScope(Row, Cols);
        const TO = @TypeOf(tableOpts);
        if (@hasField(@TypeOf(options), "primaryKey")) {
            try keys.parsePkIntoScoped(options.primaryKey, tname, S, &expected);
        } else if (@hasField(TO, "primaryKey")) {
            try keys.parsePkIntoScoped(tableOpts.primaryKey, tname, S, &expected);
        }
        if (@hasField(@TypeOf(options), "unique")) {
            try keys.parseUniqueIntoScoped(options.unique, tname, S, &expected);
        } else if (@hasField(TO, "unique")) {
            try keys.parseUniqueIntoScoped(tableOpts.unique, tname, S, &expected);
        }
        if (@hasField(@TypeOf(options), "foreignKeys")) {
            try keys.parseFksIntoScoped(options.foreignKeys, tname, S, &expected);
        } else if (@hasField(TO, "foreignKeys")) {
            try keys.parseFksIntoScoped(tableOpts.foreignKeys, tname, S, &expected);
        }
        if (@hasField(@TypeOf(options), "autoincrement")) {
            var autoNames: [16][]const u8 = undefined;
            const autoCount = try keys.normalizeKeyScoped(options.autoincrement, tname, S, &autoNames);
            if (autoCount != 1) return error.InvalidSql;
            (findDefinition(definitions[0..], autoNames[0]) orelse return error.UnknownColumn).autoincrement = true;
        } else if (@hasField(TO, "autoincrement")) {
            var autoNames: [16][]const u8 = undefined;
            const autoCount = try keys.normalizeKeyScoped(tableOpts.autoincrement, tname, S, &autoNames);
            if (autoCount != 1) return error.InvalidSql;
            (findDefinition(definitions[0..], autoNames[0]) orelse return error.UnknownColumn).autoincrement = true;
        }
        var constraints = std.ArrayList(ast.TableConstraint).empty;
        defer constraints.deinit(self.allocator);
        try self.applyExpectedKeys(tname, &definitions, &constraints, &expected);
        var isStrict = false;
        var isWithoutRowid = false;
        if (@hasField(@TypeOf(options), "strict")) isStrict = options.strict;
        if (@hasField(TO, "strict")) isStrict = tableOpts.strict;
        if (@hasField(@TypeOf(options), "withoutRowid")) isWithoutRowid = options.withoutRowid;
        if (@hasField(TO, "withoutRowid")) isWithoutRowid = tableOpts.withoutRowid;
        try self.store.createTableWithOptions(tname, &definitions, constraints.items, .{ .strict = isStrict, .withoutRowid = isWithoutRowid });
    }

    fn createDynamicTable(self: *Connection, name: []const u8, options: anytype) !void {
        if (!@hasField(@TypeOf(options), "columns")) @compileError("dynamic createTable needs .columns (use raw SQL otherwise)");
        var definitions = std.ArrayList(ast.ColumnDef).empty;
        defer definitions.deinit(self.allocator);
        const items = if (@typeInfo(@TypeOf(options.columns)) == .pointer) options.columns.* else options.columns;
        const info = @typeInfo(@TypeOf(items));
        if ((info == .@"struct" and info.@"struct".is_tuple) or info == .array) {
            inline for (items) |item| try self.appendDynamicColumn(&definitions, item);
        } else {
            for (items) |item| try self.appendDynamicColumnSerial(&definitions, item);
        }
        var expected = keys.ExpectedKeys{};
        if (@hasField(@TypeOf(options), "primaryKey")) try keys.parsePkInto(options.primaryKey, name, &expected);
        if (@hasField(@TypeOf(options), "unique")) try keys.parseUniqueInto(options.unique, name, &expected);
        if (@hasField(@TypeOf(options), "foreignKeys")) try keys.parseFksInto(options.foreignKeys, name, &expected);
        var constraints = std.ArrayList(ast.TableConstraint).empty;
        defer constraints.deinit(self.allocator);
        try self.applyExpectedKeys(name, definitions.items, &constraints, &expected);
        var isStrict = false;
        var isWithoutRowid = false;
        if (@hasField(@TypeOf(options), "strict")) isStrict = options.strict;
        if (@hasField(@TypeOf(options), "withoutRowid")) isWithoutRowid = options.withoutRowid;
        try self.store.createTableWithOptions(name, definitions.items, constraints.items, .{ .strict = isStrict, .withoutRowid = isWithoutRowid });
    }

    fn appendDynamicColumn(self: *Connection, definitions: *std.ArrayList(ast.ColumnDef), spec: anytype) !void {
        try definitions.append(self.allocator, try self.dynamicColumnDef(spec));
    }

    fn appendDynamicColumnSerial(self: *Connection, definitions: *std.ArrayList(ast.ColumnDef), spec: anytype) !void {
        const T = @TypeOf(spec);
        const isName = comptime keys.isStringLike(T);
        if (isName) {
            try definitions.append(self.allocator, .{ .name = keys.coerceName(spec), .typeName = "" });
            return;
        }
        try definitions.append(self.allocator, .{ .name = keys.coerceName(spec.name), .typeName = if (@hasField(T, "type")) keys.coerceName(spec.type) else "" });
    }

    fn dynamicColumnDef(_: *Connection, spec: anytype) !ast.ColumnDef {
        const T = @TypeOf(spec);
        const isName = comptime keys.isStringLike(T);
        if (isName) return .{ .name = keys.coerceName(spec), .typeName = "" };
        const info = @typeInfo(T);
        if (info != .@"struct" or info.@"struct".is_tuple) @compileError("dynamic .columns items must be name strings or structs with .name");
        var def = ast.ColumnDef{ .name = keys.coerceName(spec.name), .typeName = "" };
        if (@hasField(T, "type")) def.typeName = keys.coerceName(spec.type);
        if (@hasField(T, "notNull")) def.notNull = spec.notNull;
        if (@hasField(T, "unique")) def.unique = spec.unique;
        if (@hasField(T, "primaryKey")) def.primaryKey = spec.primaryKey;
        if (@hasField(T, "autoincrement")) def.autoincrement = spec.autoincrement;
        if (@hasField(T, "default")) def.defaultValue = @import("../dsl/column.zig").toValue(spec.default);
        return def;
    }

    fn applyExpectedKeys(self: *Connection, tableName: []const u8, definitions: []ast.ColumnDef, constraints: *std.ArrayList(ast.TableConstraint), expected: *const keys.ExpectedKeys) !void {
        _ = tableName;
        if (expected.hasPk) {
            if (expected.pkCount == 1) {
                (findDefinition(definitions, expected.pk[0]) orelse return error.UnknownColumn).primaryKey = true;
            } else {
                try constraints.append(self.allocator, .{ .primaryKey = .{ .columns = expected.pk[0..expected.pkCount] } });
            }
        }
        if (expected.hasUnique) {
            for (expected.uniqueSingles[0..expected.uniqueSingleCount]) |colName| {
                (findDefinition(definitions, colName) orelse return error.UnknownColumn).unique = true;
            }
            for (expected.uniqueGroups[0..expected.uniqueGroupCount]) |*group| {
                for (group.names[0..group.count]) |colName| if (findDefinition(definitions, colName) == null) return error.UnknownColumn;
                try constraints.append(self.allocator, .{ .unique = .{ .columns = group.names[0..group.count] } });
            }
        }
        if (expected.hasFks) {
            for (expected.fks[0..expected.fkCount]) |*fk| {
                for (fk.local[0..fk.localCount]) |colName| if (findDefinition(definitions, colName) == null) return error.UnknownColumn;
                if (fk.localCount == 1 and fk.refCount == 1) {
                    (findDefinition(definitions, fk.local[0]) orelse return error.UnknownColumn).foreignKey = .{
                        .table = fk.refTable,
                        .column = fk.refCols[0],
                        .onDelete = fk.onDelete,
                        .onUpdate = fk.onUpdate,
                        .deferrable = fk.deferrable,
                        .initiallyDeferred = fk.initiallyDeferred,
                    };
                } else {
                    try constraints.append(self.allocator, .{ .foreignKey = .{
                        .columns = fk.local[0..fk.localCount],
                        .table = fk.refTable,
                        .referencedColumns = fk.refCols[0..fk.refCount],
                        .onDelete = fk.onDelete,
                        .onUpdate = fk.onUpdate,
                        .deferrable = fk.deferrable,
                        .initiallyDeferred = fk.initiallyDeferred,
                    } });
                }
            }
        }
    }

    fn findDefinition(definitions: []ast.ColumnDef, name: []const u8) ?*ast.ColumnDef {
        for (definitions) |*def| if (std.ascii.eqlIgnoreCase(def.name, name)) return def;
        return null;
    }

    fn targetTableName(target: anytype) []const u8 {
        const T = @TypeOf(target);
        if (comptime @import("../dsl/table.zig").isTableValue(T)) return target.tableName;
        if (T == type) {
            if (!@hasDecl(target, "tableName")) @compileError("expected a sqlite.table(...) value or a table-name string");
            return target.tableName;
        }
        return target;
    }

    /// Drops a typed or named table plus its indexes/triggers; persists.
    pub fn dropTable(self: *Connection, target: anytype) !void {
        const tableName: []const u8 = targetTableName(target);
        try self.store.dropTable(tableName);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Creates a (unique) index over listed columns; planned by `plan/planner`.
    /// Index over explicit columns (`User.email`) or scoped fields
    /// (`createIndex(User, "idx", .{.email}, ...)`), resolved against the
    /// target table when it is a `sqlite.table(...)` value.
    pub fn createIndex(self: *Connection, target: anytype, name: []const u8, cols: anytype, unique: bool) !void {
        const tableName: []const u8 = targetTableName(target);
        const T = @TypeOf(target);
        var names: [16][]const u8 = undefined;
        var count: usize = 0;
        if (comptime @import("../dsl/table.zig").isTableValue(T)) {
            const S = scopeMod.TypeScope(@import("../dsl/table.zig").rowTypeOfValue(T), @import("../dsl/table.zig").columnsTypeOfValue(T));
            count = try keys.normalizeKeyScoped(cols, tableName, S, &names);
        } else {
            count = try keys.normalizeKey(cols, tableName, &names);
        }
        try self.store.createIndex(.{ .name = name, .table = tableName, .columns = names[0..count], .unique = unique });
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Drops a named index; unknown names fail with `UnknownIndex`.
    pub fn dropIndex(self: *Connection, name: []const u8) !void {
        try self.store.dropIndex(name);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Creates a partial index with a WHERE predicate (stored + planned).
    pub fn createIndexWhere(self: *Connection, target: anytype, name: []const u8, cols: anytype, unique: bool, whereSql: []const u8) !void {
        if (whereSql.len == 0) return error.InvalidSql;
        const tableName: []const u8 = targetTableName(target);
        const T = @TypeOf(target);
        var names: [16][]const u8 = undefined;
        var count: usize = 0;
        if (comptime @import("../dsl/table.zig").isTableValue(T)) {
            const S = scopeMod.TypeScope(@import("../dsl/table.zig").rowTypeOfValue(T), @import("../dsl/table.zig").columnsTypeOfValue(T));
            count = try keys.normalizeKeyScoped(cols, tableName, S, &names);
        } else {
            count = try keys.normalizeKey(cols, tableName, &names);
        }
        var ddl = std.ArrayList(u8).empty;
        defer ddl.deinit(self.allocator);
        try ddl.appendSlice(self.allocator, "CREATE ");
        if (unique) try ddl.appendSlice(self.allocator, "UNIQUE ");
        try ddl.appendSlice(self.allocator, "INDEX ");
        try ddl.appendSlice(self.allocator, name);
        try ddl.appendSlice(self.allocator, " ON ");
        try ddl.appendSlice(self.allocator, tableName);
        try ddl.appendSlice(self.allocator, " (");
        for (names[0..count], 0..) |column, position| {
            if (position != 0) try ddl.appendSlice(self.allocator, ", ");
            try ddl.appendSlice(self.allocator, column);
        }
        try ddl.appendSlice(self.allocator, ") WHERE ");
        try ddl.appendSlice(self.allocator, whereSql);
        var result = try self.exec(ddl.items);
        result.deinit();
    }

    /// Creates an expression/partial index from key expressions + predicate.
    pub fn createIndexExpr(self: *Connection, target: anytype, name: []const u8, indexKeys: []const []const u8, unique: bool, whereSql: ?[]const u8) !void {
        if (indexKeys.len == 0) return error.InvalidSql;
        if (whereSql) |predicate| if (predicate.len == 0) return error.InvalidSql;
        const tableName: []const u8 = targetTableName(target);
        var ddl = std.ArrayList(u8).empty;
        defer ddl.deinit(self.allocator);
        try ddl.appendSlice(self.allocator, "CREATE ");
        if (unique) try ddl.appendSlice(self.allocator, "UNIQUE ");
        try ddl.appendSlice(self.allocator, "INDEX ");
        try ddl.appendSlice(self.allocator, name);
        try ddl.appendSlice(self.allocator, " ON ");
        try ddl.appendSlice(self.allocator, tableName);
        try ddl.appendSlice(self.allocator, " (");
        for (indexKeys, 0..) |key, position| {
            if (position != 0) try ddl.appendSlice(self.allocator, ", ");
            try ddl.appendSlice(self.allocator, key);
        }
        try ddl.appendSlice(self.allocator, ")");
        if (whereSql) |predicate| {
            try ddl.appendSlice(self.allocator, " WHERE ");
            try ddl.appendSlice(self.allocator, predicate);
        }
        var result = try self.exec(ddl.items);
        result.deinit();
    }

    /// Creates a persistent view over stored SELECT text with dependency
    /// tracking; nested/TEMP/aggregate/CTE views supported.
    pub fn createView(self: *Connection, name: []const u8, sql: []const u8) !void {
        try self.store.createView(name, sql);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Drops a named view; unknown names fail with `UnknownView`.
    pub fn dropView(self: *Connection, name: []const u8) !void {
        try self.store.dropView(name);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Drops a named trigger; unknown names fail with `UnknownTrigger`.
    pub fn dropTrigger(self: *Connection, name: []const u8) !void {
        try self.store.dropTrigger(name);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Renames a table, keeping rows/indexes/triggers; visible under the new
    /// name only. Persists and invalidates cached plans.
    pub fn renameTable(self: *Connection, target: anytype, newName: []const u8) !void {
        const tableName: []const u8 = targetTableName(target);
        try self.store.renameTable(tableName, newName);
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Deletes all rows quickly while keeping the schema object and indexes.
    pub fn truncate(self: *Connection, target: anytype) !void {
        const tableName: []const u8 = targetTableName(target);
        try self.store.truncateTable(tableName);
        if (!self.transactionActive) try self.persist();
    }

    /// ALTER TABLE ADD COLUMN with backfill of defaults/NULLs; STRICT and
    /// generated-column rules enforced. `field` is a name string, or (on
    /// typed tables) a scoped field (`.nickname`) resolved against the
    /// target table.
    pub fn addColumn(self: *Connection, target: anytype, field: anytype, FieldType: type) !void {
        const tableName: []const u8 = targetTableName(target);
        const T = @TypeOf(target);
        if (comptime @import("../dsl/table.zig").isTableValue(T)) {
            const S = scopeMod.TypeScope(@import("../dsl/table.zig").rowTypeOfValue(T), @import("../dsl/table.zig").columnsTypeOfValue(T));
            if (comptime scopeMod.isScopedItem(@TypeOf(field), S.Row)) {
                try self.store.addColumn(tableName, .{ .name = scopeMod.resolveSqlName(S, tableName, scopeMod.fieldNameOf(S, field)), .typeName = keys.dslTypeName(FieldType) });
                self.bumpSchemaVersion();
                if (!self.transactionActive) try self.persist();
                return;
            }
        }
        try self.store.addColumn(tableName, .{ .name = keys.coerceName(field), .typeName = keys.dslTypeName(FieldType) });
        self.bumpSchemaVersion();
        if (!self.transactionActive) try self.persist();
    }

    /// Renames a column and rewrites dependent index/trigger metadata.
    pub fn renameColumn(self: *Connection, source: anytype, comptime oldName: []const u8, comptime newName: []const u8) !void {
        try self.store.renameColumn(targetTableName(source), oldName, newName);
        if (!self.transactionActive) try self.persist();
    }

    /// Drops a column and rebuilds rows/indexes; PK/FK members are refused.
    pub fn dropColumn(self: *Connection, source: anytype, comptime field: []const u8) !void {
        try self.store.dropColumn(targetTableName(source), field);
        if (!self.transactionActive) try self.persist();
    }

    fn executeForDsl(pointer: *anyopaque, stmt: *const ast.Statement, ctes: []const @import("../dsl/ast_builder.zig").CteInput, recursive: bool) anyerror!Result {
        const self: *Connection = @ptrCast(@alignCast(pointer));
        return self.executeDslStatement(stmt, ctes, recursive);
    }

    fn executeDslStatement(self: *Connection, stmt: *const ast.Statement, ctes: []const @import("../dsl/ast_builder.zig").CteInput, recursive: bool) anyerror!Result {
        if (ctes.len == 0) return self.executeStatement(stmt.*, &.{}, null);
        var defs = try self.allocator.alloc(ast.CteDef, ctes.len);
        defer self.allocator.free(defs);
        for (ctes, 0..) |cte, index| defs[index] = .{ .name = cte.name, .querySql = cte.querySql, .recursiveSql = cte.recursiveSql, .recursiveAll = cte.recursiveAll };
        const created = try self.setupCtes(defs, recursive, &.{});
        errdefer self.teardownCtes(defs[0..created]);
        const result = try self.executeStatement(stmt.*, &.{}, null);
        self.teardownCtes(defs[0..created]);
        return result;
    }

    /// Comptime validator type returned by `schema()`; call `validate()` to
    /// compare the declared struct against the stored catalog.
    pub fn SchemaValidator(comptime TableValueType: type) type {
        const tableMod = @import("../dsl/table.zig");
        const Row = if (comptime tableMod.isTableValue(TableValueType)) tableMod.rowTypeOfValue(TableValueType) else TableValueType.rowType;
        const Cols = if (comptime tableMod.isTableValue(TableValueType)) tableMod.columnsTypeOfValue(TableValueType) else @TypeOf(TableValueType.columns);
        const TableOpts = if (comptime tableMod.isTableValue(TableValueType)) tableMod.tableOptionsField(TableValueType).value else TableValueType.tableOptions;
        return struct {
            connection: *Connection,
            tableName: []const u8,

            pub fn validate(self: @This()) !void {
                const t = self.connection.store.findConst(self.tableName) orelse return error.UnknownTable;
                const rowFields = @typeInfo(Row).@"struct".fields;
                const colFields = @typeInfo(Cols).@"struct".fields;
                if (t.columns.len != colFields.len) return error.SchemaMismatch;
                if (rowFields.len != colFields.len) return error.SchemaMismatch;
                var pkBuf: [16][]const u8 = undefined;
                const pkCount = keys.actualPk(t, &pkBuf);
                inline for (colFields, 0..) |colField, index| {
                    const F = colField.type.fieldType;
                    if (F != rowFields[index].type) return error.SchemaMismatch;
                    const column = findSchemaColumn(t, colField.type.dslName) orelse return error.SchemaMismatch;
                    if (!keys.affinitiesCompatible(keys.dslTypeName(F), column.typeName)) return error.SchemaMismatch;
                    const expectNotNull = @typeInfo(F) != .optional;
                    const pkMember = column.primaryKey or isNameIn(colField.type.dslName, pkBuf[0..pkCount]);
                    if (column.notNull != expectNotNull and !(expectNotNull and pkMember)) return error.SchemaMismatch;
                    if (!keys.sameDefault(keys.zigDefault(rowFields[index].type, rowFields[index].default_value_ptr), column.defaultValue)) return error.SchemaMismatch;
                }
                var expected = keys.ExpectedKeys{};
                const TO = @TypeOf(TableOpts);
                // Validate with the same scope the table was defined with, so
                // scoped tableOptions keys resolve identically to creation.
                const VS = scopeMod.TypeScope(Row, Cols);
                if (@hasField(TO, "primaryKey")) try keys.parsePkIntoScoped(TableOpts.primaryKey, self.tableName, VS, &expected);
                if (@hasField(TO, "unique")) try keys.parseUniqueIntoScoped(TableOpts.unique, self.tableName, VS, &expected);
                if (@hasField(TO, "foreignKeys")) try keys.parseFksIntoScoped(TableOpts.foreignKeys, self.tableName, VS, &expected);
                try keys.validateKeys(t, &expected);
            }
        };
    }

    fn findSchemaColumn(t: *const @import("../catalog/schema.zig").Table, name: []const u8) ?*const @import("../catalog/schema.zig").Column {
        for (t.columns) |*column| if (std.ascii.eqlIgnoreCase(column.name, name)) return column;
        return null;
    }

    fn isNameIn(name: []const u8, list: []const []const u8) bool {
        for (list) |item| if (std.ascii.eqlIgnoreCase(item, name)) return true;
        return false;
    }

    fn executePrepared(pointer: *anyopaque, sql: []const u8, parameters: []const Value) anyerror!void {
        const self: *Connection = @ptrCast(@alignCast(pointer));
        var result = try self.execute(sql, parameters);
        result.deinit();
    }

    fn queryPrepared(pointer: *anyopaque, sql: []const u8, parameters: []const Value) anyerror!Result {
        const self: *Connection = @ptrCast(@alignCast(pointer));
        return self.execute(sql, parameters);
    }

    /// BEGIN DEFERRED; fails `TransactionActive` when already in a transaction.
    pub fn begin(self: *Connection) !void {
        if (self.transactionActive) return error.TransactionActive;
        try self.snapshotSchemas();
        self.transactionActive = true;
    }

    /// BEGIN IMMEDIATE (reserved write intent); see `begin` for errors.
    pub fn beginImmediate(self: *Connection) !void {
        try self.begin();
    }
    /// BEGIN EXCLUSIVE; see `begin` for errors.
    pub fn beginExclusive(self: *Connection) !void {
        try self.begin();
    }
    /// COMMITs the transaction (validates deferred FKs); `NotInTransaction`
    /// outside one. A deferred FK violation fails `ConstraintViolation` and
    /// rolls the transaction back, like the reference. Persists the image.
    pub fn commit(self: *Connection) !void {
        if (!self.transactionActive) return error.NotInTransaction;
        self.enforceAllDeferredForeignKeys() catch {
            self.rollback() catch {};
            return error.ConstraintViolation;
        };
        try self.persist();
        self.clearSchemaBackups();
        self.clearSavepoints();
        self.transactionActive = false;
    }

    /// Runs postponed FK checks over main, temp, and attached stores.
    /// Read-only; fails `ConstraintViolation` on the first orphan row.
    fn enforceAllDeferredForeignKeys(self: *Connection) !void {
        try fkActions.enforceDeferredForeignKeys(&self.store);
        try fkActions.enforceDeferredForeignKeys(&self.tempStore);
        for (self.attached.items) |*db| try fkActions.enforceDeferredForeignKeys(&db.store);
    }

    /// Autocommit statement-end deferred check: each top-level DML statement
    /// outside an explicit transaction is its own transaction, so postponed
    /// FKs verify here. Deferred violations are never swallowed by
    /// `OR IGNORE`; the statement aborts and fails `ConstraintViolation`.
    fn checkAutocommitDeferred(self: *Connection) !void {
        if (self.transactionActive) return;
        self.enforceAllDeferredForeignKeys() catch |err| {
            self.abortStatementAtomic();
            return err;
        };
    }
    /// ROLLBACKs to the pre-transaction snapshot; `NotInTransaction` outside one.
    pub fn rollback(self: *Connection) !void {
        if (!self.transactionActive) return error.NotInTransaction;
        self.restoreSchemas();
        self.clearSavepoints();
        self.transactionActive = false;
    }

    fn beginStatementAtomic(self: *Connection) !void {
        if (self.inAtomicStatement) return;
        try self.snapshotStatementSchemas();
        self.clearStatementTriggersFired();
        self.inAtomicStatement = true;
    }

    /// `beginStatementAtomic` for DML with a known target table: when the
    /// store makes cross-table writes impossible (see
    /// `scopedSnapshotEligible`), snapshot just that table (plus
    /// sqlite_sequence) instead of deep-cloning every table — the clone
    /// otherwise dominates write latency on multi-table databases.
    /// Anything ineligible keeps the full snapshot.
    fn beginStatementAtomicTable(self: *Connection, table_name: ?[]const u8) !void {
        if (self.inAtomicStatement) return;
        if (table_name) |raw_name| {
            const bare: ?[]const u8 = blk: {
                if (std.mem.indexOfScalar(u8, raw_name, '.')) |dot| {
                    if (!std.ascii.eqlIgnoreCase(raw_name[0..dot], "main")) break :blk null;
                    break :blk raw_name[dot + 1 ..];
                }
                break :blk raw_name;
            };
            if (bare) |name| {
                if (self.scopedSnapshotEligible(name)) {
                    const clone_start = std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds;
                    if (try self.store.cloneSingleTable(name)) |cloned| {
                        errdefer self.store.deinitOwnedTable(cloned);
                        const sequence = try self.store.cloneSequenceTable();
                        self.timing_clone_ns += @intCast(std.Io.Clock.awake.now(self.file.threaded.io()).nanoseconds - clone_start);
                        self.timing_clone_calls += 1;
                        self.statementScopedBackup = .{ .table = cloned, .sequence = sequence };
                        self.clearStatementTriggersFired();
                        self.inAtomicStatement = true;
                        return;
                    }
                }
            }
        }
        try self.beginStatementAtomic();
    }

    fn endStatementAtomic(self: *Connection) void {
        if (!self.inAtomicStatement) return;
        self.clearStatementTriggersFired();
        self.clearStatementBackups();
        self.inAtomicStatement = false;
    }

    fn abortStatementAtomic(self: *Connection) void {
        if (!self.inAtomicStatement) return;
        self.clearStatementTriggersFired();
        self.restoreStatementSchemas();
        self.inAtomicStatement = false;
    }

    fn clearStatementTriggersFired(self: *Connection) void {
        for (self.statementTriggersFired.items) |key| self.allocator.free(key);
        self.statementTriggersFired.clearRetainingCapacity();
    }

    fn resolveStatementError(self: *Connection, policy: ast.ConflictPolicy) void {
        switch (policy) {
            .none, .abort, .update => self.abortStatementAtomic(),
            .fail => self.endStatementAtomic(),
            .rollback => {
                if (self.transactionActive) {
                    self.rollback() catch {};
                    self.endStatementAtomic();
                } else self.abortStatementAtomic();
            },
            .ignore, .replace => self.endStatementAtomic(),
        }
    }

    /// Statement-level OR wins; otherwise the constraint's ON CONFLICT
    /// (defaulting to ABORT when neither specifies a policy).
    fn effectiveConflict(statement: ast.ConflictPolicy, constraint: ast.ConflictPolicy) ast.ConflictPolicy {
        if (statement != .none) return statement;
        return if (constraint == .none) .abort else constraint;
    }

    fn executeInsertAtomic(self: *Connection, value: anytype, parameters: []const Value) !Result {
        const nested = self.inAtomicStatement;
        if (!nested) try self.beginStatementAtomicTable(value.table);
        const result = self.insertInto(value, parameters) catch |err| {
            if (!nested) self.resolveStatementError(effectiveConflict(value.conflict, self.store.lastConstraintConflict));
            return err;
        };
        if (!nested) {
            try self.checkAutocommitDeferred();
            self.endStatementAtomic();
        }
        return result;
    }

    fn executeUpdateAtomic(self: *Connection, value: anytype, parameters: []const Value) !Result {
        const nested = self.inAtomicStatement;
        if (!nested) try self.beginStatementAtomicTable(value.table);
        const result = self.update(value, parameters) catch |err| {
            if (!nested) self.resolveStatementError(effectiveConflict(value.conflict, self.store.lastConstraintConflict));
            return err;
        };
        if (!nested) {
            try self.checkAutocommitDeferred();
            self.endStatementAtomic();
        }
        return result;
    }

    fn executeDeleteAtomic(self: *Connection, value: anytype, parameters: []const Value) !Result {
        const nested = self.inAtomicStatement;
        if (!nested) try self.beginStatementAtomicTable(value.table);
        const result = self.delete(value, parameters) catch |err| {
            if (!nested) self.abortStatementAtomic();
            return err;
        };
        if (!nested) {
            try self.checkAutocommitDeferred();
            self.endStatementAtomic();
        }
        return result;
    }

    /// Runs `callback` in a transaction, committing on success and rolling back
    /// on any error (savepoint-safe nesting included).
    pub fn transaction(self: *Connection, callback: anytype) !void {
        try self.begin();
        errdefer self.rollback() catch {};
        try callback(self);
        try self.commit();
    }

    /// SAVEPOINT checkpoint with schema snapshots for partial rollback.
    pub fn savepoint(self: *Connection, name: []const u8) !void {
        var result = try self.savepointCommand(name);
        result.deinit();
    }

    /// RELEASEs (merges) a savepoint; unknown names fail.
    pub fn releaseSavepoint(self: *Connection, name: []const u8) !void {
        var result = try self.releaseCommand(name);
        result.deinit();
    }

    /// ROLLBACK TO a savepoint, restoring its snapshots; unknown names fail.
    pub fn rollbackToSavepoint(self: *Connection, name: []const u8) !void {
        var result = try self.rollbackToCommand(name);
        result.deinit();
    }

    fn clearSavepoints(self: *Connection) void {
        for (self.savepoints.items) |*item| self.releaseSavepointEntry(item);
        self.savepoints.clearRetainingCapacity();
    }

    fn savepointCommand(self: *Connection, name: []const u8) !Result {
        if (!self.transactionActive) try self.begin();
        var snapshot = try self.store.clone();
        errdefer snapshot.deinit();
        var tempSnapshot = try self.tempStore.clone();
        errdefer tempSnapshot.deinit();
        var attachedSnapshot = std.ArrayList(AttachedBackup).empty;
        errdefer {
            for (attachedSnapshot.items) |*item| {
                self.allocator.free(item.name);
                item.store.deinit();
            }
            attachedSnapshot.deinit(self.allocator);
        }
        try self.snapshotAttached(&attachedSnapshot);
        const ownedName = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(ownedName);
        try self.savepoints.append(self.allocator, .{ .name = ownedName, .schema = snapshot, .tempSchema = tempSnapshot, .attached = attachedSnapshot });
        return try emptyResult(self.allocator);
    }

    fn releaseSavepointEntry(self: *Connection, item: *Savepoint) void {
        self.allocator.free(item.name);
        item.schema.deinit();
        item.tempSchema.deinit();
        self.deinitAttachedBackup(&item.attached);
    }

    fn releaseCommand(self: *Connection, name: []const u8) !Result {
        var index = self.savepoints.items.len;
        while (index > 0) {
            index -= 1;
            if (std.ascii.eqlIgnoreCase(self.savepoints.items[index].name, name)) {
                while (self.savepoints.items.len > index) {
                    var item = self.savepoints.pop().?;
                    self.releaseSavepointEntry(&item);
                }
                return try emptyResult(self.allocator);
            }
        }
        return error.NotInTransaction;
    }

    fn rollbackToCommand(self: *Connection, name: []const u8) !Result {
        var index = self.savepoints.items.len;
        while (index > 0) {
            index -= 1;
            if (std.ascii.eqlIgnoreCase(self.savepoints.items[index].name, name)) {
                var restoredMain = try self.savepoints.items[index].schema.clone();
                errdefer restoredMain.deinit();
                var restoredTemp = try self.savepoints.items[index].tempSchema.clone();
                errdefer restoredTemp.deinit();
                var restoredAttached = std.ArrayList(AttachedBackup).empty;
                errdefer {
                    for (restoredAttached.items) |*item| {
                        self.allocator.free(item.name);
                        item.store.deinit();
                    }
                    restoredAttached.deinit(self.allocator);
                }
                for (self.savepoints.items[index].attached.items) |*item| {
                    const ownedName = try self.allocator.dupe(u8, item.name);
                    errdefer self.allocator.free(ownedName);
                    var cloned = try item.store.clone();
                    errdefer cloned.deinit();
                    try restoredAttached.append(self.allocator, .{ .name = ownedName, .store = cloned });
                }
                self.store.deinit();
                self.store = restoredMain;
                self.tempStore.deinit();
                self.tempStore = restoredTemp;
                for (self.attached.items) |*db| {
                    for (restoredAttached.items) |*item| {
                        if (!std.ascii.eqlIgnoreCase(item.name, db.name)) continue;
                        db.store.deinit();
                        db.store = item.store;
                        item.store = Schema.init(self.allocator);
                    }
                }
                self.deinitAttachedBackup(&restoredAttached);
                while (self.savepoints.items.len > index + 1) {
                    var item = self.savepoints.pop().?;
                    self.releaseSavepointEntry(&item);
                }
                return try emptyResult(self.allocator);
            }
        }
        return error.NotInTransaction;
    }

    fn execute(self: *Connection, sql: []const u8, parameters: []const Value) anyerror!Result {
        return self.executeWithOuter(sql, parameters, null);
    }

    fn executeWithOuter(self: *Connection, sql: []const u8, parameters: []const Value, outer: ?*const OuterRow) anyerror!Result {
        self.parseCount += 1;
        var parser = try Parser.init(self.allocator, sql);
        defer parser.deinit();
        var statement = try parser.parse();
        defer ast.deinit(self.allocator, &statement);
        return self.executeStatement(statement, parameters, outer);
    }

    fn executeStatement(self: *Connection, statement: ast.Statement, parameters: []const Value, outer: ?*const OuterRow) anyerror!Result {
        const result = switch (statement) {
            .createTable => |value| try self.createTableCommand(value, parameters),
            .createIndex => |value| try self.createIndexCommand(value),
            .createView => |value| try self.createViewCommand(value),
            .createTrigger => |value| try self.createTriggerCommand(value),
            .createVirtualTable => |value| try self.createVirtualTableCommand(value),
            .dropTable => |value| try self.dropTableCommand(value.name, value.ifExists),
            .dropIndex => |value| try self.dropIndexCommand(value.name, value.ifExists),
            .dropView => |value| try self.dropViewCommand(value.name, value.ifExists),
            .dropTrigger => |value| try self.dropTriggerCommand(value.name, value.ifExists),
            .insert => |value| try self.executeInsertAtomic(value, parameters),
            .select => |value| try self.selectWithOuter(value, parameters, outer),
            .withSelect => |value| try self.executeWith(value, parameters),
            .compoundSelect => |compound| try self.executeCompoundWithOuter(compound, parameters, outer),
            .explain => |querySql| try self.explainBytecode(querySql),
            .explainQueryPlan => |querySql| try self.explainQueryPlan(querySql),
            .pragma => |value| try self.executePragma(value),
            .alterTable => |value| try self.alterTableCommand(value),
            .update => |value| try self.executeUpdateAtomic(value, parameters),
            .delete => |value| try self.executeDeleteAtomic(value, parameters),
            .begin => blk: {
                try self.begin();
                break :blk try emptyResult(self.allocator);
            },
            .commit => blk: {
                try self.commit();
                break :blk try emptyResult(self.allocator);
            },
            .rollback => blk: {
                try self.rollback();
                break :blk try emptyResult(self.allocator);
            },
            .savepoint => |name| try self.savepointCommand(name),
            .release => |name| try self.releaseCommand(name),
            .rollbackTo => |name| try self.rollbackToCommand(name),
            .attach => |value| try self.attachCommand(value),
            .detach => |value| try self.detachCommand(value.schemaName),
            .vacuum => |value| try self.vacuumCommand(value.schemaName, value.into),
            .analyze => |value| try self.analyzeTarget(value.target),
            // Indexes carry no separate storage to rebuild, so reindexing
            // refreshes the same statistics ANALYZE maintains (plus name
            // validation): whole database, one table, one index, or one
            // schema-qualified target.
            .reindex => |value| try self.analyzeTarget(value.target),
        };
        if (isSchemaChange(statement)) self.bumpSchemaVersionFor(statement);
        switch (statement) {
            .insert, .update, .delete => {
                self.lastChanges = @intCast(result.changes);
                self.totalChanges += @as(i64, @intCast(result.changes));
            },
            else => {},
        }
        if (!self.transactionActive and !statement.isQuery()) try self.persist();
        return result;
    }

    fn isSchemaChange(statement: ast.Statement) bool {
        return switch (statement) {
            .createTable, .createIndex, .createView, .createTrigger, .createVirtualTable, .dropTable, .dropIndex, .dropView, .dropTrigger, .alterTable => true,
            else => false,
        };
    }

    fn bumpSchemaVersion(self: *Connection) void {
        self.file.setSchemaVersion(self.file.getSchemaVersion() +% 1);
    }

    fn bumpSchemaVersionFor(self: *Connection, statement: ast.Statement) void {
        const target: ?[]const u8 = switch (statement) {
            .createTable => |value| if (value.temporary) null else value.name,
            .createIndex => |value| value.table,
            .createView => |value| if (value.temporary) null else value.name,
            .createTrigger => |value| if (value.temporary) null else value.table,
            .createVirtualTable => |value| value.name,
            .dropTable => |value| value.name,
            .dropIndex => |value| value.name,
            .dropView => |value| value.name,
            .dropTrigger => |value| value.name,
            .alterTable => |value| switch (value) {
                .addColumn => |change| change.table,
                .renameTable => |change| change.table,
                .renameColumn => |change| change.table,
                .dropColumn => |change| change.table,
            },
            else => return,
        };
        const name = target orelse return;
        const parts = splitSchemaName(name);
        if (parts.qualifier) |qualifier| {
            if (self.resolveSchema(qualifier)) |ref| {
                if (ref == .attached) {
                    const file = &self.attached.items[ref.attached].file;
                    file.setSchemaVersion(file.getSchemaVersion() +% 1);
                    return;
                }
            }
        }
        self.bumpSchemaVersion();
    }

    fn emptyResult(allocator: std.mem.Allocator) !Result {
        return .{ .allocator = allocator, .columns = try allocator.alloc([]const u8, 0), .rows = try allocator.alloc([]Value, 0) };
    }

    fn executePragma(self: *Connection, value: anytype) !Result {
        if (value.schema) |schemaName| {
            if (!std.ascii.eqlIgnoreCase(schemaName, "main") and !std.ascii.eqlIgnoreCase(schemaName, "temp") and self.resolveSchema(schemaName) == null) return error.Unsupported;
        }
        if (std.ascii.eqlIgnoreCase(value.name, "foreign_keys")) {
            if (value.value) |setting| {
                if (std.ascii.eqlIgnoreCase(setting, "on") or std.mem.eql(u8, setting, "1")) {
                    self.store.foreignKeysEnabled = true;
                } else if (std.ascii.eqlIgnoreCase(setting, "off") or std.mem.eql(u8, setting, "0")) {
                    self.store.foreignKeysEnabled = false;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"foreign_keys"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = if (self.store.foreignKeysEnabled) 1 else 0 };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "defer_foreign_keys")) {
            if (value.value) |setting| {
                if (std.ascii.eqlIgnoreCase(setting, "on") or std.mem.eql(u8, setting, "1")) {
                    self.store.deferForeignKeys = true;
                } else if (std.ascii.eqlIgnoreCase(setting, "off") or std.mem.eql(u8, setting, "0")) {
                    self.store.deferForeignKeys = false;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"defer_foreign_keys"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = if (self.store.deferForeignKeys) 1 else 0 };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "user_version")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.value) |versionText| {
                const version = std.fmt.parseInt(u32, versionText, 10) catch return error.InvalidSql;
                target.file.setUserVersion(version);
                try self.persistSchema(target.file, target.store);
            }
            const names = [_][]const u8{"user_version"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = target.file.getUserVersion() };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "application_id")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.value) |applicationText| {
                const parsedId = std.fmt.parseInt(u32, applicationText, 10) catch return error.InvalidSql;
                target.file.setApplicationId(parsedId);
                try self.persistSchema(target.file, target.store);
            }
            const names = [_][]const u8{"application_id"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = target.file.getApplicationId() };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "journal_mode")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.value) |mode| {
                if (std.ascii.eqlIgnoreCase(mode, "wal")) {
                    target.file.enableWal();
                    try self.persistSchema(target.file, target.store);
                } else if (std.ascii.eqlIgnoreCase(mode, "delete") or std.ascii.eqlIgnoreCase(mode, "rollback")) {
                    try target.file.disableWal();
                    if (self.synchronousLevel >= 1) try target.file.file.sync(target.file.threaded.io());
                    try self.persistSchema(target.file, target.store);
                } else return error.Unsupported;
            }
            const names = [_][]const u8{"journal_mode"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .text = try self.allocator.dupe(u8, target.file.journalMode()) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "integrity_check")) return try self.pragmaIntegrityCheck(value);
        if (std.ascii.eqlIgnoreCase(value.name, "foreign_key_check")) return try self.pragmaForeignKeyCheck(value);
        if (std.ascii.eqlIgnoreCase(value.name, "cache_size")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                self.cacheSize = std.fmt.parseInt(i32, text, 10) catch return error.InvalidSql;
            }
            const names = [_][]const u8{"cache_size"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = @intCast(self.cacheSize) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "synchronous")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.fmt.parseInt(u8, text, 10)) |level| {
                    if (level > 3) return error.InvalidSql;
                    self.synchronousLevel = level;
                } else |_| {
                    if (std.ascii.eqlIgnoreCase(text, "off")) {
                        self.synchronousLevel = 0;
                    } else if (std.ascii.eqlIgnoreCase(text, "normal")) {
                        self.synchronousLevel = 1;
                    } else if (std.ascii.eqlIgnoreCase(text, "full")) {
                        self.synchronousLevel = 2;
                    } else if (std.ascii.eqlIgnoreCase(text, "extra")) {
                        self.synchronousLevel = 3;
                    } else return error.InvalidSql;
                }
            }
            const names = [_][]const u8{"synchronous"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = @intCast(self.synchronousLevel) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "page_size")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                const size = std.fmt.parseInt(usize, text, 10) catch return error.InvalidSql;
                if (size < 512 or size > limits.max_page_size or (size & (size - 1)) != 0) return error.InvalidSql;
                target.file.pageSize = size;
                try self.persistSchema(target.file, target.store);
            }
            const names = [_][]const u8{"page_size"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = @intCast(target.file.pageSize) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "encoding")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.ascii.eqlIgnoreCase(text, "UTF-8") or std.ascii.eqlIgnoreCase(text, "UTF8")) {
                    // Engine stores TEXT as UTF-8; accepting is a no-op.
                } else return error.Unsupported;
            }
            const names = [_][]const u8{"encoding"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .text = try self.allocator.dupe(u8, "UTF-8") };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "busy_timeout")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                const parsed = std.fmt.parseInt(i64, text, 10) catch return error.InvalidSql;
                self.busyTimeout = if (parsed < 0) 0 else @intCast(parsed);
            }
            const names = [_][]const u8{"busy_timeout"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = @intCast(self.busyTimeout) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "locking_mode")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.ascii.eqlIgnoreCase(text, "normal")) {
                    self.lockingModeExclusive = false;
                } else if (std.ascii.eqlIgnoreCase(text, "exclusive")) {
                    self.lockingModeExclusive = true;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"locking_mode"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .text = try self.allocator.dupe(u8, if (self.lockingModeExclusive) "exclusive" else "normal") };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "auto_vacuum")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.ascii.eqlIgnoreCase(text, "none") or std.mem.eql(u8, text, "0")) {
                    self.autoVacuum = 0;
                } else if (std.ascii.eqlIgnoreCase(text, "full") or std.mem.eql(u8, text, "1")) {
                    self.autoVacuum = 1;
                } else if (std.ascii.eqlIgnoreCase(text, "incremental") or std.mem.eql(u8, text, "2")) {
                    self.autoVacuum = 2;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"auto_vacuum"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = @intCast(self.autoVacuum) };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "schema_version")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                const version = std.fmt.parseInt(u32, text, 10) catch return error.InvalidSql;
                target.file.setSchemaVersion(version);
                try self.persistSchema(target.file, target.store);
            }
            const names = [_][]const u8{"schema_version"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = target.file.getSchemaVersion() };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "recursive_triggers")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.ascii.eqlIgnoreCase(text, "on") or std.mem.eql(u8, text, "1")) {
                    self.recursiveTriggers = true;
                } else if (std.ascii.eqlIgnoreCase(text, "off") or std.mem.eql(u8, text, "0")) {
                    self.recursiveTriggers = false;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"recursive_triggers"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = if (self.recursiveTriggers) 1 else 0 };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "case_sensitive_like")) {
            if (value.argument != null) return error.InvalidSql;
            if (value.value) |text| {
                if (std.ascii.eqlIgnoreCase(text, "on") or std.mem.eql(u8, text, "1")) {
                    self.caseSensitiveLike = true;
                } else if (std.ascii.eqlIgnoreCase(text, "off") or std.mem.eql(u8, text, "0")) {
                    self.caseSensitiveLike = false;
                } else return error.InvalidSql;
            }
            const names = [_][]const u8{"case_sensitive_like"};
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 1);
            rows[0][0] = .{ .integer = if (self.caseSensitiveLike) 1 else 0 };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "wal_checkpoint")) {
            const target = self.pragmaFileStore(value.schema);
            if (value.value != null) return error.InvalidSql;
            if (value.argument) |mode| {
                if (!std.ascii.eqlIgnoreCase(mode, "passive") and !std.ascii.eqlIgnoreCase(mode, "full") and !std.ascii.eqlIgnoreCase(mode, "restart") and !std.ascii.eqlIgnoreCase(mode, "truncate")) return error.InvalidSql;
            }
            const checkpoint = try target.file.checkpointWal();
            if (self.synchronousLevel >= 1) try target.file.file.sync(target.file.threaded.io());
            const names = [_][]const u8{ "busy", "log", "checkpointed" };
            const columns = try self.ownedColumns(&names);
            const rows = try self.allocator.alloc([]Value, 1);
            rows[0] = try self.allocator.alloc(Value, 3);
            rows[0][0] = .{ .integer = checkpoint.busy };
            rows[0][1] = .{ .integer = checkpoint.log };
            rows[0][2] = .{ .integer = checkpoint.checkpointed };
            return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
        }
        if (std.ascii.eqlIgnoreCase(value.name, "table_info")) return try self.pragmaTableInfo(value, false);
        if (std.ascii.eqlIgnoreCase(value.name, "table_xinfo")) return try self.pragmaTableInfo(value, true);
        if (std.ascii.eqlIgnoreCase(value.name, "index_list")) return try self.pragmaIndexList(value);
        if (std.ascii.eqlIgnoreCase(value.name, "index_info")) return try self.pragmaIndexInfo(value, false);
        if (std.ascii.eqlIgnoreCase(value.name, "index_xinfo")) return try self.pragmaIndexInfo(value, true);
        if (std.ascii.eqlIgnoreCase(value.name, "foreign_key_list")) return try self.pragmaForeignKeyList(value);
        if (std.ascii.eqlIgnoreCase(value.name, "database_list")) return try self.pragmaDatabaseList();
        if (std.ascii.eqlIgnoreCase(value.name, "table_list")) return try self.pragmaTableList(value);
        return error.Unsupported;
    }

    fn pragmaTargetName(text: ?[]const u8) ?[]const u8 {
        const raw = text orelse return null;
        if (raw.len == 0) return null;
        var name = raw;
        if (name.len >= 2) {
            const first = name[0];
            const last = name[name.len - 1];
            if ((first == '\'' and last == '\'') or (first == '"' and last == '"') or (first == '`' and last == '`') or (first == '[' and last == ']')) name = name[1 .. name.len - 1];
        }
        if (name.len == 0) return null;
        return name;
    }

    fn pragmaArgumentName(value: anytype) ?[]const u8 {
        if (pragmaTargetName(value.argument)) |name| return name;
        return pragmaTargetName(value.value);
    }

    fn pragmaScopedTarget(self: *Connection, value: anytype, owned: *?[]u8) ?[]const u8 {
        const target = pragmaArgumentName(value) orelse return null;
        if (value.schema) |schemaName| {
            if (splitSchemaName(target).qualifier == null) {
                const combined = std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ schemaName, target }) catch return null;
                owned.* = combined;
                return combined;
            }
        }
        return target;
    }

    fn pragmaSchemaIsTemp(value: anytype) bool {
        if (value.schema) |schemaName| return std.ascii.eqlIgnoreCase(schemaName, "temp");
        return false;
    }

    const PragmaFile = struct { file: *DatabaseFile, store: *Schema };

    fn pragmaFileStore(self: *Connection, schemaName: ?[]const u8) PragmaFile {
        if (schemaName) |name| {
            if (self.resolveSchema(name)) |ref| {
                if (ref == .attached) {
                    const index = ref.attached;
                    return .{ .file = &self.attached.items[index].file, .store = &self.attached.items[index].store };
                }
            }
        }
        return .{ .file = &self.file, .store = &self.store };
    }

    fn defaultValueSql(self: *Connection, value: Value) !?[]u8 {
        return switch (value) {
            .null => null,
            .integer => |i| try std.fmt.allocPrint(self.allocator, "{d}", .{i}),
            .real => |r| try std.fmt.allocPrint(self.allocator, "{d}", .{r}),
            .text => |text| blk: {
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                try out.append(self.allocator, '\'');
                for (text) |c| {
                    if (c == '\'') try out.appendSlice(self.allocator, "''") else try out.append(self.allocator, c);
                }
                try out.append(self.allocator, '\'');
                break :blk try out.toOwnedSlice(self.allocator);
            },
            .blob => |blob| blk: {
                const hex = "0123456789ABCDEF";
                var out = std.ArrayList(u8).empty;
                errdefer out.deinit(self.allocator);
                try out.appendSlice(self.allocator, "X'");
                for (blob) |c| {
                    try out.append(self.allocator, hex[c >> 4]);
                    try out.append(self.allocator, hex[c & 15]);
                }
                try out.append(self.allocator, '\'');
                break :blk try out.toOwnedSlice(self.allocator);
            },
        };
    }

    fn pragmaTableInfo(self: *Connection, value: anytype, extended: bool) !Result {
        const headers: []const []const u8 = if (extended) &[_][]const u8{ "cid", "name", "type", "notnull", "dflt_value", "pk", "hidden" } else &[_][]const u8{ "cid", "name", "type", "notnull", "dflt_value", "pk" };
        const columns = try self.ownedColumns(headers);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        var ownedTarget: ?[]u8 = null;
        defer if (ownedTarget) |target| self.allocator.free(target);
        const target = self.pragmaScopedTarget(value, &ownedTarget);
        if (target) |name| {
            if (!pragmaSchemaIsTemp(value)) {
                const resolvedTable = self.resolveTableName(name);
                if (resolvedTable) |resolved| {
                    const tbl = resolved.table;
                    var pkOrder: [64][]const u8 = undefined;
                    var pkCount: usize = 0;
                    for (tbl.columns) |column| {
                        if (column.primaryKey and pkCount < pkOrder.len) {
                            pkOrder[pkCount] = column.name;
                            pkCount += 1;
                        }
                    }
                    if (pkCount == 0) {
                        for (tbl.constraints) |constraint| {
                            if (constraint.kind != .primaryKey) continue;
                            for (constraint.columns) |columnName| {
                                if (pkCount >= pkOrder.len) break;
                                pkOrder[pkCount] = columnName;
                                pkCount += 1;
                            }
                        }
                    }
                    var cid: i64 = 0;
                    for (tbl.columns) |column| {
                        const generated = column.generatedExpr != null;
                        if (generated and !extended) continue;
                        const row = try self.allocator.alloc(Value, headers.len);
                        errdefer self.allocator.free(row);
                        row[0] = .{ .integer = cid };
                        row[1] = .{ .text = try self.allocator.dupe(u8, column.name) };
                        row[2] = .{ .text = try self.allocator.dupe(u8, column.typeName) };
                        row[3] = .{ .integer = if (column.notNull) 1 else 0 };
                        if (generated) {
                            row[4] = .null;
                        } else if (column.defaultExpr) |defaultExpr| {
                            var sql = std.ArrayList(u8).empty;
                            defer sql.deinit(self.allocator);
                            try sql.appendSlice(self.allocator, "DEFAULT (");
                            try sqliteImage.appendExprSql(self.allocator, &sql, defaultExpr);
                            try sql.append(self.allocator, ')');
                            row[4] = .{ .text = try sql.toOwnedSlice(self.allocator) };
                        } else if (column.defaultValue) |default| {
                            row[4] = if (try self.defaultValueSql(default)) |sql| .{ .text = sql } else .null;
                        } else row[4] = .null;
                        var pk: i64 = 0;
                        for (pkOrder[0..pkCount], 0..) |pkName, position| if (std.ascii.eqlIgnoreCase(pkName, column.name)) {
                            pk = @intCast(position + 1);
                            break;
                        };
                        row[5] = .{ .integer = pk };
                        if (extended) row[6] = .{ .integer = if (!generated) 0 else if (column.generatedStored) 3 else 2 };
                        try rows.append(self.allocator, row);
                        cid += 1;
                    }
                } else if (self.resolveViewName(name)) |resolvedView| {
                    const view = resolvedView.view;
                    const viewColumns = try self.viewColumnNames(view);
                    defer {
                        for (viewColumns) |columnName| self.allocator.free(columnName);
                        self.allocator.free(viewColumns);
                    }
                    for (viewColumns, 0..) |columnName, position| {
                        const row = try self.allocator.alloc(Value, headers.len);
                        errdefer self.allocator.free(row);
                        row[0] = .{ .integer = @intCast(position) };
                        row[1] = .{ .text = try self.allocator.dupe(u8, columnName) };
                        row[2] = .{ .text = try self.allocator.dupe(u8, "") };
                        row[3] = .{ .integer = 0 };
                        row[4] = .null;
                        row[5] = .{ .integer = 0 };
                        if (extended) row[6] = .{ .integer = 0 };
                        try rows.append(self.allocator, row);
                    }
                }
            }
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn viewColumnNames(self: *Connection, view: *const View) ![][]const u8 {
        var quoted = std.ArrayList(u8).empty;
        defer quoted.deinit(self.allocator);
        try quoted.append(self.allocator, '"');
        for (view.name) |c| {
            if (c == '"') try quoted.appendSlice(self.allocator, "\"\"") else try quoted.append(self.allocator, c);
        }
        try quoted.appendSlice(self.allocator, "\" LIMIT 0");
        const sql = try std.fmt.allocPrint(self.allocator, "SELECT * FROM {s}", .{quoted.items});
        defer self.allocator.free(sql);
        var result = try self.exec(sql);
        defer result.deinit();
        const names = try self.allocator.alloc([]const u8, result.columns.len);
        errdefer self.allocator.free(names);
        for (result.columns, 0..) |column, index| names[index] = try self.allocator.dupe(u8, column);
        return names;
    }

    fn pragmaIndexList(self: *Connection, value: anytype) !Result {
        const names = [_][]const u8{ "seq", "name", "unique", "origin", "partial" };
        const columns = try self.ownedColumns(&names);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        var scopedOwned: ?[]u8 = null;
        defer if (scopedOwned) |owned| self.allocator.free(owned);
        if (self.pragmaScopedTarget(value, &scopedOwned)) |name| {
            if (!pragmaSchemaIsTemp(value)) {
                const resolvedTable = self.resolveTableName(name);
                if (resolvedTable) |resolved| {
                    const tbl = resolved.table;
                    const store = self.storeFor(resolved.ref);
                    var seq: i64 = 0;
                    for (store.indexes.items) |index| {
                        if (!std.ascii.eqlIgnoreCase(index.table, tbl.name)) continue;
                        const row = try self.allocator.alloc(Value, names.len);
                        errdefer self.allocator.free(row);
                        row[0] = .{ .integer = seq };
                        row[1] = .{ .text = try self.allocator.dupe(u8, index.name) };
                        row[2] = .{ .integer = if (index.unique) 1 else 0 };
                        row[3] = .{ .text = try self.allocator.dupe(u8, self.indexOrigin(tbl, &index)) };
                        row[4] = .{ .integer = if (index.whereExpr != null) 1 else 0 };
                        try rows.append(self.allocator, row);
                        seq += 1;
                    }
                }
            }
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn indexOrigin(self: *Connection, tbl: *const Table, index: *const Index) []const u8 {
        _ = self;
        if (!std.mem.startsWith(u8, index.name, "sqlite_autoindex_")) return "c";
        for (tbl.constraints) |constraint| {
            if (constraint.kind != .primaryKey and constraint.kind != .unique) continue;
            if (constraint.columns.len != index.columns.len) continue;
            var columnsMatch = true;
            for (constraint.columns, 0..) |constraintColumn, position| {
                if (index.keyExpr(position) != null or !std.ascii.eqlIgnoreCase(constraintColumn, index.columns[position])) {
                    columnsMatch = false;
                    break;
                }
            }
            if (columnsMatch) return if (constraint.kind == .primaryKey) "pk" else "u";
        }
        if (index.columns.len == 1 and index.keyExpr(0) == null) {
            if (columnIndex(tbl, index.columns[0])) |position| {
                if (tbl.columns[position].primaryKey) return "pk";
            } else |_| {}
        }
        return "u";
    }

    fn pragmaIndexInfo(self: *Connection, value: anytype, extended: bool) !Result {
        const headers: []const []const u8 = if (extended) &[_][]const u8{ "seqno", "cid", "name", "desc", "coll", "key" } else &[_][]const u8{ "seqno", "cid", "name" };
        const columns = try self.ownedColumns(headers);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        var scopedOwned: ?[]u8 = null;
        defer if (scopedOwned) |owned| self.allocator.free(owned);
        if (self.pragmaScopedTarget(value, &scopedOwned)) |name| {
            if (!pragmaSchemaIsTemp(value)) {
                const resolvedIndex = self.resolveIndexName(name);
                if (resolvedIndex) |resolved| {
                    const index = resolved.index;
                    const store = self.storeFor(resolved.ref);
                    if (store.findConst(index.table)) |tbl| {
                        for (index.columns, 0..) |keyColumn, position| {
                            const row = try self.allocator.alloc(Value, headers.len);
                            errdefer self.allocator.free(row);
                            row[0] = .{ .integer = @intCast(position) };
                            if (index.keyExpr(position) != null) {
                                row[1] = .{ .integer = -1 };
                                row[2] = .null;
                            } else if (columnIndex(tbl, keyColumn)) |columnPosition| {
                                row[1] = .{ .integer = @intCast(columnPosition) };
                                row[2] = .{ .text = try self.allocator.dupe(u8, tbl.columns[columnPosition].name) };
                            } else |_| {
                                row[1] = .{ .integer = -1 };
                                row[2] = .null;
                            }
                            if (extended) {
                                row[3] = .{ .integer = 0 };
                                row[4] = .{ .text = try self.allocator.dupe(u8, "BINARY") };
                                row[5] = .{ .integer = 1 };
                            }
                            try rows.append(self.allocator, row);
                        }
                    }
                }
            }
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn pragmaForeignKeyList(self: *Connection, value: anytype) !Result {
        const names = [_][]const u8{ "id", "seq", "table", "from", "to", "on_update", "on_delete", "match" };
        const columns = try self.ownedColumns(&names);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        var scopedOwned: ?[]u8 = null;
        defer if (scopedOwned) |owned| self.allocator.free(owned);
        if (self.pragmaScopedTarget(value, &scopedOwned)) |name| {
            if (!pragmaSchemaIsTemp(value)) {
                const resolvedTable = self.resolveTableName(name);
                if (resolvedTable) |resolved| {
                    const tbl = resolved.table;
                    var id: i64 = 0;
                    for (tbl.columns) |column| {
                        const foreignTable = column.foreignTable orelse continue;
                        const row = try self.allocator.alloc(Value, names.len);
                        errdefer self.allocator.free(row);
                        row[0] = .{ .integer = id };
                        row[1] = .{ .integer = 0 };
                        row[2] = .{ .text = try self.allocator.dupe(u8, foreignTable) };
                        row[3] = .{ .text = try self.allocator.dupe(u8, column.name) };
                        row[4] = if (column.foreignColumn) |foreignColumn| .{ .text = try self.allocator.dupe(u8, foreignColumn) } else .null;
                        row[5] = .{ .text = try self.allocator.dupe(u8, fkActions.fkActionName(column.onUpdate)) };
                        row[6] = .{ .text = try self.allocator.dupe(u8, fkActions.fkActionName(column.onDelete)) };
                        row[7] = .{ .text = try self.allocator.dupe(u8, "NONE") };
                        try rows.append(self.allocator, row);
                        id += 1;
                    }
                    for (tbl.constraints) |constraint| {
                        if (constraint.kind != .foreignKey) continue;
                        const foreignTable = constraint.foreignTable orelse continue;
                        for (constraint.columns, 0..) |childColumn, position| {
                            const row = try self.allocator.alloc(Value, names.len);
                            errdefer self.allocator.free(row);
                            row[0] = .{ .integer = id };
                            row[1] = .{ .integer = @intCast(position) };
                            row[2] = .{ .text = try self.allocator.dupe(u8, foreignTable) };
                            row[3] = .{ .text = try self.allocator.dupe(u8, childColumn) };
                            if (position < constraint.referencedColumns.len) {
                                row[4] = .{ .text = try self.allocator.dupe(u8, constraint.referencedColumns[position]) };
                            } else row[4] = .null;
                            row[5] = .{ .text = try self.allocator.dupe(u8, fkActions.fkActionName(constraint.onUpdate)) };
                            row[6] = .{ .text = try self.allocator.dupe(u8, fkActions.fkActionName(constraint.onDelete)) };
                            row[7] = .{ .text = try self.allocator.dupe(u8, "NONE") };
                            try rows.append(self.allocator, row);
                        }
                        id += 1;
                    }
                }
            }
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn pragmaDatabaseList(self: *Connection) !Result {
        const names = [_][]const u8{ "seq", "name", "file" };
        const columns = try self.ownedColumns(&names);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        const mainRow = try self.allocator.alloc(Value, names.len);
        errdefer self.allocator.free(mainRow);
        mainRow[0] = .{ .integer = 0 };
        mainRow[1] = .{ .text = try self.allocator.dupe(u8, "main") };
        mainRow[2] = .{ .text = try self.allocator.dupe(u8, self.file.path) };
        try rows.append(self.allocator, mainRow);
        const tempRow = try self.allocator.alloc(Value, names.len);
        errdefer self.allocator.free(tempRow);
        tempRow[0] = .{ .integer = 1 };
        tempRow[1] = .{ .text = try self.allocator.dupe(u8, "temp") };
        tempRow[2] = .{ .text = try self.allocator.dupe(u8, "") };
        try rows.append(self.allocator, tempRow);
        for (self.attached.items, 0..) |db, index| {
            const attachedRow = try self.allocator.alloc(Value, names.len);
            errdefer self.allocator.free(attachedRow);
            attachedRow[0] = .{ .integer = @intCast(index + 2) };
            attachedRow[1] = .{ .text = try self.allocator.dupe(u8, db.name) };
            attachedRow[2] = .{ .text = try self.allocator.dupe(u8, db.file.path) };
            try rows.append(self.allocator, attachedRow);
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn pragmaTableList(self: *Connection, value: anytype) !Result {
        const names = [_][]const u8{ "schema", "name", "type", "ncol", "wr", "strict" };
        const columns = try self.ownedColumns(&names);
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        const filter = pragmaArgumentName(value);
        const filterObject = if (filter) |wanted| splitSchemaName(wanted).object else null;
        if (value.schema) |schemaName| {
            const ref = self.resolveSchema(schemaName) orelse return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
            try self.appendTableListRows(self.storeFor(ref), self.schemaRefName(ref), filterObject, &rows);
        } else {
            try self.appendTableListRows(&self.store, "main", filterObject, &rows);
            try self.appendTableListRows(&self.tempStore, "temp", filterObject, &rows);
            for (self.attached.items) |db| try self.appendTableListRows(&db.store, db.name, filterObject, &rows);
        }
        return .{ .allocator = self.allocator, .columns = columns, .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn appendTableListRows(self: *Connection, store: *const Schema, schemaName: []const u8, filter: ?[]const u8, rows: *std.ArrayList([]Value)) !void {
        for (store.tables.items) |tbl| {
            if (filter) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, tbl.name)) continue;
            const row = try self.allocator.alloc(Value, 6);
            errdefer self.allocator.free(row);
            row[0] = .{ .text = try self.allocator.dupe(u8, schemaName) };
            row[1] = .{ .text = try self.allocator.dupe(u8, tbl.name) };
            row[2] = .{ .text = try self.allocator.dupe(u8, if (tbl.virtualModule != null) "virtual" else "table") };
            row[3] = .{ .integer = @intCast(tbl.columns.len) };
            row[4] = .{ .integer = if (tbl.withoutRowid) 1 else 0 };
            row[5] = .{ .integer = if (tbl.strict) 1 else 0 };
            try rows.append(self.allocator, row);
        }
        for (store.views.items) |view| {
            if (filter) |wanted| if (!std.ascii.eqlIgnoreCase(wanted, view.name)) continue;
            const viewColumns = try self.viewColumnNames(&view);
            defer {
                for (viewColumns) |columnName| self.allocator.free(columnName);
                self.allocator.free(viewColumns);
            }
            const row = try self.allocator.alloc(Value, 6);
            errdefer self.allocator.free(row);
            row[0] = .{ .text = try self.allocator.dupe(u8, schemaName) };
            row[1] = .{ .text = try self.allocator.dupe(u8, view.name) };
            row[2] = .{ .text = try self.allocator.dupe(u8, "view") };
            row[3] = .{ .integer = @intCast(viewColumns.len) };
            row[4] = .{ .integer = 0 };
            row[5] = .{ .integer = 0 };
            try rows.append(self.allocator, row);
        }
    }

    fn attachCommand(self: *Connection, value: anytype) !Result {
        if (self.transactionActive or self.inAtomicStatement or self.savepoints.items.len != 0) return error.TransactionActive;
        if (std.ascii.eqlIgnoreCase(value.schemaName, "main") or std.ascii.eqlIgnoreCase(value.schemaName, "temp")) return error.InvalidSql;
        if (value.schemaName.len == 0 or self.resolveSchema(value.schemaName) != null) return error.InvalidSql;
        // At most 10 attached databases at once.
        if (self.attached.items.len >= limits.max_attached) return error.SqlTooBig;
        const pathValue = try self.resolve(value.expr, &.{});
        const ownedPath = value.expr == .binary or value.expr == .unary or value.expr == .function or value.expr == .caseExpr;
        defer if (ownedPath) self.freeConcatText(pathValue);
        const path = switch (pathValue) {
            .text => |text| text,
            .blob => |blob| blob,
            else => return error.InvalidSql,
        };
        if (path.len == 0 or std.mem.eql(u8, path, ":memory:")) return error.InvalidSql;
        var file = try DatabaseFile.open(self.allocator, path);
        errdefer file.close();
        var store = Schema.init(self.allocator);
        errdefer store.deinit();
        if (try file.readPayload()) |payload| {
            defer self.allocator.free(payload);
            const decoded = try image.decode(self.allocator, payload);
            store.deinit();
            store = decoded;
            try self.persistSchema(&file, &store);
        } else {
            const bytes = try file.readImage();
            defer self.allocator.free(bytes);
            // Decode every valid SQLite image. Page 1 of the schema can be a
            // leaf table page (0x0d) or an interior table page (0x05), and a
            // file this code cannot decode must fail instead of silently
            // opening as an empty database that later overwrites the file.
            const decoded = try sqliteImage.decode(self.allocator, bytes);
            store.deinit();
            store = decoded;
        }
        const ownedName = try self.allocator.dupe(u8, value.schemaName);
        errdefer self.allocator.free(ownedName);
        try self.attached.append(self.allocator, .{ .name = ownedName, .file = file, .store = store });
        return try emptyResult(self.allocator);
    }

    fn detachCommand(self: *Connection, name: []const u8) !Result {
        if (std.ascii.eqlIgnoreCase(name, "main") or std.ascii.eqlIgnoreCase(name, "temp")) return error.InvalidSql;
        if (self.transactionActive or self.inAtomicStatement or self.savepoints.items.len != 0) return error.TransactionActive;
        for (self.attached.items, 0..) |db, index| {
            if (!std.ascii.eqlIgnoreCase(db.name, name)) continue;
            var removed = self.attached.orderedRemove(index);
            removed.store.deinit();
            removed.file.close();
            self.allocator.free(removed.name);
            return try emptyResult(self.allocator);
        }
        return error.UnknownDatabase;
    }

    fn vacuumCommand(self: *Connection, schemaName: ?[]const u8, into: ?ast.Expr) !Result {
        if (self.transactionActive or self.savepoints.items.len != 0) return error.TransactionActive;
        var vacuumRef: SchemaRef = .main;
        if (schemaName) |name| {
            if (std.ascii.eqlIgnoreCase(name, "temp")) return error.Unsupported;
            if (!std.ascii.eqlIgnoreCase(name, "main")) {
                const resolved = self.resolveSchema(name) orelse return error.UnknownDatabase;
                if (resolved != .attached) return error.Unsupported;
                vacuumRef = resolved;
            }
        }
        const vacuumFile = switch (vacuumRef) {
            .main => &self.file,
            .temp => return error.Unsupported,
            .attached => |index| &self.attached.items[index].file,
        };
        const vacuumStore = self.storeFor(vacuumRef);
        if (into) |intoExpr| {
            const target = switch (intoExpr) {
                .literal => |lit| switch (lit) {
                    .text => |t| t,
                    else => return error.InvalidSql,
                },
                else => return error.InvalidSql,
            };
            if (target.len == 0) return error.InvalidSql;
            if (std.ascii.eqlIgnoreCase(target, vacuumFile.path)) return error.InvalidSql;
            const bytes = try sqliteImage.encodeWithPageSize(self.allocator, vacuumStore, vacuumFile.pageSize);
            defer self.allocator.free(bytes);
            const io = vacuumFile.threaded.io();
            var outFile = std.Io.Dir.cwd().openFile(io, target, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => try std.Io.Dir.cwd().createFile(io, target, .{ .read = true, .truncate = true }),
                else => return err,
            };
            defer outFile.close(io);
            try outFile.writePositionalAll(io, bytes, 0);
            try outFile.setLength(io, bytes.len);
            if (self.synchronousLevel >= 1) try outFile.sync(io);
            return try emptyResult(self.allocator);
        }
        try self.persistSchema(vacuumFile, vacuumStore);
        return try emptyResult(self.allocator);
    }

    fn analyzeDatabase(self: *Connection, target: ?[]const u8) !void {
        if (target) |name| {
            const parts = splitSchemaName(name);
            if (parts.qualifier) |qualifier| {
                const ref = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
                return self.analyzeDatabaseOn(self.storeFor(ref), ref, parts.object);
            }
            if (std.ascii.eqlIgnoreCase(name, "main")) return self.analyzeDatabaseOn(&self.store, .main, null);
            if (std.ascii.eqlIgnoreCase(name, "temp")) return self.analyzeDatabaseOn(&self.tempStore, .temp, null);
            if (self.tempStore.find(name) != null) return self.analyzeDatabaseOn(&self.tempStore, .temp, name);
            if (self.store.find(name) != null) return self.analyzeDatabaseOn(&self.store, .main, name);
            for (self.attached.items, 0..) |*db, index| {
                if (db.store.find(name) != null) return self.analyzeDatabaseOn(&db.store, .{ .attached = index }, name);
            }
            if (self.tempStore.findIndexConst(name) != null) return self.analyzeDatabaseOn(&self.tempStore, .temp, name);
            if (self.store.findIndexConst(name) != null) return self.analyzeDatabaseOn(&self.store, .main, name);
            for (self.attached.items, 0..) |*db, index| {
                if (db.store.findIndexConst(name) != null) return self.analyzeDatabaseOn(&db.store, .{ .attached = index }, name);
            }
            return error.UnknownTable;
        }
        return self.analyzeDatabaseOn(&self.store, .main, null);
    }

    fn analyzeDatabaseOn(self: *Connection, store: *Schema, ref: SchemaRef, target: ?[]const u8) !void {
        if (target) |name| {
            if (store.find(name) != null) {
                return self.analyzeScopeOn(store, ref, name);
            }
            for (store.indexes.items) |index| {
                if (std.ascii.eqlIgnoreCase(index.name, name)) {
                    const tbl = store.find(index.table) orelse return error.UnknownTable;
                    store.clearStatScope(tbl.name, index.name);
                    return store.collectIndexStats(tbl, &index);
                }
            }
            return error.UnknownTable;
        }
        return self.analyzeScopeOn(store, ref, null);
    }

    fn analyzeScope(self: *Connection, tableName: ?[]const u8) !void {
        return self.analyzeScopeOn(&self.store, .main, tableName);
    }

    /// Shared ANALYZE/REINDEX execution: statement-atomic statistics refresh
    /// for one target (or the whole database when null).
    fn analyzeTarget(self: *Connection, target: ?[]const u8) !Result {
        const nested = self.inAtomicStatement;
        if (!nested) try self.beginStatementAtomic();
        self.analyzeDatabase(target) catch |err| {
            if (!nested) self.abortStatementAtomic();
            return err;
        };
        if (!nested) self.endStatementAtomic();
        return try emptyResult(self.allocator);
    }

    fn analyzeScopeOn(self: *Connection, store: *Schema, ref: SchemaRef, tableName: ?[]const u8) !void {
        const hadStat = store.find("sqlite_stat1") != null;
        _ = try store.ensureStatTable();
        if (!hadStat) {
            if (ref == .attached) {
                const file = &self.attached.items[ref.attached].file;
                file.setSchemaVersion(file.getSchemaVersion() +% 1);
            } else if (ref == .main) {
                self.bumpSchemaVersion();
            }
        }
        for (store.tables.items) |tbl| {
            if (std.ascii.eqlIgnoreCase(tbl.name, "sqlite_stat1")) continue;
            if (tableName) |wanted| if (!std.ascii.eqlIgnoreCase(tbl.name, wanted)) continue;
            store.clearStatScope(tbl.name, null);
            try store.collectTableStats(tbl);
            for (store.indexes.items) |index| {
                if (!std.ascii.eqlIgnoreCase(index.table, tbl.name)) continue;
                try store.collectIndexStats(tbl, &index);
            }
        }
    }

    fn integrityProblem(self: *Connection, rows: *std.ArrayList([]Value), cap: usize, comptime fmt: []const u8, args: anytype) !void {
        if (rows.items.len >= cap) return;
        const text = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(text);
        const row = try self.allocator.alloc(Value, 1);
        errdefer self.allocator.free(row);
        row[0] = .{ .text = text };
        try rows.append(self.allocator, row);
    }

    fn pragmaIntegrityCheck(self: *Connection, value: anytype) !Result {
        if (value.value != null) return error.InvalidSql;
        var cap: usize = 100;
        var scope: ?[]const u8 = null;
        if (value.argument) |arg| {
            if (std.fmt.parseInt(isize, arg, 10)) |n| {
                if (n > 0) cap = @intCast(n);
            } else |_| {
                if (self.store.findConst(arg) == null) return error.UnknownTable;
                scope = arg;
            }
        }
        var rowList = std.ArrayList([]Value).empty;
        errdefer {
            for (rowList.items) |r| {
                for (r) |v| if (v == .text) self.allocator.free(v.text);
                self.allocator.free(r);
            }
            rowList.deinit(self.allocator);
        }
        try self.checkStoredImage(&rowList, cap, scope);
        try self.checkStoredRows(&rowList, cap, scope);
        if (rowList.items.len == 0) try self.integrityProblem(&rowList, cap, "ok", .{});
        const names = [_][]const u8{"integrity_check"};
        const columns = try self.ownedColumns(&names);
        const rows = try rowList.toOwnedSlice(self.allocator);
        return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
    }

    fn checkStoredImage(self: *Connection, rows: *std.ArrayList([]Value), cap: usize, scope: ?[]const u8) !void {
        const stat = try self.file.file.stat(self.file.threaded.io());
        const bytes = try self.file.readBytes(0, @intCast(stat.size));
        defer self.allocator.free(bytes);
        if (try self.file.readPayload()) |payload| {
            defer self.allocator.free(payload);
            var stored = @import("../storage/image.zig").decode(self.allocator, payload) catch |err| {
                try self.integrityProblem(rows, cap, "stored payload failed to decode: {s}", .{@errorName(err)});
                return;
            };
            defer stored.deinit();
            try self.compareStoredSchema(rows, cap, &stored, scope);
            return;
        }
        if (bytes.len < 100) {
            try self.integrityProblem(rows, cap, "database file is smaller than the 100-byte header", .{});
            return;
        }
        var header: [100]u8 = undefined;
        @memcpy(header[0..], bytes[0..100]);
        _ = @import("../format/header.zig").Header.decode(&header) catch {
            try self.integrityProblem(rows, cap, "database file header is malformed", .{});
        };
        var stored = @import("../storage/sqlite_image.zig").decode(self.allocator, bytes) catch |err| {
            try self.integrityProblem(rows, cap, "database image failed to decode: {s}", .{@errorName(err)});
            return;
        };
        defer stored.deinit();
        try self.compareStoredSchema(rows, cap, &stored, scope);
    }

    fn compareStoredSchema(self: *Connection, rows: *std.ArrayList([]Value), cap: usize, stored: *const Schema, scope: ?[]const u8) !void {
        for (self.store.tables.items) |live| {
            if (scope != null and !std.ascii.eqlIgnoreCase(scope.?, live.name)) continue;
            if (live.virtualModule != null) continue;
            const saved = stored.findConst(live.name) orelse {
                try self.integrityProblem(rows, cap, "table {s} is missing from the stored image", .{live.name});
                continue;
            };
            if (saved.rows.items.len != live.rows.items.len) {
                try self.integrityProblem(rows, cap, "table {s} has {d} live rows but stored image has {d}", .{ live.name, live.rows.items.len, saved.rows.items.len });
                continue;
            }
            const matched = try self.allocator.alloc(bool, saved.rows.items.len);
            defer self.allocator.free(matched);
            @memset(matched, false);
            var missing: usize = 0;
            for (live.rows.items) |row| {
                var found = false;
                for (saved.rows.items, 0..) |savedRow, index| {
                    if (!matched[index] and rowsEqual(row.values, savedRow.values)) {
                        matched[index] = true;
                        found = true;
                        break;
                    }
                }
                if (!found) missing += 1;
            }
            var extra: usize = 0;
            for (matched) |wasMatched| {
                if (!wasMatched) extra += 1;
            }
            if (missing != 0 or extra != 0) {
                try self.integrityProblem(rows, cap, "table {s} content differs from the stored image: {d} live rows unmatched, {d} stored rows unmatched", .{ live.name, missing, extra });
            }
        }
        for (stored.tables.items) |saved| {
            if (scope != null and !std.ascii.eqlIgnoreCase(scope.?, saved.name)) continue;
            if (self.store.findConst(saved.name) == null) {
                try self.integrityProblem(rows, cap, "table {s} is missing from the live schema", .{saved.name});
            }
        }
        for (self.store.indexes.items) |*index| {
            if (stored.findIndexConst(index.name) == null) {
                try self.integrityProblem(rows, cap, "index {s} is missing from the stored image", .{index.name});
            }
        }
        for (stored.indexes.items) |*index| {
            if (self.store.findIndexConst(index.name) == null) {
                try self.integrityProblem(rows, cap, "index {s} is missing from the live schema", .{index.name});
            }
        }
    }

    fn checkStoredRows(self: *Connection, rows: *std.ArrayList([]Value), cap: usize, scope: ?[]const u8) !void {
        const savedFlag = self.store.foreignKeysEnabled;
        self.store.foreignKeysEnabled = false;
        defer self.store.foreignKeysEnabled = savedFlag;
        for (self.store.tables.items) |tbl| {
            if (scope != null and !std.ascii.eqlIgnoreCase(scope.?, tbl.name)) continue;
            if (tbl.virtualModule != null) continue;
            for (tbl.rows.items, 0..) |row, rowIndex| {
                if (row.values.len != tbl.columns.len) {
                    try self.integrityProblem(rows, cap, "table {s} row {d} has {d} values but table has {d} columns", .{ tbl.name, rowIndex + 1, row.values.len, tbl.columns.len });
                    continue;
                }
                self.store.validateExistingRow(tbl, rowIndex) catch |err| switch (err) {
                    error.ConstraintViolation, error.UnknownColumn => try self.integrityProblem(rows, cap, "table {s} row {d} violates a stored constraint", .{ tbl.name, rowIndex + 1 }),
                    else => return err,
                };
            }
        }
    }

    fn pragmaForeignKeyCheck(self: *Connection, value: anytype) !Result {
        if (value.value != null) return error.InvalidSql;
        var scope: ?[]const u8 = null;
        if (value.argument) |arg| {
            if (self.store.findConst(arg) == null) return error.UnknownTable;
            scope = arg;
        }
        const names = [_][]const u8{ "table", "rowid", "fktable", "fkid" };
        const columns = try self.ownedColumns(&names);
        errdefer {
            for (columns) |column| self.allocator.free(column);
            self.allocator.free(columns);
        }
        var rowList = std.ArrayList([]Value).empty;
        errdefer {
            for (rowList.items) |r| {
                for (r) |v| if (v == .text) self.allocator.free(v.text);
                self.allocator.free(r);
            }
            rowList.deinit(self.allocator);
        }
        for (self.store.tables.items) |tbl| {
            if (scope != null and !std.ascii.eqlIgnoreCase(scope.?, tbl.name)) continue;
            if (tbl.virtualModule != null) continue;
            for (tbl.rows.items, 0..) |row, rowIndex| {
                if (row.values.len != tbl.columns.len) continue;
                var fkid: i64 = 0;
                for (tbl.columns, 0..) |*column, childIndex| {
                    const foreignTableName = column.foreignTable orelse continue;
                    const parent = self.store.findConst(foreignTableName) orelse return error.ConstraintViolation;
                    // Bare `REFERENCES t` (null/empty column) targets the parent PK.
                    const parentIndex = if (column.foreignColumn) |name| blk: {
                        if (name.len == 0) break :blk Schema.parentPkColumnIndex(parent) orelse return error.ConstraintViolation;
                        break :blk columnIndex(parent, name) catch return error.ConstraintViolation;
                    } else Schema.parentPkColumnIndex(parent) orelse return error.ConstraintViolation;
                    defer fkid += 1;
                    if (row.values[childIndex] == .null) continue;
                    var found = false;
                    for (parent.rows.items) |parentRow| {
                        if (parentRow.values.len != parent.columns.len) continue;
                        if (@import("../catalog/schema.zig").valuesEqual(parentRow.values[parentIndex], row.values[childIndex])) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) try fkActions.foreignKeyViolation(self.allocator, &rowList, tbl, rowIndex, foreignTableName, fkid);
                }
                for (tbl.constraints) |*constraint| {
                    if (constraint.kind != .foreignKey) continue;
                    const foreignTableName = constraint.foreignTable orelse return error.ConstraintViolation;
                    const parent = self.store.findConst(foreignTableName) orelse return error.ConstraintViolation;
                    defer fkid += 1;
                    var hasNull = false;
                    for (constraint.columns) |childName| {
                        const childIndex = columnIndex(tbl, childName) catch return error.ConstraintViolation;
                        if (row.values[childIndex] == .null) hasNull = true;
                    }
                    if (hasNull) continue;
                    var found = false;
                    for (parent.rows.items) |parentRow| {
                        if (parentRow.values.len != parent.columns.len) continue;
                        var matched = true;
                        for (constraint.columns, constraint.referencedColumns) |childName, parentName| {
                            const childIndex = columnIndex(tbl, childName) catch return error.ConstraintViolation;
                            const parentIndex = columnIndex(parent, parentName) catch return error.ConstraintViolation;
                            if (!@import("../catalog/schema.zig").valuesEqual(row.values[childIndex], parentRow.values[parentIndex])) matched = false;
                        }
                        if (matched) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) try fkActions.foreignKeyViolation(self.allocator, &rowList, tbl, rowIndex, foreignTableName, fkid);
                }
            }
        }
        const rows = try rowList.toOwnedSlice(self.allocator);
        return .{ .allocator = self.allocator, .columns = columns, .rows = rows };
    }

    fn explainBytecode(self: *Connection, sql: []const u8) anyerror!Result {
        var parser = try Parser.init(self.allocator, sql);
        defer parser.deinit();
        var statement = try parser.parse();
        defer ast.deinit(self.allocator, &statement);

        var comp = Compiler.init(self.allocator, &self.store);
        var compiled = try comp.compile(statement);
        defer compiled.deinit();

        const columns = [_][]const u8{ "addr", "opcode", "p1", "p2", "p3", "p4", "p5", "comment" };
        const resultColumns = try self.ownedColumns(&columns);

        var rowList = std.ArrayList([]Value).empty;
        errdefer {
            for (rowList.items) |r| {
                for (r) |v| if (v == .text) self.allocator.free(v.text);
                self.allocator.free(r);
            }
            rowList.deinit(self.allocator);
        }

        for (compiled.program.instructions.items, 0..) |inst, addr| {
            const row = try self.allocator.alloc(Value, 8);
            var filled: usize = 0;
            errdefer {
                for (row[0..filled]) |v| if (v == .text) self.allocator.free(v.text);
                self.allocator.free(row);
            }
            row[0] = .{ .integer = @intCast(addr) };
            filled = 1;
            row[1] = .{ .text = try self.allocator.dupe(u8, @tagName(inst.opcode)) };
            filled = 2;
            row[2] = .{ .integer = inst.p1 };
            filled = 3;
            row[3] = .{ .integer = inst.p2 };
            filled = 4;
            row[4] = .{ .integer = inst.p3 };
            filled = 5;
            if (inst.p4) |p4| {
                row[5] = try self.copyValue(p4);
            } else if (inst.value != .null) {
                row[5] = try self.copyValue(inst.value);
            } else {
                row[5] = .null;
            }
            filled = 6;
            row[6] = .{ .integer = @intCast(inst.p5) };
            filled = 7;
            row[7] = .null;
            filled = 8;
            try rowList.append(self.allocator, row);
        }

        const rows = try rowList.toOwnedSlice(self.allocator);
        return .{ .allocator = self.allocator, .columns = resultColumns, .rows = rows };
    }

    fn explainQueryPlan(self: *Connection, sql: []const u8) anyerror!Result {
        var parser = try Parser.init(self.allocator, sql);
        defer parser.deinit();
        var statement = try parser.parse();
        defer ast.deinit(self.allocator, &statement);
        if (statement != .select) return error.InvalidSql;
        const query = statement.select;
        var plan = try self.planSelectQuery(query);
        defer plan.deinit();
        const detail = try plan.explain(self.allocator);
        defer self.allocator.free(detail);
        const columns = [_][]const u8{"detail"};
        const resultColumns = try self.ownedColumns(&columns);
        var lines = std.mem.splitScalar(u8, detail, '\n');
        var rowList = std.ArrayList([]Value).empty;
        errdefer {
            for (rowList.items) |r| {
                for (r) |v| if (v == .text) self.allocator.free(v.text);
                self.allocator.free(r);
            }
            rowList.deinit(self.allocator);
        }
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const row = try self.allocator.alloc(Value, 1);
            row[0] = .{ .text = try self.allocator.dupe(u8, line) };
            try rowList.append(self.allocator, row);
        }
        const rows = try rowList.toOwnedSlice(self.allocator);
        return .{ .allocator = self.allocator, .columns = resultColumns, .rows = rows };
    }

    fn planSelectQuery(self: *Connection, query: anytype) !planner.QueryPlan {
        if (query.table) |tableName| {
            const parts = splitSchemaName(tableName);
            if (parts.qualifier) |qualifier| {
                const ref = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
                var stripped = query;
                stripped.table = parts.object;
                return planner.planSelect(self.allocator, self.storeFor(ref), stripped);
            }
        }
        return planner.planSelect(self.allocator, &self.store, query);
    }

    fn ownedColumns(self: *Connection, columns: []const []const u8) ![]const []const u8 {
        const result = try self.allocator.alloc([]const u8, columns.len);
        var count: usize = 0;
        errdefer {
            for (result[0..count]) |column| self.allocator.free(column);
            self.allocator.free(result);
        }
        for (columns, 0..) |column, index| {
            result[index] = try self.allocator.dupe(u8, column);
            count += 1;
        }
        return result;
    }
    fn createTableCommand(self: *Connection, value: anytype, parameters: []const Value) !Result {
        const target = try self.createTarget(value.name, value.temporary);
        if (target.store.find(target.name) != null) {
            if (value.ifNotExists) return try emptyResult(self.allocator);
            return error.TableExists;
        }
        // CREATE TABLE ... AS SELECT: shape comes from the select result.
        if (value.asSelectSql) |asSelectSql| {
            var source = try self.execute(asSelectSql, parameters);
            defer source.deinit();
            if (source.columns.len == 0) return error.ColumnCountMismatch;
            var defs = try self.allocator.alloc(ast.ColumnDef, source.columns.len);
            defer self.allocator.free(defs);
            for (source.columns, defs) |columnName, *def| {
                def.* = .{ .name = columnName, .typeName = "" };
            }
            for (0..source.columns.len) |colIndex| {
                for (source.rows) |row| {
                    const item = row[colIndex];
                    if (item == .null) continue;
                    defs[colIndex].typeName = switch (item) {
                        .integer => "INTEGER",
                        .real => "REAL",
                        .text => "TEXT",
                        .blob => "BLOB",
                        .null => "",
                    };
                    break;
                }
            }
            try target.store.createTableWithOptions(target.name, defs, &.{}, .{ .strict = value.strict, .withoutRowid = value.withoutRowid });
            // Populate rows via the INSERT ... SELECT path (triggers/FKs apply).
            // On insert failure, remove the empty table so CTAS is all-or-nothing.
            errdefer target.store.dropTable(target.name) catch {};
            const insertValue = .{
                .table = target.name,
                .columns = &[_][]const u8{},
                .rows = &[_][]const ast.Expr{},
                .selectSql = @as(?[]const u8, asSelectSql),
                .conflict = ast.ConflictPolicy.none,
                .conflictTargetColumns = &[_][]const u8{},
                .conflictTargetWhere = null,
                .upsertColumns = &[_][]const u8{},
                .upsertValues = &[_]ast.Expr{},
                .upsertWhere = null,
                .returning = &[_]ast.Projection{},
            };
            return try self.executeInsertAtomic(insertValue, parameters);
        }
        try target.store.createTableWithOptions(target.name, value.columns, value.constraints, .{ .strict = value.strict, .withoutRowid = value.withoutRowid });
        return try emptyResult(self.allocator);
    }
    fn alterTableCommand(self: *Connection, value: ast.AlterTable) !Result {
        switch (value) {
            .addColumn => |change| {
                const resolved = self.resolveTableName(change.table) orelse return error.UnknownTable;
                try self.storeFor(resolved.ref).addColumn(splitSchemaName(change.table).object, change.definition);
            },
            .renameTable => |change| {
                if (splitSchemaName(change.newName).qualifier != null) return error.InvalidSql;
                const resolved = self.resolveTableName(change.table) orelse return error.UnknownTable;
                try self.storeFor(resolved.ref).renameTable(splitSchemaName(change.table).object, change.newName);
            },
            .renameColumn => |change| {
                const resolved = self.resolveTableName(change.table) orelse return error.UnknownTable;
                try self.storeFor(resolved.ref).renameColumn(splitSchemaName(change.table).object, change.oldName, change.newName);
            },
            .dropColumn => |change| {
                const resolved = self.resolveTableName(change.table) orelse return error.UnknownTable;
                try self.storeFor(resolved.ref).dropColumn(splitSchemaName(change.table).object, change.column);
            },
        }
        return try emptyResult(self.allocator);
    }
    fn dropTableCommand(self: *Connection, name: []const u8, ifExists: bool) !Result {
        const resolved = self.resolveTableName(name) orelse {
            if (ifExists) return try emptyResult(self.allocator);
            const parts = splitSchemaName(name);
            if (parts.qualifier != null and self.resolveSchema(parts.qualifier.?) == null) return error.UnknownDatabase;
            return error.UnknownTable;
        };
        self.storeFor(resolved.ref).dropTable(splitSchemaName(name).object) catch |err| if (ifExists and err == error.UnknownTable) return try emptyResult(self.allocator) else return err;
        return try emptyResult(self.allocator);
    }
    fn createIndexCommand(self: *Connection, value: ast.IndexDef) !Result {
        const resolvedTable = self.resolveTableName(value.table) orelse return error.UnknownTable;
        const tableStore = self.storeFor(resolvedTable.ref);
        const nameParts = splitSchemaName(value.name);
        if (nameParts.qualifier) |qualifier| {
            const indexRef = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
            if (!std.meta.eql(indexRef, resolvedTable.ref)) return error.InvalidSql;
        }
        if (tableStore.findIndexConst(nameParts.object) != null and value.ifNotExists) return try emptyResult(self.allocator);
        var scoped = value;
        scoped.name = nameParts.object;
        scoped.table = resolvedTable.table.name;
        try tableStore.createIndex(scoped);
        return try emptyResult(self.allocator);
    }
    fn dropIndexCommand(self: *Connection, name: []const u8, ifExists: bool) !Result {
        const resolved = self.resolveIndexName(name) orelse {
            if (ifExists) return try emptyResult(self.allocator);
            const parts = splitSchemaName(name);
            if (parts.qualifier != null and self.resolveSchema(parts.qualifier.?) == null) return error.UnknownDatabase;
            return error.UnknownIndex;
        };
        self.storeFor(resolved.ref).dropIndex(splitSchemaName(name).object) catch |err| if (ifExists and err == error.UnknownIndex) return try emptyResult(self.allocator) else return err;
        return try emptyResult(self.allocator);
    }
    fn createViewCommand(self: *Connection, value: anytype) !Result {
        const target = try self.createTarget(value.name, value.temporary);
        if (target.store.findViewConst(target.name) != null and value.ifNotExists) return try emptyResult(self.allocator);
        try target.store.createView(target.name, value.sql);
        return try emptyResult(self.allocator);
    }
    fn dropViewCommand(self: *Connection, name: []const u8, ifExists: bool) !Result {
        const resolved = self.resolveViewName(name) orelse {
            if (ifExists) return try emptyResult(self.allocator);
            const parts = splitSchemaName(name);
            if (parts.qualifier != null and self.resolveSchema(parts.qualifier.?) == null) return error.UnknownDatabase;
            return error.UnknownView;
        };
        self.storeFor(resolved.ref).dropView(splitSchemaName(name).object) catch |err| if (ifExists and err == error.UnknownView) return try emptyResult(self.allocator) else return err;
        return try emptyResult(self.allocator);
    }
    fn createTriggerCommand(self: *Connection, value: ast.TriggerDef) !Result {
        if (value.timing == .insteadOf) return self.createViewTriggerCommand(value);
        const resolvedTable = self.resolveTableName(value.table) orelse return error.UnknownTable;
        const tableStore = self.storeFor(resolvedTable.ref);
        const nameParts = splitSchemaName(value.name);
        if (nameParts.qualifier) |qualifier| {
            const triggerRef = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
            if (!std.meta.eql(triggerRef, resolvedTable.ref)) return error.InvalidSql;
        }
        if (value.temporary and resolvedTable.ref != .temp) return error.InvalidSql;
        if (!value.temporary and resolvedTable.ref == .temp) return error.InvalidSql;
        if (tableStore.findTriggerConst(nameParts.object) != null and value.ifNotExists) return try emptyResult(self.allocator);
        var scoped = value;
        scoped.name = nameParts.object;
        scoped.table = resolvedTable.table.name;
        try tableStore.createTrigger(scoped);
        return try emptyResult(self.allocator);
    }

    /// `CREATE TRIGGER ... INSTEAD OF ... ON <view>`: the target must be a
    /// view (a table target fails `InvalidSql`). `UPDATE OF` names validate
    /// against the view's output columns.
    fn createViewTriggerCommand(self: *Connection, value: ast.TriggerDef) !Result {
        if (self.resolveTableName(value.table) != null) return error.InvalidSql;
        const resolvedView = self.resolveViewName(value.table) orelse return error.UnknownTable;
        const viewStore = self.storeFor(resolvedView.ref);
        const nameParts = splitSchemaName(value.name);
        if (nameParts.qualifier) |qualifier| {
            const triggerRef = self.resolveSchema(qualifier) orelse return error.UnknownDatabase;
            if (!std.meta.eql(triggerRef, resolvedView.ref)) return error.InvalidSql;
        }
        if (value.temporary and resolvedView.ref != .temp) return error.InvalidSql;
        if (!value.temporary and resolvedView.ref == .temp) return error.InvalidSql;
        if (viewStore.findTriggerConst(nameParts.object) != null and value.ifNotExists) return try emptyResult(self.allocator);
        if (value.updateOf.len != 0) {
            var shape = try self.viewShapeForDml(resolvedView.ref, resolvedView.view);
            defer self.freeViewShape(&shape);
            for (value.updateOf) |name| _ = columnIndex(&shape.table, name) catch return error.UnknownColumn;
        }
        var scoped = value;
        scoped.name = nameParts.object;
        scoped.table = resolvedView.view.name;
        try viewStore.createTrigger(scoped);
        return try emptyResult(self.allocator);
    }

    /// Fake row shape over a view's output columns so view DML reuses the
    /// table matching/eval/render paths. `table.columns` owns name/type
    /// dupes; release with `freeViewShape`. The table borrows the view name.
    const ViewShape = struct { table: Table };

    fn viewShapeForDml(self: *Connection, ref: SchemaRef, view: *const View) !ViewShape {
        var probe = try self.executeViewRows(ref, view.name, true);
        defer probe.deinit();
        const columns = try self.allocator.alloc(Column, probe.columns.len);
        errdefer self.allocator.free(columns);
        var made: usize = 0;
        errdefer {
            for (columns[0..made]) |*column| {
                self.allocator.free(column.name);
                self.allocator.free(column.typeName);
            }
        }
        for (probe.columns, 0..) |name, index| {
            const ownedName = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(ownedName);
            const ownedType = try self.allocator.dupe(u8, "");
            errdefer self.allocator.free(ownedType);
            columns[index] = .{ .name = ownedName, .typeName = ownedType, .primaryKey = false, .notNull = false };
            made += 1;
        }
        return .{ .table = .{ .name = view.name, .columns = columns, .constraints = &.{}, .rows = .empty } };
    }

    fn freeViewShape(self: *Connection, shape: *ViewShape) void {
        for (shape.table.columns) |*column| {
            self.allocator.free(column.name);
            self.allocator.free(column.typeName);
        }
        self.allocator.free(shape.table.columns);
    }

    /// Reads a view's rows (`LIMIT 0` when only output names are needed),
    /// qualifying temp/attached views so the probe hits the owning store.
    fn executeViewRows(self: *Connection, ref: SchemaRef, viewName: []const u8, namesOnly: bool) !Result {
        var quoted = std.ArrayList(u8).empty;
        defer quoted.deinit(self.allocator);
        const qualifier: ?[]const u8 = switch (ref) {
            .main => null,
            .temp => "temp",
            .attached => |index| self.attached.items[index].name,
        };
        if (qualifier) |schemaName| {
            try quoted.appendSlice(self.allocator, schemaName);
            try quoted.append(self.allocator, '.');
        }
        try quoted.append(self.allocator, '"');
        for (viewName) |byte| {
            if (byte == '"') try quoted.append(self.allocator, '"');
            try quoted.append(self.allocator, byte);
        }
        try quoted.append(self.allocator, '"');
        const sql = if (namesOnly)
            try std.fmt.allocPrint(self.allocator, "SELECT * FROM {s} LIMIT 0;", .{quoted.items})
        else
            try std.fmt.allocPrint(self.allocator, "SELECT * FROM {s};", .{quoted.items});
        defer self.allocator.free(sql);
        return self.execute(sql, &.{});
    }

    /// True when `store` holds an INSTEAD OF trigger for `event` on the view.
    fn hasViewTrigger(store: *const Schema, viewName: []const u8, event: ast.TriggerEvent) bool {
        for (store.triggers.items) |trigger| {
            if (trigger.timing == .insteadOf and trigger.event == event and std.ascii.eqlIgnoreCase(trigger.table, viewName)) return true;
        }
        return false;
    }

    /// Fires every matching INSTEAD OF trigger for one view row: WHEN and
    /// UPDATE OF filter, bodies render with NEW/OLD over the view shape and
    /// run under the shared recursion guard. BEFORE/AFTER triggers never
    /// fire on views.
    fn fireViewTriggers(self: *Connection, store: *Schema, shape: *const Table, viewName: []const u8, event: ast.TriggerEvent, newRow: ?[]const Value, oldRow: ?[]const Value, updatedColumns: []const []const u8) !void {
        const PendingBody = struct { name: []u8, sql: []u8 };
        var pending = std.ArrayList(PendingBody).empty;
        defer {
            for (pending.items) |item| {
                self.allocator.free(item.name);
                self.allocator.free(item.sql);
            }
            pending.deinit(self.allocator);
        }
        for (store.triggers.items) |trigger| {
            if (trigger.timing != .insteadOf) continue;
            if (trigger.event == event and std.ascii.eqlIgnoreCase(trigger.table, viewName)) {
                if (!trigger.firesOnUpdate(updatedColumns)) continue;
                if (!try self.triggerWhenMatched(shape, trigger, event, newRow, oldRow)) continue;
                const ownedName = try self.allocator.dupe(u8, trigger.name);
                errdefer self.allocator.free(ownedName);
                const sql = try self.renderTriggerBody(trigger.body, shape, event, newRow, oldRow);
                errdefer self.allocator.free(sql);
                try pending.append(self.allocator, .{ .name = ownedName, .sql = sql });
            }
        }
        for (pending.items) |item| try self.runTriggerBody(item.name, item.sql);
    }

    /// Resolves a row-independent INSERT expression into an owned value:
    /// binary/unary/scalar-call results already own their payload, anything
    /// else (literals, parameters, `CASE`, subqueries) is duped. `CASE` must
    /// copy because its branches pass borrowed values straight through.
    fn resolveViewValue(self: *Connection, expr: ast.Expr, parameters: []const Value) !Value {
        const resolved = try self.resolve(expr, parameters);
        return switch (expr) {
            .binary, .unary, .function => resolved,
            else => try self.copyValue(resolved),
        };
    }

    /// Resolves an UPDATE SET expression over a view row into an owned value
    /// (same ownership rule as `resolveViewValue`).
    fn evalViewValue(self: *Connection, shape: *const Table, row: []const Value, expr: ast.Expr, parameters: []const Value) !Value {
        const resolved = try self.eval(shape, row, expr, parameters);
        return switch (expr) {
            .binary, .unary, .function => resolved,
            else => try self.copyValue(resolved),
        };
    }

    /// `INSERT INTO <view>`: each row becomes a NEW view-shaped row routed
    /// to the view's INSTEAD OF INSERT triggers. Views without one fail
    /// `Unsupported`; conflict policies do not apply to view writes.
    fn insertIntoView(self: *Connection, store: *Schema, ref: SchemaRef, view: *const View, value: anytype, parameters: []const Value) !Result {
        var shape = try self.viewShapeForDml(ref, view);
        defer self.freeViewShape(&shape);
        try validateReturningColumns(&shape.table, value.returning);
        if (!hasViewTrigger(store, view.name, .insert)) return error.Unsupported;
        const width = shape.table.columns.len;
        var newRows = std.ArrayList([]Value).empty;
        defer {
            for (newRows.items) |row| self.freeCompoundRow(row);
            newRows.deinit(self.allocator);
        }
        if (value.selectSql) |selectSql| {
            var source = try self.execute(selectSql, parameters);
            defer source.deinit();
            for (source.rows) |sourceRow| {
                if (sourceRow.len != width) return error.ColumnCountMismatch;
                const owned = try self.allocator.alloc(Value, width);
                errdefer self.allocator.free(owned);
                for (sourceRow, 0..) |item, index| owned[index] = try self.copyValue(item);
                try newRows.append(self.allocator, owned);
            }
        } else for (value.rows) |rowExprs| {
            const owned = try self.allocator.alloc(Value, width);
            // Every slot starts NULL (frees as no-op); assigned slots own
            // their payload, so the errdefer below frees exactly those.
            for (owned) |*slot| slot.* = .null;
            errdefer {
                for (owned) |item| self.freeConcatText(item);
                self.allocator.free(owned);
            }
            if (value.columns.len == 0) {
                if (rowExprs.len != 0 and rowExprs.len != width) return error.ColumnCountMismatch;
                for (rowExprs, 0..) |expr, index| owned[index] = try self.resolveViewValue(expr, parameters);
            } else {
                if (value.columns.len != rowExprs.len) return error.ColumnCountMismatch;
                for (value.columns, rowExprs) |name, expr| {
                    const index = try columnIndex(&shape.table, name);
                    owned[index] = try self.resolveViewValue(expr, parameters);
                }
            }
            try newRows.append(self.allocator, owned);
        }
        var affected = std.ArrayList([]const Value).empty;
        defer affected.deinit(self.allocator);
        for (newRows.items) |newRow| {
            try self.fireViewTriggers(store, &shape.table, view.name, .insert, newRow, null, &.{});
            try affected.append(self.allocator, newRow);
        }
        if (value.returning.len > 0) return self.evaluateReturning(&shape.table, value.returning, affected.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = affected.items.len };
    }

    /// `UPDATE <view>`: matching view rows become OLD/NEW pairs routed to
    /// the view's INSTEAD OF UPDATE triggers (`UPDATE OF`/`WHEN` filter).
    /// `UPDATE..FROM` on views fails `Unsupported`.
    fn updateView(self: *Connection, store: *Schema, ref: SchemaRef, view: *const View, value: anytype, parameters: []const Value) !Result {
        if (value.from != null) return error.Unsupported;
        var shape = try self.viewShapeForDml(ref, view);
        defer self.freeViewShape(&shape);
        try validateReturningColumns(&shape.table, value.returning);
        if (!hasViewTrigger(store, view.name, .update)) return error.Unsupported;
        var probe = try self.executeViewRows(ref, view.name, false);
        defer probe.deinit();
        var candidates = std.ArrayList([]Value).empty;
        defer {
            for (candidates.items) |row| self.freeCompoundRow(row);
            candidates.deinit(self.allocator);
        }
        var affected = std.ArrayList([]const Value).empty;
        defer affected.deinit(self.allocator);
        for (probe.rows) |oldRow| {
            if (!(try self.matches(&shape.table, oldRow, value.condition, parameters))) continue;
            const candidate = try self.allocator.alloc(Value, oldRow.len);
            var filled: usize = 0;
            errdefer {
                for (candidate[0..filled]) |item| self.freeConcatText(item);
                self.allocator.free(candidate);
            }
            for (oldRow, 0..) |item, index| {
                candidate[index] = try self.copyValue(item);
                filled = index + 1;
            }
            for (value.columns, value.values) |name, expr| {
                const index = try columnIndex(&shape.table, name);
                self.freeConcatText(candidate[index]);
                candidate[index] = try self.evalViewValue(&shape.table, oldRow, expr, parameters);
            }
            try self.fireViewTriggers(store, &shape.table, view.name, .update, candidate, oldRow, value.columns);
            try candidates.append(self.allocator, candidate);
            try affected.append(self.allocator, candidate);
        }
        if (value.returning.len > 0) return self.evaluateReturning(&shape.table, value.returning, affected.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = affected.items.len };
    }

    /// `DELETE FROM <view>`: matching view rows route as OLD rows to the
    /// view's INSTEAD OF DELETE triggers.
    fn deleteView(self: *Connection, store: *Schema, ref: SchemaRef, view: *const View, value: anytype, parameters: []const Value) !Result {
        var shape = try self.viewShapeForDml(ref, view);
        defer self.freeViewShape(&shape);
        try validateReturningColumns(&shape.table, value.returning);
        if (!hasViewTrigger(store, view.name, .delete)) return error.Unsupported;
        var probe = try self.executeViewRows(ref, view.name, false);
        defer probe.deinit();
        var affected = std.ArrayList([]const Value).empty;
        defer affected.deinit(self.allocator);
        for (probe.rows) |oldRow| {
            if (!(try self.matches(&shape.table, oldRow, value.condition, parameters))) continue;
            try self.fireViewTriggers(store, &shape.table, view.name, .delete, null, oldRow, &.{});
            try affected.append(self.allocator, oldRow);
        }
        if (value.returning.len > 0) return self.evaluateReturning(&shape.table, value.returning, affected.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = affected.items.len };
    }
    fn createVirtualTableCommand(self: *Connection, value: ast.VirtualTableDef) !Result {
        const target = try self.createTarget(value.name, false);
        if (target.store.find(target.name) != null) {
            if (value.ifNotExists) return try emptyResult(self.allocator);
            return error.TableExists;
        }
        try target.store.createVirtualTable(target.name, value.module, value.arguments);
        return try emptyResult(self.allocator);
    }
    fn dropTriggerCommand(self: *Connection, name: []const u8, ifExists: bool) !Result {
        const resolved = self.resolveTriggerName(name) orelse {
            if (ifExists) return try emptyResult(self.allocator);
            const parts = splitSchemaName(name);
            if (parts.qualifier != null and self.resolveSchema(parts.qualifier.?) == null) return error.UnknownDatabase;
            return error.UnknownTrigger;
        };
        self.storeFor(resolved.ref).dropTrigger(splitSchemaName(name).object) catch |err| if (ifExists and err == error.UnknownTrigger) return try emptyResult(self.allocator) else return err;
        return try emptyResult(self.allocator);
    }

    fn setupCtes(self: *Connection, ctes: []const ast.CteDef, recursive: bool, parameters: []const Value) anyerror!usize {
        var created: usize = 0;
        errdefer self.teardownCtes(ctes[0..created]);
        for (ctes) |cte| {
            var source = try self.execute(cte.querySql, parameters);
            defer source.deinit();
            if (cte.columns.len != 0 and cte.columns.len != source.columns.len) return error.ColumnCountMismatch;
            const definitions = try self.allocator.alloc(ast.ColumnDef, source.columns.len);
            defer self.allocator.free(definitions);
            for (source.columns, 0..) |column, index| {
                const resolved = if (cte.columns.len != 0) cte.columns[index] else column;
                definitions[index] = .{ .name = resolved, .typeName = if (source.rows.len == 0) "" else source.rows[0][index].typeName() };
            }
            try self.store.createTable(cte.name, definitions, &.{});
            const tbl = self.store.find(cte.name).?;
            for (source.rows) |row| try self.store.appendRow(tbl, row);
            if (cte.recursiveSql) |recursiveSql| {
                if (!recursive) return error.Unsupported;
                if (cte.recursiveAll) {
                    var acc = std.ArrayList([]Value).empty;
                    defer {
                        for (acc.items) |row| {
                            for (row) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                            self.allocator.free(row);
                        }
                        acc.deinit(self.allocator);
                    }
                    for (tbl.rows.items) |row| try acc.append(self.allocator, try self.cloneCompoundRow(row.values));
                    var iteration: usize = 0;
                    while (iteration < 1000) : (iteration += 1) {
                        var next = try self.execute(recursiveSql, parameters);
                        defer next.deinit();
                        if (next.rows.len == 0) break;
                        for (next.rows) |row| try acc.append(self.allocator, try self.cloneCompoundRow(row));
                        try self.store.truncateTable(cte.name);
                        const batch = self.store.find(cte.name).?;
                        for (next.rows) |row| try self.store.appendRow(batch, row);
                    } else return error.RecursiveCteLimit;
                    try self.store.truncateTable(cte.name);
                    const full = self.store.find(cte.name).?;
                    for (acc.items) |row| try self.store.appendRow(full, row);
                } else {
                    var iteration: usize = 0;
                    while (iteration < 1000) : (iteration += 1) {
                        var next = try self.execute(recursiveSql, parameters);
                        defer next.deinit();
                        var added: usize = 0;
                        for (next.rows) |row| {
                            var exists = false;
                            for (tbl.rows.items) |existing| if (rowsEqual(existing.values, row)) {
                                exists = true;
                                break;
                            };
                            if (!exists) {
                                try self.store.appendRow(tbl, row);
                                added += 1;
                            }
                        }
                        if (added == 0) break;
                    } else return error.RecursiveCteLimit;
                }
            }
            try self.activeCtes.append(self.allocator, cte.name);
            created += 1;
        }
        return created;
    }

    fn teardownCtes(self: *Connection, ctes: []const ast.CteDef) void {
        var remaining = ctes.len;
        while (remaining > 0) {
            remaining -= 1;
            if (self.activeCtes.items.len != 0) _ = self.activeCtes.pop();
            self.store.dropTable(ctes[remaining].name) catch {};
        }
    }

    fn cteActive(self: *Connection, name: []const u8) bool {
        for (self.activeCtes.items) |active| if (std.ascii.eqlIgnoreCase(active, name)) return true;
        return false;
    }

    fn executeWith(self: *Connection, value: ast.WithSelect, parameters: []const Value) anyerror!Result {
        const created = try self.setupCtes(value.ctes, value.recursive, parameters);
        defer self.teardownCtes(value.ctes[0..created]);
        return self.execute(value.bodySql, parameters);
    }

    fn executeCompound(self: *Connection, compound: ast.CompoundSelect, parameters: []const Value) anyerror!Result {
        return self.executeCompoundWithOuter(compound, parameters, null);
    }

    fn compoundRowsContain(rows: []const []Value, row: []const Value) bool {
        for (rows) |existing| {
            if (existing.len != row.len) continue;
            var same = true;
            for (existing, row) |a, b| {
                if (a == .null and b == .null) continue;
                if (!compare(a, .equal, b)) {
                    same = false;
                    break;
                }
            }
            if (same) return true;
        }
        return false;
    }

    fn cloneCompoundRow(self: *Connection, row: []const Value) ![]Value {
        const cloned = try self.allocator.alloc(Value, row.len);
        for (row, 0..) |v, idx| cloned[idx] = try self.copyValue(v);
        return cloned;
    }

    fn freeCompoundRow(self: *Connection, row: []Value) void {
        for (row) |v| if (v == .text) self.allocator.free(v.text) else if (v == .blob) self.allocator.free(v.blob);
        self.allocator.free(row);
    }

    fn appendCompoundClone(self: *Connection, list: *std.ArrayList([]Value), row: []const Value) !void {
        const cloned = try self.cloneCompoundRow(row);
        errdefer self.freeCompoundRow(cloned);
        try list.append(self.allocator, cloned);
    }

    fn dedupCompoundRows(self: *Connection, list: *std.ArrayList([]Value)) void {
        var keep: usize = 0;
        while (keep < list.items.len) : (keep += 1) {
            var scan: usize = keep + 1;
            while (scan < list.items.len) {
                if (compoundRowsContain(list.items[keep .. keep + 1], list.items[scan])) {
                    self.freeCompoundRow(list.orderedRemove(scan));
                } else scan += 1;
            }
        }
    }

    fn mergeCompoundRightIntoLeft(self: *Connection, acc: *Result, right: *Result, op: ast.CompoundOp) !void {
        defer right.deinit();
        if (acc.columns.len != right.columns.len) return error.SchemaMismatch;
        var list = std.ArrayList([]Value).fromOwnedSlice(@constCast(acc.rows));
        errdefer acc.rows = list.items;
        switch (op) {
            .unionAllOp => {
                for (right.rows) |row| try self.appendCompoundClone(&list, row);
            },
            .unionOp => {
                self.dedupCompoundRows(&list);
                for (right.rows) |row| if (!compoundRowsContain(list.items, row)) try self.appendCompoundClone(&list, row);
            },
            .intersectOp => {
                var keep: usize = 0;
                while (keep < list.items.len) {
                    if (!compoundRowsContain(right.rows, list.items[keep])) {
                        self.freeCompoundRow(list.orderedRemove(keep));
                    } else keep += 1;
                }
                self.dedupCompoundRows(&list);
            },
            .exceptOp => {
                var keep: usize = 0;
                while (keep < list.items.len) {
                    if (compoundRowsContain(right.rows, list.items[keep])) {
                        self.freeCompoundRow(list.orderedRemove(keep));
                    } else keep += 1;
                }
                self.dedupCompoundRows(&list);
            },
        }
        acc.rows = try list.toOwnedSlice(self.allocator);
    }

    fn finalizeCompound(self: *Connection, result: *Result, orders: []const ast.Order, limit: ?usize, offset: ?usize) !void {
        if (orders.len != 0) {
            const sortKeys = try self.allocator.alloc(ResolvedSortKey, orders.len);
            defer self.allocator.free(sortKeys);
            for (orders, 0..) |ord, keyIndex| {
                var sortIdx: ?usize = null;
                if (std.fmt.parseInt(usize, ord.column, 10)) |pos| {
                    if (pos >= 1 and pos <= result.columns.len) sortIdx = pos - 1;
                } else |_| {
                    for (result.columns, 0..) |colName, idx| {
                        if (std.ascii.eqlIgnoreCase(colName, ord.column)) {
                            sortIdx = idx;
                            break;
                        }
                    }
                    if (sortIdx == null) {
                        const want = splitQualifier(ord.column).column;
                        for (result.columns, 0..) |colName, idx| {
                            if (std.ascii.eqlIgnoreCase(splitQualifier(colName).column, want)) {
                                sortIdx = idx;
                                break;
                            }
                        }
                    }
                }
                sortKeys[keyIndex] = .{ .colIdx = sortIdx orelse return error.UnknownColumn, .descending = ord.descending, .collate = ord.collate, .nullsFirst = ord.nullsFirst };
            }
            const SortCtx = struct {
                keys: []const ResolvedSortKey,
                pub fn lessThan(ctx: @This(), a: []Value, b: []Value) bool {
                    return compareRowsByKeys(a, b, ctx.keys) == .lt;
                }
            };
            std.sort.pdq([]Value, @constCast(result.rows), SortCtx{ .keys = sortKeys }, SortCtx.lessThan);
        }
        const startIdx: usize = offset orelse 0;
        var keptCount: usize = 0;
        for (result.rows, 0..) |_, position| {
            if (position < startIdx) continue;
            if (limit) |lim| if (keptCount >= lim) break;
            keptCount += 1;
        }
        const newRows = try self.allocator.alloc([]Value, keptCount);
        var write: usize = 0;
        for (result.rows, 0..) |row, position| {
            var capped = false;
            if (limit) |lim| capped = write >= lim;
            if (position < startIdx or capped) {
                self.freeCompoundRow(row);
                continue;
            }
            newRows[write] = row;
            write += 1;
        }
        self.allocator.free(result.rows);
        result.rows = newRows;
    }

    fn executeCompoundWithOuter(self: *Connection, compound: ast.CompoundSelect, parameters: []const Value, outer: ?*const OuterRow) anyerror!Result {
        var left = try self.executeWithOuter(compound.leftSql, parameters, outer);
        errdefer left.deinit();
        var right = try self.executeWithOuter(compound.rightSql, parameters, outer);
        try self.mergeCompoundRightIntoLeft(&left, &right, compound.op);
        try self.finalizeCompound(&left, compound.orders, compound.limit, compound.offset);
        return left;
    }

    fn executeCompoundForDsl(pointer: *anyopaque, arms: []const @import("../dsl/ast_builder.zig").CompoundArm, ops: []const ast.CompoundOp, orders: []const ast.Order, limit: ?usize, offset: ?usize) anyerror!Result {
        const self: *Connection = @ptrCast(@alignCast(pointer));
        return self.executeCompoundArms(arms, ops, orders, limit, offset);
    }

    fn executeCompoundArms(self: *Connection, arms: []const @import("../dsl/ast_builder.zig").CompoundArm, ops: []const ast.CompoundOp, orders: []const ast.Order, limit: ?usize, offset: ?usize) anyerror!Result {
        if (arms.len < 2 or ops.len != arms.len - 1) return error.InvalidSql;
        var acc = try self.executeDslStatement(arms[0].stmt, arms[0].ctes, arms[0].recursive);
        errdefer acc.deinit();
        for (arms[1..], ops) |arm, op| {
            var nxt = try self.executeDslStatement(arm.stmt, arm.ctes, arm.recursive);
            try self.mergeCompoundRightIntoLeft(&acc, &nxt, op);
        }
        try self.finalizeCompound(&acc, orders, limit, offset);
        return acc;
    }

    fn appendTriggerValue(output: *std.ArrayList(u8), allocator: std.mem.Allocator, value: Value) !void {
        switch (value) {
            .null => try output.appendSlice(allocator, "NULL"),
            .integer => |number| {
                const text = try std.fmt.allocPrint(allocator, "{d}", .{number});
                defer allocator.free(text);
                try output.appendSlice(allocator, text);
            },
            .real => |number| {
                const text = try std.fmt.allocPrint(allocator, "{d}", .{number});
                defer allocator.free(text);
                try output.appendSlice(allocator, text);
            },
            .text => |text| {
                try output.append(allocator, '\'');
                for (text) |byte| {
                    if (byte == '\'') try output.append(allocator, '\'');
                    try output.append(allocator, byte);
                }
                try output.append(allocator, '\'');
            },
            .blob => |blob| {
                try output.appendSlice(allocator, "X'");
                const hex = "0123456789ABCDEF";
                for (blob) |byte| {
                    try output.append(allocator, hex[byte >> 4]);
                    try output.append(allocator, hex[byte & 15]);
                }
                try output.append(allocator, '\'');
            },
        }
    }

    fn renderTriggerBody(self: *Connection, body: []const u8, tbl: *const Table, event: ast.TriggerEvent, newRow: ?[]const Value, oldRow: ?[]const Value) ![]u8 {
        var output = std.ArrayList(u8).empty;
        errdefer output.deinit(self.allocator);
        var index: usize = 0;
        while (index < body.len) {
            if (index + 4 < body.len and (std.ascii.eqlIgnoreCase(body[index .. index + 4], "NEW.") or std.ascii.eqlIgnoreCase(body[index .. index + 4], "OLD."))) {
                const isNew = std.ascii.eqlIgnoreCase(body[index .. index + 4], "NEW.");
                var end = index + 4;
                while (end < body.len and (std.ascii.isAlphanumeric(body[end]) or body[end] == '_')) : (end += 1) {}
                const name = body[index + 4 .. end];
                const column = columnIndex(tbl, name) catch {
                    try output.append(self.allocator, body[index]);
                    index += 1;
                    continue;
                };
                const row = if (isNew) newRow else oldRow;
                if (row == null or (isNew and event == .delete) or (!isNew and event == .insert)) return error.InvalidSql;
                try appendTriggerValue(&output, self.allocator, row.?[column]);
                index = end;
            } else {
                try output.append(self.allocator, body[index]);
                index += 1;
            }
        }
        return try output.toOwnedSlice(self.allocator);
    }

    fn triggerWhenMatched(self: *Connection, tbl: *const Table, trigger: anytype, event: ast.TriggerEvent, newRow: ?[]const Value, oldRow: ?[]const Value) anyerror!bool {
        const whenSql = trigger.whenSql orelse return true;
        const rendered = try self.renderTriggerBody(whenSql, tbl, event, newRow, oldRow);
        defer self.allocator.free(rendered);
        const wrapped = try std.fmt.allocPrint(self.allocator, "SELECT ({s})", .{rendered});
        defer self.allocator.free(wrapped);
        var result = try self.execute(wrapped, &.{});
        defer result.deinit();
        if (result.rows.len == 0 or result.at(0).len == 0) return false;
        return isTruthy(result.at(0)[0]);
    }

    fn fireTriggers(self: *Connection, store: *Schema, tbl: *const Table, timing: ast.TriggerTiming, event: ast.TriggerEvent, newRow: ?[]const Value, oldRow: ?[]const Value, updatedColumns: []const []const u8) anyerror!void {
        const tableName = tbl.name;
        const PendingBody = struct { name: []u8, sql: []u8 };
        var pending = std.ArrayList(PendingBody).empty;
        defer {
            for (pending.items) |item| {
                self.allocator.free(item.name);
                self.allocator.free(item.sql);
            }
            pending.deinit(self.allocator);
        }
        // Row-level triggers fire with NEW/OLD; statement-level fire once
        // per statement with NULL row bindings (tracked in statement-level
        // sets so multi-row DML does not re-fire them).
        const statementKey = try self.statementTriggerKey(tbl, timing, event);
        defer if (statementKey) |key| self.allocator.free(key);
        var statementAlreadyFired = false;
        if (statementKey) |key| statementAlreadyFired = self.statementTriggerFired(key);
        for (store.triggers.items) |trigger| {
            if (trigger.timing != timing) continue;
            if (trigger.event == event and std.ascii.eqlIgnoreCase(trigger.table, tableName)) {
                if (!trigger.firesOnUpdate(updatedColumns)) continue;
                if (!trigger.eachRow) {
                    if (statementAlreadyFired) continue;
                }
                if (!try self.triggerWhenMatched(tbl, trigger, event, if (trigger.eachRow) newRow else null, if (trigger.eachRow) oldRow else null)) continue;
                if (!trigger.eachRow) {
                    if (statementKey) |key| try self.markStatementTriggerFired(key);
                    statementAlreadyFired = true;
                }
                const ownedName = try self.allocator.dupe(u8, trigger.name);
                errdefer self.allocator.free(ownedName);
                const sql = try self.renderTriggerBody(trigger.body, tbl, event, if (trigger.eachRow) newRow else null, if (trigger.eachRow) oldRow else null);
                errdefer self.allocator.free(sql);
                try pending.append(self.allocator, .{ .name = ownedName, .sql = sql });
            }
        }
        for (pending.items) |item| try self.runTriggerBody(item.name, item.sql);
    }

    /// Key for de-duplicating FOR EACH STATEMENT triggers within one statement.
    /// Uses timing+event+table so multi-row DML fires each statement trigger once.
    fn statementTriggerKey(self: *Connection, tbl: *const Table, timing: ast.TriggerTiming, event: ast.TriggerEvent) !?[]u8 {
        return try std.fmt.allocPrint(self.allocator, "{s}|{s}|{s}", .{ @tagName(timing), @tagName(event), tbl.name });
    }

    fn statementTriggerFired(self: *Connection, key: []const u8) bool {
        for (self.statementTriggersFired.items) |active| if (std.mem.eql(u8, active, key)) return true;
        return false;
    }

    fn markStatementTriggerFired(self: *Connection, key: []const u8) !void {
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.statementTriggersFired.append(self.allocator, owned);
    }

    /// Runs one rendered trigger body under the recursion guard: re-entry
    /// runs only with `recursiveTriggers`, past `maxTriggerDepth` fails.
    /// Bodies run through budgeted `exec`, so multi-statement bodies work
    /// for table and INSTEAD OF triggers alike while oversized bodies fail
    /// `SqlTooBig` (`limits.max_trigger_steps`). Shared by both paths.
    fn runTriggerBody(self: *Connection, name: []const u8, sql: []const u8) !void {
        if (self.triggerOnStack(name)) {
            if (!self.recursiveTriggers) return;
            if (self.triggerStack.items.len >= maxTriggerDepth) return error.TriggerDepthExceeded;
        } else if (self.triggerStack.items.len >= maxTriggerDepth) {
            return error.TriggerDepthExceeded;
        }
        const owned = try self.allocator.dupe(u8, name);
        try self.triggerStack.append(self.allocator, owned);
        var result = self.execBudgeted(sql, limits.max_trigger_steps) catch |err| {
            const dropped = self.triggerStack.pop() orelse unreachable;
            self.allocator.free(dropped);
            return err;
        };
        result.deinit();
        const dropped = self.triggerStack.pop() orelse unreachable;
        self.allocator.free(dropped);
    }

    fn triggerOnStack(self: *Connection, name: []const u8) bool {
        for (self.triggerStack.items) |active| if (std.ascii.eqlIgnoreCase(active, name)) return true;
        return false;
    }

    fn resolve(self: *Connection, expr: ast.Expr, parameters: []const Value) !Value {
        return self.evalContext(null, &.{}, expr, parameters, null);
    }

    /// Evaluate a LIMIT/OFFSET expression to a non-negative count.
    /// Negative or non-numeric results become null (unlimited / no skip),
    /// matching SQLite's "no upper bound" rule for negative LIMIT.
    fn evalLimitOffset(self: *Connection, expr: ast.Expr, parameters: []const Value) !?usize {
        const raw = try self.resolve(expr, parameters);
        defer if (evalOwnsResult(expr)) self.freeConcatText(raw);
        return switch (raw) {
            .null => null,
            .integer => |i| if (i < 0) null else @intCast(i),
            .real => |r| if (r < 0 or r != std.math.trunc(r) or r > @as(f64, @floatFromInt(std.math.maxInt(usize)))) null else @intCast(@as(i64, @intFromFloat(r))),
            .text => |t| blk: {
                const trimmed = std.mem.trim(u8, t, " \t\r\n");
                if (std.fmt.parseInt(i64, trimmed, 10)) |i| {
                    break :blk if (i < 0) null else @as(?usize, @intCast(i));
                } else |_| {
                    break :blk null;
                }
            },
            else => null,
        };
    }

    /// True when `groupBy`/`groupByExprs` is the simple single-identifier
    /// case the legacy single-column paths already handle.
    fn simpleSingleGroupBy(value: anytype) bool {
        return value.groupBy != null and value.groupByExprs.len == 1 and value.groupByExprs[0] == .identifier;
    }

    fn copyValue(self: *Connection, value: Value) !Value {
        return switch (value) {
            .text => |bytes| .{ .text = try self.allocator.dupe(u8, bytes) },
            .blob => |bytes| .{ .blob = try self.allocator.dupe(u8, bytes) },
            else => value,
        };
    }

    fn freeResolvedTemps(self: *Connection, tbl: *const Table, row: []Value, columns: []const []const u8, rowExprs: []const ast.Expr) void {
        if (columns.len == 0) {
            var nonGenIdx: usize = 0;
            for (tbl.columns, 0..) |column, index| {
                if (column.generatedExpr == null) {
                    if (nonGenIdx < rowExprs.len) {
                        const expr = rowExprs[nonGenIdx];
                        if (evalOwnsResult(expr)) self.freeConcatText(row[index]);
                        nonGenIdx += 1;
                    }
                }
            }
            return;
        }
        for (columns, rowExprs) |name, expr| {
            if (!evalOwnsResult(expr)) continue;
            const index = columnIndex(tbl, name) catch continue;
            self.freeConcatText(row[index]);
        }
    }

    fn freeValueList(self: *Connection, seen: *std.ArrayList(Value)) void {
        for (seen.items) |value| switch (value) {
            .text => |bytes| self.allocator.free(bytes),
            .blob => |bytes| self.allocator.free(bytes),
            else => {},
        };
        seen.deinit(self.allocator);
    }

    fn noteDistinct(self: *Connection, seen: *std.ArrayList(Value), candidate: Value) !bool {
        for (seen.items) |prior| if (compare(prior, .equal, candidate)) return true;
        try seen.append(self.allocator, try self.copyValue(candidate));
        return false;
    }

    fn columnIndex(tbl: *const Table, name: []const u8) !usize {
        for (tbl.columns, 0..) |column, index| if (std.ascii.eqlIgnoreCase(column.name, name)) return index;
        return error.UnknownColumn;
    }

    fn isNocase(collate: ?[]const u8) bool {
        return compareBridge.isNocase(collate);
    }

    fn compare(left: Value, op: ast.CompareOp, right: Value) bool {
        return compareBridge.compare(left, op, right);
    }

    fn compareCollated(left: Value, op: ast.CompareOp, right: Value, collate: ?[]const u8) bool {
        return compareBridge.compareCollated(left, op, right, collate);
    }

    /// Collation carried by a `.collate` operand wrapper, if any.
    fn collateOfExpr(expr: ast.Expr) ?[]const u8 {
        return if (expr == .collate) expr.collate.name else null;
    }

    /// Frees a resolved temp superseded by STRICT coercion: only when the
    /// temp was caller-owned (binary/unary/scalar-call per
    /// `evalOwnsResult`) and the coercion dropped its payload (converted
    /// to another type or replaced by a fresh rendering). Pass-through
    /// and borrowed temps stay untouched.
    fn freeSupersededStrictTemp(self: *Connection, expr: ast.Expr, old: Value, new: Value) void {
        if (!evalOwnsResult(expr)) return;
        const dropped = switch (old) {
            .text => |t| if (new == .text) new.text.ptr != t.ptr else true,
            .blob => |b| if (new == .blob) new.blob.ptr != b.ptr else true,
            else => false,
        };
        if (dropped) self.freeConcatText(old);
    }

    /// True when `evalContext` on `expr` always yields an owned text/blob
    /// the caller must release with `freeConcatText`. Binary/unary ops and
    /// scalar calls allocate (or return scalars, which free ignores);
    /// literals, parameters, and column references borrow. `CASE` is
    /// excluded on purpose: its branches pass borrowed values straight
    /// through, so freeing a `caseExpr` result can free borrowed memory.
    /// A `.collate` wrapper inherits its inner expression's ownership.
    fn evalOwnsResult(expr: ast.Expr) bool {
        return switch (expr) {
            .binary, .unary, .function => true,
            .collate => |node| evalOwnsResult(node.expr.*),
            else => false,
        };
    }

    fn nullSafeEqual(left: Value, right: Value, collate: ?[]const u8) bool {
        return compareBridge.nullSafeEqual(left, right, collate);
    }

    /// HAVING arm comparison: null checks and null-safe equality for the
    /// IS family (which plain `compare` reports false for), ordering
    /// comparison otherwise. HAVING arms carry no COLLATE, so the binary
    /// default applies.
    fn havingCompare(leftValue: Value, op: ast.CompareOp, rightValue: Value) bool {
        return switch (op) {
            .isNull => leftValue == .null,
            .isNotNull => leftValue != .null,
            .isValue, .isNotDistinct => compareBridge.nullSafeEqual(leftValue, rightValue, null),
            .isNotValue, .isDistinct => !compareBridge.nullSafeEqual(leftValue, rightValue, null),
            .isTrue => functions.scalar.isTruthyValue(leftValue),
            .isNotTrue => !functions.scalar.isTruthyValue(leftValue),
            .isFalse => leftValue != .null and !functions.scalar.isTruthyValue(leftValue),
            .isNotFalse => !(leftValue != .null and !functions.scalar.isTruthyValue(leftValue)),
            else => compareBridge.compare(leftValue, op, rightValue),
        };
    }

    fn matches(self: *Connection, tbl: *const Table, row: []const Value, condition: ?ast.Conditions, parameters: []const Value) anyerror!bool {
        return self.matchesContext(tbl, row, condition, parameters, null);
    }

    fn matchesContext(self: *Connection, tbl: *const Table, row: []const Value, condition: ?ast.Conditions, parameters: []const Value, outer: ?*const OuterRow) anyerror!bool {
        if (condition) |items| {
            var total = false;
            var group = true;
            var started = false;
            for (items) |item| {
                const itemResult = if ((item.op == .exists or item.op == .notExists) and item.tableScan != null) tableScanExists: {
                    const ts = item.tableScan.?;
                    const resolvedInner = self.resolveTableName(ts.table) orelse return error.UnknownTable;
                    const inner = resolvedInner.table;
                    const currentOuter = OuterRow{ .table = tbl, .alias = if (outer) |o| (if (o.table == tbl) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl) outer.?.prev else outer };
                    var found = false;
                    for (inner.rows.items) |innerRow| {
                        const matched = if (ts.conditions) |conds| try self.matchesContext(inner, innerRow.values, conds, parameters, &currentOuter) else true;
                        if (matched) {
                            found = true;
                            break;
                        }
                    }
                    break :tableScanExists if (item.op == .exists) found else !found;
                } else if (item.op == .exists or item.op == .notExists) blk: {
                    const sql = item.subquery orelse return error.InvalidSql;
                    const currentOuter = OuterRow{ .table = tbl, .alias = if (outer) |o| (if (o.table == tbl) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl) outer.?.prev else outer };
                    var sub = try self.executeWithOuter(sql, parameters, &currentOuter);
                    defer sub.deinit();
                    const hasRows = sub.rows.len > 0;
                    break :blk if (item.op == .exists) hasRows else !hasRows;
                } else blk: {
                    const current = if (item.leftExpr) |left| try self.evalContext(tbl, row, left, parameters, outer) else currentColumn: {
                        const parts = splitQualifier(item.column);
                        if (parts.qualifier.len != 0) {
                            const outerAlias = if (outer) |ctx| ctx.alias else null;
                            if (groupQualifierMatches(parts.qualifier, tbl, outerAlias)) {
                                break :currentColumn row[try columnIndex(tbl, parts.column)];
                            }
                            var currOuter = outer;
                            while (currOuter) |ctx| {
                                if (groupQualifierMatches(parts.qualifier, ctx.table, ctx.alias)) {
                                    break :currentColumn ctx.values[try columnIndex(ctx.table, parts.column)];
                                }
                                currOuter = ctx.prev;
                            }
                            break :currentColumn row[try columnIndex(tbl, parts.column)];
                        }
                        if (columnIndex(tbl, item.column)) |idx| {
                            break :currentColumn row[idx];
                        } else |_| {
                            var currOuter = outer;
                            while (currOuter) |ctx| {
                                if (columnIndex(ctx.table, item.column)) |idx| {
                                    break :currentColumn ctx.values[idx];
                                } else |_| {}
                                currOuter = ctx.prev;
                            }
                        }
                        break :currentColumn row[try columnIndex(tbl, item.column)];
                    };
                    defer if (item.leftExpr) |left| {
                        if (evalOwnsResult(left)) self.freeConcatText(current);
                    };
                    const base: bool = if (item.op == .isTrue) functions.scalar.isTruthyValue(current) else if (item.op == .isNotTrue) !functions.scalar.isTruthyValue(current) else if (item.op == .isFalse) current != .null and !functions.scalar.isTruthyValue(current) else if (item.op == .isNotFalse) !(current != .null and !functions.scalar.isTruthyValue(current)) else if (item.op == .isNull) current == .null else if (item.op == .isNotNull) current != .null else if (item.op == .isValue or item.op == .isNotValue or item.op == .isDistinct or item.op == .isNotDistinct) nullSafeBlk: {
                        const rhs = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(rhs);
                        const eq = nullSafeEqual(current, rhs, item.collate);
                        break :nullSafeBlk if (item.op == .isValue or item.op == .isNotDistinct) eq else !eq;
                    } else if (item.op == .in and item.subquery != null) inSubquery: {
                        const sql = item.subquery orelse return error.InvalidSql;
                        const currentOuter = OuterRow{ .table = tbl, .alias = if (outer) |o| (if (o.table == tbl) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl) outer.?.prev else outer };
                        var subquery = try self.executeWithOuter(sql, parameters, &currentOuter);
                        defer subquery.deinit();
                        var found = false;
                        if (subquery.columns.len == 1) for (subquery.rows) |subqueryRow| if (subqueryRow.len != 0 and compareCollated(current, .equal, subqueryRow[0], item.collate)) {
                            found = true;
                            break;
                        };
                        break :inSubquery found;
                    } else if ((item.op == .in or item.op == .notIn) and item.tableScan != null) tableScanIn: {
                        if (current == .null) break :tableScanIn false;
                        const scan = item.tableScan.?;
                        const resolvedScan = self.resolveTableName(scan.table) orelse return error.UnknownTable;
                        const inner = resolvedScan.table;
                        const scanIdx = try columnIndex(inner, scan.column);
                        var scanFound = false;
                        for (inner.rows.items) |innerRow| if (compareCollated(current, .equal, innerRow.values[scanIdx], item.collate)) {
                            scanFound = true;
                            break;
                        };
                        break :tableScanIn if (item.op == .in) scanFound else !scanFound;
                    } else if (item.op == .notIn and item.subquery != null) notInSubquery: {
                        if (current == .null) break :notInSubquery false;
                        const sql = item.subquery orelse return error.InvalidSql;
                        const currentOuter = OuterRow{ .table = tbl, .alias = if (outer) |o| (if (o.table == tbl) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl) outer.?.prev else outer };
                        var subquery = try self.executeWithOuter(sql, parameters, &currentOuter);
                        defer subquery.deinit();
                        var found = false;
                        if (subquery.columns.len == 1) for (subquery.rows) |subqueryRow| if (subqueryRow.len != 0 and compareCollated(current, .equal, subqueryRow[0], item.collate)) {
                            found = true;
                            break;
                        };
                        break :notInSubquery !found;
                    } else if ((item.op == .in or item.op == .notIn) and item.listValues.len != 0) listValues: {
                        if (current == .null) break :listValues false;
                        var found = false;
                        for (item.listValues) |candidate| {
                            const candVal = try self.evalContext(tbl, row, candidate, parameters, outer);
                            defer if (evalOwnsResult(candidate)) self.freeConcatText(candVal);
                            const candCollation = item.collate orelse collateOfExpr(candidate);
                            if (compareCollated(current, .equal, candVal, candCollation)) {
                                found = true;
                                break;
                            }
                        }
                        break :listValues if (item.op == .in) found else !found;
                    } else if (item.op == .between or item.op == .notBetween) betweenPattern: {
                        if (current == .null) break :betweenPattern false;
                        const lower = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(lower);
                        const upperSrc = item.value2 orelse return error.InvalidSql;
                        const upper = try self.evalContext(tbl, row, upperSrc, parameters, outer);
                        defer if (evalOwnsResult(upperSrc)) self.freeConcatText(upper);
                        const lowerCollation = item.collate orelse collateOfExpr(item.value);
                        const upperCollation = item.collate orelse collateOfExpr(upperSrc);
                        const inRange = compareCollated(current, .greaterEqual, lower, lowerCollation) and compareCollated(current, .lessEqual, upper, upperCollation);
                        break :betweenPattern if (item.op == .between) inRange else !inRange;
                    } else if (item.op == .like or item.op == .notLike) likePattern: {
                        const pattern = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(pattern);
                        var escapeValue: ?Value = null;
                        if (item.escape) |escapeExpr| escapeValue = try self.evalContext(tbl, row, escapeExpr, parameters, outer);
                        defer if (item.escape) |escapeExpr| {
                            if (escapeValue) |escapeVal| if (evalOwnsResult(escapeExpr)) self.freeConcatText(escapeVal);
                        };
                        const tri = try self.evalPattern(current, pattern, escapeValue, false);
                        break :likePattern if (tri) |matched| (if (item.op == .like) matched else !matched) else false;
                    } else if (item.op == .glob or item.op == .notGlob) globPattern: {
                        const pattern = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(pattern);
                        const tri = try self.evalPattern(current, pattern, null, true);
                        break :globPattern if (tri) |matched| (if (item.op == .glob) matched else !matched) else false;
                    } else if (item.op == .regexp or item.op == .notRegexp) regexpPattern: {
                        const pattern = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(pattern);
                        const tri = try self.evalRegexp(current, pattern);
                        break :regexpPattern if (tri) |matched| (if (item.op == .regexp) matched else !matched) else false;
                    } else if (item.op == .match or item.op == .notMatch) matchPattern: {
                        const pattern = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(pattern);
                        const tri = try self.evalMatch(current, pattern);
                        break :matchPattern if (tri) |matched| (if (item.op == .match) matched else !matched) else false;
                    } else collatedCompare: {
                        // The clause COLLATE wins; otherwise an operand
                        // wrapper left by the parser selects the collation
                        // (e.g. `x = 'A' COLLATE NOCASE`), else binary.
                        const collation = item.collate orelse collateOfExpr(item.value) orelse if (item.leftExpr) |left| collateOfExpr(left) else null;
                        const rhs = try self.evalContext(tbl, row, item.value, parameters, outer);
                        defer if (evalOwnsResult(item.value)) self.freeConcatText(rhs);
                        break :collatedCompare compareCollated(current, item.op, rhs, collation);
                    };
                    if (item.negated) {
                        if (base) break :blk false;
                        // Bare `NOT <expr>` stays three-valued: a NULL input
                        // is NULL (dropped), never negated to true. The other
                        // null-safe ops already produced a proper boolean.
                        if (item.op == .isTrue) break :blk current != .null;
                        const nullSafe = item.op == .isNull or item.op == .isNotNull or item.op == .isValue or item.op == .isNotValue or item.op == .isDistinct or item.op == .isNotDistinct;
                        if (!nullSafe) {
                            if (current == .null) break :blk false;
                            const v = try self.evalContext(tbl, row, item.value, parameters, outer);
                            defer if (evalOwnsResult(item.value)) self.freeConcatText(v);
                            if (v == .null) break :blk false;
                            if (item.value2) |second| {
                                const w = try self.evalContext(tbl, row, second, parameters, outer);
                                defer if (evalOwnsResult(second)) self.freeConcatText(w);
                                if (w == .null) break :blk false;
                            }
                        }
                        break :blk true;
                    }
                    break :blk base;
                };
                if (!started) {
                    group = itemResult;
                    started = true;
                } else if (item.joinOr) {
                    total = total or group;
                    group = itemResult;
                } else {
                    group = group and itemResult;
                }
            }
            return total or group;
        }
        return true;
    }

    fn likeMatch(text: []const u8, patternText: []const u8) bool {
        return patternLib.like(text, patternText);
    }

    fn likeMatchEscape(text: []const u8, patternText: []const u8, escape: ?u8) bool {
        return patternLib.likeWithEscape(text, patternText, escape);
    }

    fn rowsEqual(left: []const Value, right: []const Value) bool {
        return compareBridge.rowsEqual(left, right);
    }

    fn regexpMatches(text: []const u8, pattern: []const u8) bool {
        return patternLib.regexp(text, pattern);
    }

    fn matchContains(haystack: []const u8, needle: []const u8) bool {
        return patternLib.match(haystack, needle);
    }

    fn eval(self: *Connection, tbl: *const Table, row: []const Value, expr: ast.Expr, parameters: []const Value) !Value {
        return self.evalContext(tbl, row, expr, parameters, null);
    }

    /// Integer-preserving numeric view; canonical implementation in
    /// `sql/coerce.zig` (`toNumeric`, shared integer-preserving scan).
    const Numeric = coerce.Numeric;

    fn numericValue(value: Value) ?Numeric {
        return switch (coerce.toNumeric(value)) {
            .none => null,
            .int => |n| .{ .int = n },
            .real => |r| .{ .real = r },
        };
    }

    fn intValue(value: Value) ?i64 {
        return switch (coerce.toNumeric(value)) {
            .none => null,
            .int => |n| n,
            .real => |r| if (!std.math.isFinite(r)) (if (r > 0) std.math.maxInt(i64) else std.math.minInt(i64)) else @as(i64, @intFromFloat(r)),
        };
    }

    fn isTruthy(value: Value) bool {
        return functions.scalar.isTruthyValue(value);
    }

    fn realText(self: *Connection, number: f64) ![]u8 {
        return try coerce.formatReal(self.allocator, number);
    }

    fn stringifyValue(self: *Connection, value: Value) !Value {
        return switch (value) {
            .null => .null,
            .integer => |n| .{ .text = try std.fmt.allocPrint(self.allocator, "{d}", .{n}) },
            .real => |n| .{ .text = try self.realText(n) },
            .text => |bytes| .{ .text = try self.allocator.dupe(u8, bytes) },
            .blob => |bytes| .{ .blob = try self.allocator.dupe(u8, bytes) },
        };
    }

    fn evalBinary(self: *Connection, tbl: ?*const Table, row: []const Value, binary: anytype, parameters: []const Value, outer: ?*const OuterRow) anyerror!Value {
        const left = try self.evalContext(tbl, row, binary.left.*, parameters, outer);
        const right = try self.evalContext(tbl, row, binary.right.*, parameters, outer);
        defer if (evalOwnsResult(binary.left.*)) self.freeConcatText(left);
        defer if (evalOwnsResult(binary.right.*)) self.freeConcatText(right);
        if (binary.op == .logicalAnd or binary.op == .logicalOr) {
            // SQLite three-valued logic: a decisive non-NULL side wins,
            // otherwise NULL propagates. (Matches sql/expr.zig eval.)
            const lNull = left == .null;
            const rNull = right == .null;
            const l = !lNull and isTruthy(left);
            const r = !rNull and isTruthy(right);
            if (binary.op == .logicalAnd) {
                if (!lNull and !l) return .{ .integer = 0 };
                if (!rNull and !r) return .{ .integer = 0 };
                if (lNull or rNull) return .null;
                return .{ .integer = 1 };
            } else {
                if (l) return .{ .integer = 1 };
                if (r) return .{ .integer = 1 };
                if (lNull or rNull) return .null;
                return .{ .integer = 0 };
            }
        }
        if (binary.op == .concat) {
            if (left == .null or right == .null) return .null;
            const leftText = try self.stringifyValue(left);
            errdefer self.freeConcatText(leftText);
            const rightText = try self.stringifyValue(right);
            errdefer self.freeConcatText(rightText);
            if (leftText == .blob or rightText == .blob) {
                const leftBytes = if (leftText == .blob) leftText.blob else leftText.text;
                const rightBytes = if (rightText == .blob) rightText.blob else rightText.text;
                var output = try self.allocator.alloc(u8, leftBytes.len + rightBytes.len);
                errdefer self.allocator.free(output);
                @memcpy(output[0..leftBytes.len], leftBytes);
                @memcpy(output[leftBytes.len..], rightBytes);
                self.freeConcatText(leftText);
                self.freeConcatText(rightText);
                return .{ .blob = output };
            }
            const leftBytes = switch (leftText) {
                .text => |bytes| bytes,
                .blob => |bytes| bytes,
                else => return .null,
            };
            const rightBytes = switch (rightText) {
                .text => |bytes| bytes,
                .blob => |bytes| bytes,
                else => return .null,
            };
            const output = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ leftBytes, rightBytes });
            errdefer self.allocator.free(output);
            self.freeConcatText(leftText);
            self.freeConcatText(rightText);
            return if (leftText == .blob or rightText == .blob) .{ .blob = output } else .{ .text = output };
        }
        if (binary.op == .jsonArrow or binary.op == .jsonArrowText) {
            return try functions.json.evalJsonArrowOperator(self.allocator, left, right, binary.op == .jsonArrowText);
        }
        if (binary.op == .isTrue or binary.op == .isNotTrue or binary.op == .isFalse or binary.op == .isNotFalse) {
            const truthy = functions.scalar.isTruthyValue(left);
            const falsy = left != .null and !truthy;
            const res = switch (binary.op) {
                .isTrue => truthy,
                .isNotTrue => !truthy,
                .isFalse => falsy,
                .isNotFalse => !falsy,
                else => unreachable,
            };
            return .{ .integer = if (res) 1 else 0 };
        }
        if (binary.op == .isOp or binary.op == .isNotOp) {
            const collation = if (binary.left.* == .collate) binary.left.*.collate.name else if (binary.right.* == .collate) binary.right.*.collate.name else null;
            const eq = nullSafeEqual(left, right, collation);
            return .{ .integer = if ((binary.op == .isOp) == eq) 1 else 0 };
        }
        if (left == .null or right == .null) return .null;
        if (binary.op == .equal or binary.op == .notEqual or binary.op == .less or binary.op == .lessEqual or binary.op == .greater or binary.op == .greaterEqual) {
            const op: ast.CompareOp = switch (binary.op) {
                .equal => .equal,
                .notEqual => .notEqual,
                .less => .less,
                .lessEqual => .lessEqual,
                .greater => .greater,
                .greaterEqual => .greaterEqual,
                else => return error.InvalidSql,
            };
            // An explicit COLLATE on either operand selects the comparison
            // collation; without one the binary default applies.
            const collation = if (binary.left.* == .collate) binary.left.*.collate.name else if (binary.right.* == .collate) binary.right.*.collate.name else null;
            return .{ .integer = if (compareCollated(left, op, right, collation)) 1 else 0 };
        }
        const leftNum = numericValue(left).?;
        const rightNum = numericValue(right).?;
        if (binary.op == .bitAnd or binary.op == .bitOr) {
            const a = intValue(left).?;
            const b = intValue(right).?;
            return .{ .integer = if (binary.op == .bitAnd) a & b else a | b };
        }
        if (binary.op == .shiftLeft or binary.op == .shiftRight) {
            const amount = intValue(right).?;
            const value = intValue(left).?;
            return .{ .integer = if (binary.op == .shiftLeft) coerce.shiftLeft(value, amount) else coerce.shiftRight(value, amount) };
        }
        if (leftNum == .int and rightNum == .int) {
            const a = leftNum.int;
            const b = rightNum.int;
            switch (binary.op) {
                .add => {
                    const sum = @addWithOverflow(a, b);
                    if (sum[1] == 0) return .{ .integer = sum[0] };
                    return .{ .real = @as(f64, @floatFromInt(a)) + @as(f64, @floatFromInt(b)) };
                },
                .subtract => {
                    const diff = @subWithOverflow(a, b);
                    if (diff[1] == 0) return .{ .integer = diff[0] };
                    return .{ .real = @as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b)) };
                },
                .multiply => {
                    const prod = @mulWithOverflow(a, b);
                    if (prod[1] == 0) return .{ .integer = prod[0] };
                    return .{ .real = @as(f64, @floatFromInt(a)) * @as(f64, @floatFromInt(b)) };
                },
                .divide => {
                    if (b == 0) return .null;
                    if (b == -1 and a == std.math.minInt(i64)) return .{ .real = 9223372036854775808.0 };
                    return .{ .integer = @divTrunc(a, b) };
                },
                .modulo => {
                    if (b == 0) return .null;
                    const divisor = if (b == -1) @as(i64, 1) else b;
                    return .{ .integer = @rem(a, divisor) };
                },
                else => return error.InvalidSql,
            }
        }
        const a: f64 = switch (leftNum) {
            .int => |n| @as(f64, @floatFromInt(n)),
            .real => |r| r,
            .none => unreachable,
        };
        const b: f64 = switch (rightNum) {
            .int => |n| @as(f64, @floatFromInt(n)),
            .real => |r| r,
            .none => unreachable,
        };
        switch (binary.op) {
            .add => return .{ .real = a + b },
            .subtract => return .{ .real = a - b },
            .multiply => return .{ .real = a * b },
            .divide => {
                if (b == 0) return .null;
                const quotient = a / b;
                if (std.math.isNan(quotient)) return .null;
                return .{ .real = quotient };
            },
            .modulo => {
                const divisor = intValue(right).?;
                if (divisor == 0) return .null;
                const safe = if (divisor == -1) @as(i64, 1) else divisor;
                const dividend = intValue(left).?;
                return .{ .real = @as(f64, @floatFromInt(@rem(dividend, safe))) };
            },
            else => return error.InvalidSql,
        }
    }

    fn likeOperand(self: *Connection, value: Value) !Value {
        if (value == .null) return .null;
        if (value == .text) return .{ .text = try self.allocator.dupe(u8, value.text) };
        if (value == .blob) return .{ .text = try self.allocator.dupe(u8, value.blob) };
        return self.stringifyValue(value);
    }

    fn evalPattern(self: *Connection, current: Value, pattern: Value, escape: ?Value, glob: bool) !?bool {
        // Overlong LIKE/GLOB patterns fail fast. Check the borrowed payload
        // first so a
        // hostile pattern fails before any duplication work.
        const rawPatternLen: ?usize = switch (pattern) {
            .text => |bytes| bytes.len,
            .blob => |bytes| bytes.len,
            else => null,
        };
        if (rawPatternLen) |n| if (n > limits.max_like_pattern_length) return error.SqlTooBig;
        const currentText = try self.likeOperand(current);
        errdefer self.freeConcatText(currentText);
        const patternText = try self.likeOperand(pattern);
        errdefer self.freeConcatText(patternText);
        var escapeChar: ?u8 = null;
        if (escape) |escapeValue| {
            if (escapeValue != .text or escapeValue.text.len != 1) {
                return error.InvalidSql;
            }
            escapeChar = escapeValue.text[0];
        }
        if (currentText == .null or patternText == .null) {
            self.freeConcatText(currentText);
            self.freeConcatText(patternText);
            return null;
        }
        const matched = if (glob)
            globMatch(currentText.text, patternText.text)
        else if (self.caseSensitiveLike)
            patternLib.likeCaseSensitiveWithEscape(currentText.text, patternText.text, escapeChar)
        else
            likeMatchEscape(currentText.text, patternText.text, escapeChar);
        self.freeConcatText(currentText);
        self.freeConcatText(patternText);
        return matched;
    }

    fn evalRegexp(self: *Connection, current: Value, pattern: Value) !?bool {
        const currentText = try self.likeOperand(current);
        errdefer self.freeConcatText(currentText);
        const patternText = try self.likeOperand(pattern);
        errdefer self.freeConcatText(patternText);
        if (currentText == .null or patternText == .null) {
            self.freeConcatText(currentText);
            self.freeConcatText(patternText);
            return null;
        }
        const matched = regexpMatches(currentText.text, patternText.text);
        self.freeConcatText(currentText);
        self.freeConcatText(patternText);
        return matched;
    }

    fn evalMatch(self: *Connection, current: Value, pattern: Value) !?bool {
        const currentText = try self.likeOperand(current);
        errdefer self.freeConcatText(currentText);
        const patternText = try self.likeOperand(pattern);
        errdefer self.freeConcatText(patternText);
        if (currentText == .null or patternText == .null) {
            self.freeConcatText(currentText);
            self.freeConcatText(patternText);
            return null;
        }
        const matched = matchContains(currentText.text, patternText.text);
        self.freeConcatText(currentText);
        self.freeConcatText(patternText);
        return matched;
    }

    fn freeConcatText(self: *Connection, value: Value) void {
        switch (value) {
            .text => |bytes| self.allocator.free(bytes),
            .blob => |bytes| self.allocator.free(bytes),
            else => {},
        }
    }

    fn valueBorrowsFrom(value: Value, pools: []const []const Value) bool {
        const bytes = switch (value) {
            .text => |b| b,
            .blob => |b| b,
            else => return false,
        };
        for (pools) |pool| for (pool) |item| {
            const owned = switch (item) {
                .text => |b| b,
                .blob => |b| b,
                else => continue,
            };
            if (owned.ptr == bytes.ptr and owned.len == bytes.len) return true;
        };
        return false;
    }

    /// True when a FILTER temp aliases live storage (row, parameters, or any
    /// outer frame); such temps must not be freed. Function results may pass
    /// a borrowed column through (e.g. `coalesce`), so the shape rule alone
    /// (`binary`/`unary`/`function` own) is not sufficient.
    fn filterTempBorrowsLiveStorage(value: Value, row: []const Value, parameters: []const Value, outer: ?*const OuterRow) bool {
        if (valueBorrowsFrom(value, &.{ row, parameters })) return true;
        var curr = outer;
        while (curr) |ctx| {
            if (valueBorrowsFrom(value, &.{ctx.values})) return true;
            curr = ctx.prev;
        }
        return false;
    }

    /// True when the row passes an aggregate FILTER clause (or there is no
    /// clause). Evaluates with `evalContext` and frees owned temps that
    /// cannot alias live storage.
    fn filterKeepsRow(self: *Connection, tbl: ?*const Table, row: []const Value, filter: ?*const ast.Expr, parameters: []const Value, outer: ?*const OuterRow) !bool {
        const filterExpr = filter orelse return true;
        const got = try self.evalContext(tbl, row, filterExpr.*, parameters, outer);
        const owned = filterExpr.* == .binary or filterExpr.* == .unary or filterExpr.* == .function;
        defer if (owned and !filterTempBorrowsLiveStorage(got, row, parameters, outer)) self.freeConcatText(got);
        return functions.scalar.isTruthyValue(got);
    }

    /// Join-path FILTER check over one `JoinRow` pair (same evaluator the
    /// aggregate argument uses: `evalJoinRowExpr`).
    fn filterKeepsJoinRow(self: *Connection, pair: JoinRow, filter: ?*const ast.Expr, parameters: []const Value) !bool {
        const outer: ?*const OuterRow = if (pair.frames.len == 0) null else &pair.frames[0];
        return self.filterKeepsRow(null, &.{}, filter, parameters, outer);
    }

    fn evalContext(self: *Connection, tbl: ?*const Table, row: []const Value, expr: ast.Expr, parameters: []const Value, outer: ?*const OuterRow) anyerror!Value {
        return switch (expr) {
            .literal => |value| value,
            .parameter => |index| if (index == 0) error.InvalidParameter else if (index > parameters.len) .null else parameters[index - 1],
            .identifier => |rawName| {
                const name = self.stripSchemaQualifier(rawName);
                if (tbl) |concrete| {
                    if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
                        const prefix = name[0..dot];
                        const colName = name[dot + 1 ..];
                        if (std.ascii.eqlIgnoreCase(prefix, concrete.name)) {
                            return row[try columnIndex(concrete, colName)];
                        }
                        var currOuter = outer;
                        while (currOuter) |ctx| {
                            if (std.ascii.eqlIgnoreCase(prefix, ctx.table.name) or (ctx.alias != null and std.ascii.eqlIgnoreCase(prefix, ctx.alias.?))) {
                                return ctx.values[try columnIndex(ctx.table, colName)];
                            }
                            currOuter = ctx.prev;
                        }
                        return error.UnknownColumn;
                    }
                    if (columnIndex(concrete, name)) |idx| {
                        return row[idx];
                    } else |_| {}
                }
                var currOuter = outer;
                while (currOuter) |ctx| {
                    if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
                        const prefix = name[0..dot];
                        const colName = name[dot + 1 ..];
                        if (std.ascii.eqlIgnoreCase(prefix, ctx.table.name) or (ctx.alias != null and std.ascii.eqlIgnoreCase(prefix, ctx.alias.?))) {
                            return ctx.values[try columnIndex(ctx.table, colName)];
                        }
                    } else {
                        if (columnIndex(ctx.table, name)) |idx| {
                            return ctx.values[idx];
                        } else |_| {}
                    }
                    currOuter = ctx.prev;
                }
                return error.UnknownColumn;
            },
            .wildcard => error.InvalidSql,
            .binary => |binary| try self.evalBinary(tbl, row, binary, parameters, outer),
            .collate => |node| try self.evalContext(tbl, row, node.expr.*, parameters, outer),
            .patternMatch => |match| blk: {
                const value = try self.evalContext(tbl, row, match.value.*, parameters, outer);
                const pattern = try self.evalContext(tbl, row, match.pattern.*, parameters, outer);
                if (match.isRegexp) {
                    if (try self.evalRegexp(value, pattern)) |matched| {
                        break :blk .{ .integer = if (matched == !match.negated) 1 else 0 };
                    }
                    break :blk .null;
                }
                if (match.isMatch) {
                    if (try self.evalMatch(value, pattern)) |matched| {
                        break :blk .{ .integer = if (matched == !match.negated) 1 else 0 };
                    }
                    break :blk .null;
                }
                var escapeValue: ?Value = null;
                if (match.escape) |escape| escapeValue = try self.evalContext(tbl, row, escape.*, parameters, outer);
                if (try self.evalPattern(value, pattern, escapeValue, match.glob)) |matched| {
                    break :blk .{ .integer = if (matched == !match.negated) 1 else 0 };
                }
                break :blk .null;
            },
            .unary => |unary| blk: {
                if (unary.op == .logicalNot) {
                    const operand = try self.evalContext(tbl, row, unary.expr.*, parameters, outer);
                    if (operand == .null) break :blk .null;
                    break :blk .{ .integer = if (isTruthy(operand)) 0 else 1 };
                }
                const operand = try self.evalContext(tbl, row, unary.expr.*, parameters, outer);
                if (operand == .null) break :blk .null;
                break :blk switch (unary.op) {
                    .negate => blkNeg: {
                        const numeric = numericValue(operand).?;
                        switch (numeric) {
                            .int => |n| {
                                if (n == std.math.minInt(i64)) break :blkNeg Value{ .real = 9223372036854775808.0 };
                                break :blkNeg Value{ .integer = -n };
                            },
                            .real => |r| break :blkNeg Value{ .real = -r },
                            .none => unreachable,
                        }
                    },
                    .positive => blkPos: {
                        const numeric = numericValue(operand).?;
                        break :blkPos switch (numeric) {
                            .int => |n| Value{ .integer = n },
                            .real => |r| Value{ .real = r },
                            .none => unreachable,
                        };
                    },
                    .bitNot => .{ .integer = ~intValue(operand).? },
                    .logicalNot => .{ .integer = if (isTruthy(operand)) 0 else 1 },
                };
            },
            .caseExpr => |caseBlock| blk: {
                if (caseBlock.base) |base| {
                    const baseValue = try self.evalContext(tbl, row, base.*, parameters, outer);
                    const baseOwned = base.* == .binary or base.* == .unary or base.* == .function;
                    for (caseBlock.whens) |when| {
                        const candidate = try self.evalContext(tbl, row, when.condition, parameters, outer);
                        const candOwned = when.condition == .binary or when.condition == .unary or when.condition == .function;
                        if (compare(baseValue, .equal, candidate)) {
                            if (candOwned) self.freeConcatText(candidate);
                            if (baseOwned) self.freeConcatText(baseValue);
                            break :blk try self.evalContext(tbl, row, when.result, parameters, outer);
                        }
                        if (candOwned) self.freeConcatText(candidate);
                    }
                    if (baseOwned) self.freeConcatText(baseValue);
                } else {
                    for (caseBlock.whens) |when| {
                        const candidate = try self.evalContext(tbl, row, when.condition, parameters, outer);
                        const candOwned = when.condition == .binary or when.condition == .unary or when.condition == .function;
                        const taken = isTruthy(candidate);
                        if (candOwned) self.freeConcatText(candidate);
                        if (taken) break :blk try self.evalContext(tbl, row, when.result, parameters, outer);
                    }
                }
                if (caseBlock.otherwise) |otherwise| break :blk try self.evalContext(tbl, row, otherwise.*, parameters, outer);
                break :blk .null;
            },
            .function => |call| blk: {
                if (call.argument.* == .wildcard and call.argument2 == null and call.argument3 == null and call.extraArgs.len == 0) {
                    if (std.ascii.eqlIgnoreCase(call.name, "last_insert_rowid")) break :blk .{ .integer = self.lastRowid };
                    if (std.ascii.eqlIgnoreCase(call.name, "changes")) break :blk .{ .integer = self.lastChanges };
                    if (std.ascii.eqlIgnoreCase(call.name, "total_changes")) break :blk .{ .integer = self.totalChanges };
                }
                if (call.distinct) return error.Unsupported;
                var argList = std.ArrayList(Value).empty;
                var ownedList = std.ArrayList(bool).empty;
                defer {
                    for (argList.items, 0..) |v, idx| {
                        if (ownedList.items[idx]) self.freeConcatText(v);
                    }
                    argList.deinit(self.allocator);
                    ownedList.deinit(self.allocator);
                }
                if (call.argument.* != .wildcard) {
                    const v1 = try self.evalContext(tbl, row, call.argument.*, parameters, outer);
                    try argList.append(self.allocator, v1);
                    try ownedList.append(self.allocator, call.argument.* == .function or call.argument.* == .binary);
                }
                if (call.argument2) |a2| {
                    if (a2.* == .identifier and std.ascii.eqlIgnoreCase(call.name, "cast")) {
                        try argList.append(self.allocator, .{ .text = a2.identifier });
                        try ownedList.append(self.allocator, false);
                    } else {
                        const v2 = try self.evalContext(tbl, row, a2.*, parameters, outer);
                        try argList.append(self.allocator, v2);
                        try ownedList.append(self.allocator, a2.* == .function or a2.* == .binary);
                    }
                }
                if (call.argument3) |a3| {
                    const v3 = try self.evalContext(tbl, row, a3.*, parameters, outer);
                    try argList.append(self.allocator, v3);
                    try ownedList.append(self.allocator, a3.* == .function or a3.* == .binary);
                }
                for (call.extraArgs) |ea| {
                    const vea = try self.evalContext(tbl, row, ea, parameters, outer);
                    try argList.append(self.allocator, vea);
                    try ownedList.append(self.allocator, ea == .function or ea == .binary);
                }
                // The `like` function form follows `case_sensitive_like`
                // like the operator does; every other scalar routes through
                // the shared dispatcher (which stays case-insensitive).
                if (self.caseSensitiveLike and std.ascii.eqlIgnoreCase(call.name, "like")) {
                    if (argList.items.len != 2 and argList.items.len != 3) return error.InvalidArgumentCount;
                    break :blk try functions.scalar.evalLike(self.allocator, argList.items[0], argList.items[1], if (argList.items.len == 3) argList.items[2] else null, true);
                }
                break :blk functions.evalScalar(self.allocator, call.name, argList.items) catch return error.Unsupported;
            },
            .scalarSubquery => |sql| blk: {
                const currentOuter: OuterRow = if (tbl != null and row.len > 0) .{ .table = tbl.?, .alias = if (outer) |o| (if (o.table == tbl.?) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl.?) outer.?.prev else outer } else if (outer) |o| o.* else .{ .table = undefined, .values = &.{} };
                const effectiveOuter: ?*const OuterRow = if (tbl != null and row.len > 0) &currentOuter else outer;
                var sub = try self.executeWithOuter(sql, parameters, effectiveOuter);
                defer sub.deinit();
                if (sub.rows.len == 0 or sub.columns.len == 0) break :blk .null;
                break :blk try self.copyValue(sub.rows[0][0]);
            },
            .existsSubquery => |sql| blk: {
                const currentOuter: OuterRow = if (tbl != null and row.len > 0) .{ .table = tbl.?, .alias = if (outer) |o| (if (o.table == tbl.?) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl.?) outer.?.prev else outer } else if (outer) |o| o.* else .{ .table = undefined, .values = &.{} };
                const effectiveOuter: ?*const OuterRow = if (tbl != null and row.len > 0) &currentOuter else outer;
                var sub = try self.executeWithOuter(sql, parameters, effectiveOuter);
                defer sub.deinit();
                break :blk .{ .integer = if (sub.rows.len > 0) 1 else 0 };
            },
            .inSubquery => |inSub| blk: {
                const target = try self.evalContext(tbl, row, inSub.expr.*, parameters, outer);
                defer if (evalOwnsResult(inSub.expr.*)) self.freeConcatText(target);
                if (target == .null) break :blk .null;
                const currentOuter: OuterRow = if (tbl != null and row.len > 0) .{ .table = tbl.?, .alias = if (outer) |o| (if (o.table == tbl.?) o.alias else null) else null, .values = row, .prev = if (outer != null and outer.?.table == tbl.?) outer.?.prev else outer } else if (outer) |o| o.* else .{ .table = undefined, .values = &.{} };
                const effectiveOuter: ?*const OuterRow = if (tbl != null and row.len > 0) &currentOuter else outer;
                var sub = try self.executeWithOuter(inSub.subquery, parameters, effectiveOuter);
                defer sub.deinit();
                var found = false;
                var sawNull = false;
                for (sub.rows) |r| {
                    if (r.len == 0) continue;
                    if (r[0] == .null) {
                        sawNull = true;
                        continue;
                    }
                    if (compare(target, .equal, r[0])) {
                        found = true;
                        break;
                    }
                }
                // No match but a NULL was seen: the answer is unknown, not false.
                if (!found and sawNull) break :blk .null;
                const result = if (inSub.negated) !found else found;
                break :blk .{ .integer = if (result) 1 else 0 };
            },
            .inList => |inL| blk: {
                const target = try self.evalContext(tbl, row, inL.expr.*, parameters, outer);
                defer if (evalOwnsResult(inL.expr.*)) self.freeConcatText(target);
                if (target == .null) break :blk .null;
                // LHS collation wins, then the candidate's own wrapper,
                // else binary (the reference `sqlite3BinaryCompareCollSeq`
                // rule).
                const targetCollation = collateOfExpr(inL.expr.*);
                var found = false;
                var sawNull = false;
                for (inL.list) |candidate| {
                    const candidateVal = try self.evalContext(tbl, row, candidate, parameters, outer);
                    defer if (evalOwnsResult(candidate)) self.freeConcatText(candidateVal);
                    if (candidateVal == .null) {
                        sawNull = true;
                        continue;
                    }
                    const candCollation = targetCollation orelse collateOfExpr(candidate);
                    if (compareCollated(target, .equal, candidateVal, candCollation)) {
                        found = true;
                        break;
                    }
                }
                if (!found and sawNull) break :blk .null;
                const result = if (inL.negated) !found else found;
                break :blk .{ .integer = if (result) 1 else 0 };
            },
            .window => error.Unsupported,
        };
    }

    fn globMatch(text: []const u8, pattern: []const u8) bool {
        return patternLib.glob(text, pattern);
    }

    fn materialize(self: *Connection, tbl: *const Table, row: []const Value, expr: ast.Expr, parameters: []const Value) !Value {
        return self.materializeContext(tbl, row, expr, parameters, null);
    }

    fn materializeContext(self: *Connection, tbl: *const Table, row: []const Value, expr: ast.Expr, parameters: []const Value, outer: ?*const OuterRow) !Value {
        const raw = try self.evalContext(tbl, row, expr, parameters, outer);
        return switch (expr) {
            .binary, .unary, .function => raw,
            else => try self.copyValue(raw),
        };
    }

    fn initializeInsertRow(self: *Connection, tbl: *const Table, row: []Value, defaultOwned: []bool) !void {
        @memset(row, .null);
        @memset(defaultOwned, false);
        errdefer self.freeDefaultTemps(row, defaultOwned);
        for (tbl.columns, 0..) |column, index| {
            if (column.defaultValue) |default| row[index] = default;
            if (column.defaultExpr) |de| {
                row[index] = try self.evalContext(tbl, row, de, &.{}, null);
                defaultOwned[index] = evalOwnsResult(de);
            }
        }
    }

    fn freeDefaultTemps(self: *Connection, row: []Value, defaultOwned: []bool) void {
        for (defaultOwned, 0..) |*owned, index| {
            if (!owned.*) continue;
            self.freeConcatText(row[index]);
            owned.* = false;
        }
    }

    fn assignInsertValue(self: *Connection, row: []Value, defaultOwned: []bool, index: usize, value: Value) void {
        if (defaultOwned[index]) {
            self.freeConcatText(row[index]);
            defaultOwned[index] = false;
        }
        row[index] = value;
    }

    fn validateReturningExpr(tbl: *const Table, expr: ast.Expr) !void {
        switch (expr) {
            .wildcard, .literal, .parameter, .scalarSubquery, .existsSubquery => {},
            .identifier => |name| {
                const colName = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
                _ = try columnIndex(tbl, colName);
            },
            .function => |call| {
                try validateReturningExpr(tbl, call.argument.*);
                if (call.argument2) |arg| try validateReturningExpr(tbl, arg.*);
                if (call.argument3) |arg| try validateReturningExpr(tbl, arg.*);
                for (call.extraArgs) |arg| try validateReturningExpr(tbl, arg);
            },
            .binary => |binary| {
                try validateReturningExpr(tbl, binary.left.*);
                try validateReturningExpr(tbl, binary.right.*);
            },
            .unary => |unary| try validateReturningExpr(tbl, unary.expr.*),
            .caseExpr => |caseBlock| {
                if (caseBlock.base) |base| try validateReturningExpr(tbl, base.*);
                for (caseBlock.whens) |when| {
                    try validateReturningExpr(tbl, when.condition);
                    try validateReturningExpr(tbl, when.result);
                }
                if (caseBlock.otherwise) |otherwise| try validateReturningExpr(tbl, otherwise.*);
            },
            .patternMatch => |match| {
                try validateReturningExpr(tbl, match.value.*);
                try validateReturningExpr(tbl, match.pattern.*);
                if (match.escape) |escape| try validateReturningExpr(tbl, escape.*);
            },
            .collate => |node| try validateReturningExpr(tbl, node.expr.*),
            .inList => |inL| {
                try validateReturningExpr(tbl, inL.expr.*);
                for (inL.list) |item| try validateReturningExpr(tbl, item);
            },
            .inSubquery => |inSub| try validateReturningExpr(tbl, inSub.expr.*),
            .window => |w| {
                if (w.argument) |arg| try validateReturningExpr(tbl, arg.*);
                if (w.argument2) |arg| try validateReturningExpr(tbl, arg.*);
                for (w.extraArgs) |arg| try validateReturningExpr(tbl, arg);
                for (w.partitionBy) |arg| try validateReturningExpr(tbl, arg);
                for (w.orderBy) |item| try validateReturningExpr(tbl, item.expr);
            },
        }
    }

    fn validateReturningColumns(tbl: *const Table, returning: []const ast.Projection) !void {
        for (returning) |projection| try validateReturningExpr(tbl, projection.expr);
    }

    fn evaluateReturning(self: *Connection, tbl: *const Table, returning: []const ast.Projection, affectedRows: []const []const Value, parameters: []const Value) !Result {
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        for (returning) |projection| {
            switch (projection.expr) {
                .wildcard => for (tbl.columns) |column| try columns.append(self.allocator, column.name),
                .identifier => try columns.append(self.allocator, projection.alias orelse projection.expr.identifier),
                .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
                else => try columns.append(self.allocator, projection.alias orelse "?column?"),
            }
        }
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        for (affectedRows) |rowValues| {
            const resultRow = try self.allocator.alloc(Value, columns.items.len);
            var outIndex: usize = 0;
            var rowOk = false;
            defer if (!rowOk) {
                for (resultRow[0..outIndex]) |item| self.freeConcatText(item);
                self.allocator.free(resultRow);
            };
            for (returning) |projection| {
                if (projection.expr == .wildcard) {
                    for (rowValues) |item| {
                        resultRow[outIndex] = try self.copyValue(item);
                        outIndex += 1;
                    }
                } else {
                    resultRow[outIndex] = try self.materialize(tbl, rowValues, projection.expr, parameters);
                    outIndex += 1;
                }
            }
            rowOk = true;
            try rows.append(self.allocator, resultRow);
        }
        return .{
            .allocator = self.allocator,
            .columns = try self.ownedColumns(columns.items),
            .rows = try rows.toOwnedSlice(self.allocator),
            .changes = affectedRows.len,
        };
    }

    fn noteInsertedRowid(self: *Connection, tbl: *const Table) void {
        if (Schema.rowidAliasColumn(tbl)) |alias| {
            if (tbl.rows.items.len == 0) return;
            switch (tbl.rows.items[tbl.rows.items.len - 1].values[alias]) {
                .integer => |id| self.lastRowid = id,
                else => {},
            }
        }
    }

    fn insertInto(self: *Connection, value: anytype, parameters: []const Value) anyerror!Result {
        if (self.cteActive(value.table)) return error.InvalidSql;
        const resolved = self.resolveTableName(value.table) orelse {
            const resolvedView = self.resolveViewName(value.table) orelse return error.UnknownTable;
            return self.insertIntoView(self.storeFor(resolvedView.ref), resolvedView.ref, resolvedView.view, value, parameters);
        };
        const store = self.storeFor(resolved.ref);
        const tbl = resolved.table;
        try validateReturningColumns(tbl, value.returning);
        // Explicit ON CONFLICT targets must resolve to a real unique
        // constraint (partial indexes need a matching WHERE); anything
        // else fails before any row is written, like the reference.
        try conflicts.checkConflictTarget(store, tbl, value);
        var nonGenCount: usize = 0;
        for (tbl.columns) |c| if (c.generatedExpr == null) {
            nonGenCount += 1;
        };
        if (value.columns.len > 0) {
            for (value.columns) |name| {
                const idx = try columnIndex(tbl, name);
                if (tbl.columns[idx].generatedExpr != null) return error.ConstraintViolation;
            }
        }
        var affectedRows = std.ArrayList([]const Value).empty;
        defer affectedRows.deinit(self.allocator);
        if (value.selectSql) |selectSql| {
            var source = try self.execute(selectSql, parameters);
            defer source.deinit();
            var changes: usize = 0;
            for (source.rows) |sourceRow| {
                const row = try self.allocator.alloc(Value, tbl.columns.len);
                defer self.allocator.free(row);
                const defaultOwned = try self.allocator.alloc(bool, tbl.columns.len);
                defer self.allocator.free(defaultOwned);
                try self.initializeInsertRow(tbl, row, defaultOwned);
                defer self.freeDefaultTemps(row, defaultOwned);
                if (value.columns.len == 0) {
                    if (sourceRow.len != nonGenCount) return error.ColumnCountMismatch;
                    var nonGenIdx: usize = 0;
                    for (tbl.columns, 0..) |column, index| {
                        if (column.generatedExpr == null) {
                            self.assignInsertValue(row, defaultOwned, index, sourceRow[nonGenIdx]);
                            nonGenIdx += 1;
                        }
                    }
                } else {
                    if (value.columns.len != sourceRow.len) return error.ColumnCountMismatch;
                    for (value.columns, sourceRow) |name, item| self.assignInsertValue(row, defaultOwned, try columnIndex(tbl, name), item);
                }
                try self.fireTriggers(store, tbl, .before, .insert, row, null, &.{});
                store.appendRow(tbl, row) catch |err| {
                    if (err == error.ConstraintViolation) {
                        const eff = effectiveConflict(value.conflict, store.lastConstraintConflict);
                        switch (eff) {
                            .ignore => {
                                if (value.conflictTargetColumns.len > 0 or value.conflictTargetWhere != null) {
                                    if (value.conflict == .ignore) {
                                        if (try self.conflictRowTarget(store, tbl, row, value.conflictTargetColumns, value.conflictTargetWhere, parameters) != null) {
                                            continue;
                                        } else {
                                            return err;
                                        }
                                    }
                                }
                                continue;
                            },
                            .replace => {
                                if (try self.replaceConflict(store, tbl, row)) {
                                    try store.appendRow(tbl, row);
                                    self.noteInsertedRowid(tbl);
                                    try self.fireTriggers(store, tbl, .after, .insert, row, null, &.{});
                                    changes += 1;
                                    try affectedRows.append(self.allocator, tbl.rows.items[tbl.rows.items.len - 1].values);
                                    continue;
                                }
                            },
                            .update => {
                                if (value.conflict == .update) {
                                    switch (try self.applyUpsert(store, tbl, row, value.conflictTargetColumns, value.conflictTargetWhere, value.upsertColumns, value.upsertValues, value.upsertWhere, parameters)) {
                                        .updated => |upIdx| {
                                            changes += 1;
                                            try affectedRows.append(self.allocator, tbl.rows.items[upIdx].values);
                                            continue;
                                        },
                                        .skipped => continue,
                                        .noConflict => {},
                                    }
                                }
                            },
                            .none, .abort, .fail, .rollback => {},
                        }
                    }
                    return err;
                };
                self.noteInsertedRowid(tbl);
                try self.fireTriggers(store, tbl, .after, .insert, row, null, &.{});
                changes += 1;
                try affectedRows.append(self.allocator, tbl.rows.items[tbl.rows.items.len - 1].values);
            }
            if (value.returning.len > 0) return self.evaluateReturning(tbl, value.returning, affectedRows.items, parameters);
            return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = changes };
        }
        var changes: usize = 0;
        for (value.rows) |rowExprs| {
            const row = try self.allocator.alloc(Value, tbl.columns.len);
            defer self.allocator.free(row);
            const defaultOwned = try self.allocator.alloc(bool, tbl.columns.len);
            defer self.allocator.free(defaultOwned);
            try self.initializeInsertRow(tbl, row, defaultOwned);
            defer self.freeDefaultTemps(row, defaultOwned);
            if (value.columns.len == 0) {
                if (rowExprs.len != 0 and rowExprs.len != nonGenCount) return error.ColumnCountMismatch;
                var nonGenIdx: usize = 0;
                for (tbl.columns, 0..) |column, index| {
                    if (column.generatedExpr == null) {
                        if (nonGenIdx < rowExprs.len) {
                            const resolvedExpr = try self.resolve(rowExprs[nonGenIdx], parameters);
                            self.assignInsertValue(row, defaultOwned, index, resolvedExpr);
                            nonGenIdx += 1;
                        }
                    }
                }
            } else {
                if (value.columns.len != rowExprs.len) return error.ColumnCountMismatch;
                for (value.columns, rowExprs) |name, expr| {
                    const resolvedExpr = try self.resolve(expr, parameters);
                    self.assignInsertValue(row, defaultOwned, try columnIndex(tbl, name), resolvedExpr);
                }
            }
            {
                defer self.freeResolvedTemps(tbl, row, value.columns, rowExprs);
                try self.fireTriggers(store, tbl, .before, .insert, row, null, &.{});
                store.appendRow(tbl, row) catch |err| {
                    if (err == error.ConstraintViolation) {
                        const eff = effectiveConflict(value.conflict, store.lastConstraintConflict);
                        switch (eff) {
                            .ignore => {
                                if (value.conflictTargetColumns.len > 0 or value.conflictTargetWhere != null) {
                                    if (value.conflict == .ignore) {
                                        if (try self.conflictRowTarget(store, tbl, row, value.conflictTargetColumns, value.conflictTargetWhere, parameters) != null) {
                                            continue;
                                        } else {
                                            return err;
                                        }
                                    }
                                }
                                continue;
                            },
                            .replace => {
                                if (try self.replaceConflict(store, tbl, row)) {
                                    try store.appendRow(tbl, row);
                                    self.noteInsertedRowid(tbl);
                                    try self.fireTriggers(store, tbl, .after, .insert, row, null, &.{});
                                    changes += 1;
                                    try affectedRows.append(self.allocator, tbl.rows.items[tbl.rows.items.len - 1].values);
                                    continue;
                                }
                            },
                            .update => {
                                if (value.conflict == .update) {
                                    switch (try self.applyUpsert(store, tbl, row, value.conflictTargetColumns, value.conflictTargetWhere, value.upsertColumns, value.upsertValues, value.upsertWhere, parameters)) {
                                        .updated => |upIdx| {
                                            changes += 1;
                                            try affectedRows.append(self.allocator, tbl.rows.items[upIdx].values);
                                            continue;
                                        },
                                        .skipped => continue,
                                        .noConflict => {},
                                    }
                                }
                            },
                            .none, .abort, .fail, .rollback => {},
                        }
                    }
                    return err;
                };
                self.noteInsertedRowid(tbl);
                try self.fireTriggers(store, tbl, .after, .insert, row, null, &.{});
                changes += 1;
                try affectedRows.append(self.allocator, tbl.rows.items[tbl.rows.items.len - 1].values);
            }
        }
        if (value.returning.len > 0) return self.evaluateReturning(tbl, value.returning, affectedRows.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = changes };
    }

    /// Multi-key / expression GROUP BY over a simple table scan.
    /// Keys evaluate per row; groups compare with `sameValue` per key.
    /// Projections: aggregates step over group rows; bare identifiers that
    /// match a key expression take that key's value; everything else
    /// evaluates against the group's first row.
    fn selectGroupedByExprs(self: *Connection, tbl: *const Table, value: anytype, parameters: []const Value, outer: ?*const OuterRow) !Result {
        const keyExprs = value.groupByExprs;
        if (keyExprs.len == 0) return error.InvalidSql;
        const Group = struct { keys: []Value, rows: std.ArrayList(usize) };
        var groups = std.ArrayList(Group).empty;
        defer {
            for (groups.items) |*group| {
                for (group.keys) |key| self.freeConcatText(key);
                self.allocator.free(group.keys);
                group.rows.deinit(self.allocator);
            }
            groups.deinit(self.allocator);
        }
        for (tbl.rows.items, 0..) |row, rowIndex| {
            const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = row.values, .prev = outer };
            if (!try self.matchesContext(tbl, row.values, value.condition, parameters, &rowOuter)) continue;
            const rowKeys = try self.allocator.alloc(Value, keyExprs.len);
            var keyCount: usize = 0;
            errdefer {
                for (rowKeys[0..keyCount]) |k| self.freeConcatText(k);
                self.allocator.free(rowKeys);
            }
            for (keyExprs, 0..) |keyExpr, ki| {
                rowKeys[ki] = try self.materializeContext(tbl, row.values, keyExpr, parameters, &rowOuter);
                keyCount = ki + 1;
            }
            var found: ?usize = null;
            outerGroup: for (groups.items, 0..) |group, position| {
                if (group.keys.len != rowKeys.len) continue;
                for (group.keys, rowKeys) |gk, rk| if (!sameValue(gk, rk)) continue :outerGroup;
                found = position;
                break;
            }
            if (found) |position| {
                for (rowKeys) |k| self.freeConcatText(k);
                self.allocator.free(rowKeys);
                try groups.items[position].rows.append(self.allocator, rowIndex);
            } else {
                try groups.append(self.allocator, .{ .keys = rowKeys, .rows = .empty });
                try groups.items[groups.items.len - 1].rows.append(self.allocator, rowIndex);
            }
        }
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        for (value.projections) |projection| switch (projection.expr) {
            .identifier => try columns.append(self.allocator, projection.alias orelse projection.expr.identifier),
            .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
            else => try columns.append(self.allocator, projection.alias orelse "?column?"),
        };
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        // Sort by output columns when ORDER BY is a projection key; otherwise
        // sort groups by evaluating the order expression on first rows later.
        var sortAfter = false;
        if (value.orders.len != 0) {
            sortAfter = true;
            for (value.orders) |keyOrder| {
                if (resolveSortOutputIndex(columns.items, value.projections, keyOrder.column) == null) {
                    sortAfter = false;
                    break;
                }
            }
        }
        if (!sortAfter and value.orders.len != 0) {
            // Fall back: sort groups by evaluating each order expression
            // against the group's first matching row (covers group keys).
            for (value.orders) |ord| {
                var gi: usize = 0;
                while (gi < groups.items.len) : (gi += 1) {
                    var gj = gi + 1;
                    while (gj < groups.items.len) : (gj += 1) {
                        const aFirst = tbl.rows.items[groups.items[gi].rows.items[0]].values;
                        const bFirst = tbl.rows.items[groups.items[gj].rows.items[0]].values;
                        const aVal = try self.materializeContext(tbl, aFirst, .{ .identifier = ord.column }, parameters, null);
                        defer if (evalOwnsResult(.{ .identifier = ord.column })) self.freeConcatText(aVal);
                        const bVal = try self.materializeContext(tbl, bFirst, .{ .identifier = ord.column }, parameters, null);
                        defer if (evalOwnsResult(.{ .identifier = ord.column })) self.freeConcatText(bVal);
                        const placed = compareBridge.compareKey(aVal, bVal, ord.descending, ord.nullsFirst, .binary);
                        if (placed == .gt) std.mem.swap(Group, &groups.items[gi], &groups.items[gj]);
                    }
                }
            }
        }
        for (groups.items) |group| {
            const firstIdx = group.rows.items[0];
            const firstRow = tbl.rows.items[firstIdx];
            const firstOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = firstRow.values, .prev = outer };
            if (value.having) |arms| {
                var total = false;
                var groupOk = true;
                var started = false;
                for (arms) |having| {
                    const leftValue = try self.evalGroupHavingLeft(tbl, group, keyExprs, value.projections, having.left, parameters, value.tableAlias, outer);
                    defer if (leftValue == .text or leftValue == .blob) self.freeConcatText(leftValue);
                    var itemResult: bool = undefined;
                    if (having.op == .isTrue or having.op == .isNotTrue or having.op == .isFalse or having.op == .isNotFalse) {
                        itemResult = havingCompare(leftValue, having.op, .null);
                    } else {
                        const rightValue = try self.resolve(having.right, parameters);
                        const rightOwned = evalOwnsResult(having.right);
                        defer if (rightOwned) self.freeConcatText(rightValue);
                        itemResult = havingCompare(leftValue, having.op, rightValue);
                    }
                    if (!started) {
                        groupOk = itemResult;
                        started = true;
                    } else if (having.joinOr) {
                        total = total or groupOk;
                        groupOk = itemResult;
                    } else {
                        groupOk = groupOk and itemResult;
                    }
                }
                if (!(total or groupOk)) continue;
            }
            const output = try self.allocator.alloc(Value, value.projections.len);
            var outDone: usize = 0;
            errdefer {
                for (output[0..outDone]) |item| self.freeConcatText(item);
                self.allocator.free(output);
            }
            for (value.projections, 0..) |projection, oi| {
                switch (projection.expr) {
                    .identifier => {
                        var matchedKey: ?Value = null;
                        for (keyExprs, group.keys) |keyExpr, keyValue| {
                            if (keyExpr == .identifier and projection.expr == .identifier and std.ascii.eqlIgnoreCase(keyExpr.identifier, projection.expr.identifier)) {
                                matchedKey = keyValue;
                                break;
                            }
                        }
                        if (matchedKey) |k| {
                            output[oi] = try self.copyValue(k);
                        } else {
                            output[oi] = try self.materializeContext(tbl, firstRow.values, projection.expr, parameters, &firstOuter);
                        }
                    },
                    .function => |function| {
                        if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                            output[oi] = try self.evalAggregateOverGroup(tbl, function, group.rows.items, parameters, value.tableAlias, outer);
                        } else {
                            output[oi] = try self.materializeContext(tbl, firstRow.values, projection.expr, parameters, &firstOuter);
                        }
                    },
                    else => output[oi] = try self.materializeContext(tbl, firstRow.values, projection.expr, parameters, &firstOuter),
                }
                outDone = oi + 1;
            }
            try rows.append(self.allocator, output);
        }
        if (sortAfter) try self.sortJoinRows(&rows, columns.items, value.projections, value.orders);
        try self.paginateJoinRows(&rows, value.limit, value.offset);
        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
    }

    /// Aggregate separator for `group_concat`/`string_agg` only. The second
    /// argument of `json_group_object` is a per-row value expression, not a
    /// separator — resolving it without row context fails with UnknownColumn.
    fn aggSeparator(self: *Connection, kind: functions.aggregate.AggKind, function: anytype, parameters: []const Value) !?[]const u8 {
        if (kind != .groupConcat and kind != .stringAgg) return null;
        if (function.argument2) |a2| {
            const sVal = try self.resolve(a2.*, parameters);
            if (sVal == .text) return sVal.text;
        }
        return null;
    }

    /// Step one row into `agg`; `json_group_object` steps key then value.
    fn stepAggregateContext(self: *Connection, tbl: *const Table, rowValues: []const Value, function: anytype, agg: *functions.aggregate.AggState, parameters: []const Value, outer: ?*const OuterRow) !void {
        if (function.argument.* == .wildcard) {
            agg.stepWildcard();
            return;
        }
        const item = try self.evalContext(tbl, rowValues, function.argument.*, parameters, outer);
        try agg.step(item, function.distinct);
        const kind = functions.aggregate.AggKind.fromName(function.name).?;
        if (kind == .jsonGroupObject) {
            if (function.argument2) |a2| {
                const valItem = try self.evalContext(tbl, rowValues, a2.*, parameters, outer);
                try agg.step(valItem, false);
            }
        }
    }

    /// Run one aggregate call over group row indices; caller owns the result.
    fn evalAggregateOverGroup(self: *Connection, tbl: *const Table, function: anytype, rowIndices: []const usize, parameters: []const Value, tableAlias: ?[]const u8, outer: ?*const OuterRow) !Value {
        const kind = functions.aggregate.AggKind.fromName(function.name).?;
        const sep = try self.aggSeparator(kind, function, parameters);
        var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
        defer agg.deinit();
        for (rowIndices) |rowIndex| {
            const rowValues = tbl.rows.items[rowIndex].values;
            const rowOuter = OuterRow{ .table = tbl, .alias = tableAlias, .values = rowValues, .prev = outer };
            if (!try self.filterKeepsRow(tbl, rowValues, function.filter, parameters, &rowOuter)) continue;
            try self.stepAggregateContext(tbl, rowValues, function, &agg, parameters, &rowOuter);
        }
        return try agg.result();
    }

    /// HAVING left side for multi-key groups: group-key idents use the key
    /// value; SELECT-list aliases resolve to their projection expression;
    /// aggregates recompute over the group; other exprs use first row.
    fn evalGroupHavingLeft(self: *Connection, tbl: *const Table, group: anytype, keyExprs: []const ast.Expr, projections: []const ast.Projection, left: ast.Expr, parameters: []const Value, tableAlias: ?[]const u8, outer: ?*const OuterRow) !Value {
        if (left == .identifier) {
            for (keyExprs, group.keys) |keyExpr, keyValue| {
                if (keyExpr == .identifier and std.ascii.eqlIgnoreCase(keyExpr.identifier, left.identifier)) return try self.copyValue(keyValue);
            }
            // SELECT-list alias (`SUM(v) AS s` → `HAVING s >= 10`).
            for (projections) |projection| {
                if (projection.alias) |aliasName| {
                    if (std.ascii.eqlIgnoreCase(aliasName, left.identifier)) {
                        return try self.evalGroupHavingLeft(tbl, group, keyExprs, projections, projection.expr, parameters, tableAlias, outer);
                    }
                }
            }
        }
        if (left == .function) {
            const function = left.function;
            if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                return try self.evalAggregateOverGroup(tbl, function, group.rows.items, parameters, tableAlias, outer);
            }
        }
        const firstRow = tbl.rows.items[group.rows.items[0]];
        const firstOuter = OuterRow{ .table = tbl, .alias = tableAlias, .values = firstRow.values, .prev = outer };
        return try self.materializeContext(tbl, firstRow.values, left, parameters, &firstOuter);
    }

    fn selectGrouped(self: *Connection, tbl: *const Table, value: anytype, groupName: []const u8, parameters: []const Value) !Result {
        const Group = struct { key: Value, rows: std.ArrayList(usize) };
        const groupParts = splitQualifier(groupName);
        if (!groupQualifierMatches(groupParts.qualifier, tbl, value.tableAlias)) return error.UnknownColumn;
        const groupIndex = try columnIndex(tbl, groupParts.column);
        var groups = std.ArrayList(Group).empty;
        defer {
            for (groups.items) |*group| {
                if (group.key == .text) self.allocator.free(group.key.text) else if (group.key == .blob) self.allocator.free(group.key.blob);
                group.rows.deinit(self.allocator);
            }
            groups.deinit(self.allocator);
        }
        for (tbl.rows.items, 0..) |row, rowIndex| {
            if (!try self.matches(tbl, row.values, value.condition, parameters)) continue;
            var found: ?usize = null;
            for (groups.items, 0..) |group, position| if (sameValue(group.key, row.values[groupIndex])) {
                found = position;
                break;
            };
            if (found) |position| {
                try groups.items[position].rows.append(self.allocator, rowIndex);
            } else {
                try groups.append(self.allocator, .{ .key = try self.copyValue(row.values[groupIndex]), .rows = .empty });
                try groups.items[groups.items.len - 1].rows.append(self.allocator, rowIndex);
            }
        }
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        for (value.projections) |projection| switch (projection.expr) {
            .identifier => try columns.append(self.allocator, projection.alias orelse projection.expr.identifier),
            .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
            else => return error.Unsupported,
        };
        var rows = std.ArrayList([]Value).empty;
        errdefer {
            for (rows.items) |row| {
                for (row) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                self.allocator.free(row);
            }
            rows.deinit(self.allocator);
        }
        var sortAfter = false;
        if (value.orders.len != 0) {
            sortAfter = true;
            for (value.orders) |keyOrder| {
                if (resolveSortOutputIndex(columns.items, value.projections, keyOrder.column) == null) {
                    sortAfter = false;
                    break;
                }
            }
            if (!sortAfter) {
                if (value.orders.len != 1) return error.Unsupported;
                const ord = value.orders[0];
                const orderName = splitQualifier(ord.column).column;
                if (!std.ascii.eqlIgnoreCase(orderName, groupParts.column) or !groupQualifierMatches(splitQualifier(ord.column).qualifier, tbl, value.tableAlias)) return error.Unsupported;
                var gi: usize = 0;
                while (gi < groups.items.len) : (gi += 1) {
                    var gj = gi + 1;
                    while (gj < groups.items.len) : (gj += 1) {
                        const placed = compareBridge.compareKey(groups.items[gi].key, groups.items[gj].key, ord.descending, ord.nullsFirst, .binary);
                        if (placed == .gt)
                            std.mem.swap(Group, &groups.items[gi], &groups.items[gj]);
                    }
                }
            }
        }
        for (groups.items) |group| {
            if (value.having) |arms| {
                var total = false;
                var groupOk = true;
                var started = false;
                for (arms) |having| {
                    const leftValue: Value = switch (having.left) {
                        .identifier => |name| blk: {
                            const parts = splitQualifier(name);
                            if (!std.ascii.eqlIgnoreCase(parts.column, groupParts.column) or !groupQualifierMatches(parts.qualifier, tbl, value.tableAlias)) return error.Unsupported;
                            break :blk try self.copyValue(group.key);
                        },
                        .function => |function| blk: {
                            if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                                const kind = functions.aggregate.AggKind.fromName(function.name).?;
                                const sep = try self.aggSeparator(kind, function, parameters);
                                var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
                                defer agg.deinit();
                                for (group.rows.items) |rowIndex| {
                                    const rowValues = tbl.rows.items[rowIndex].values;
                                    const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = rowValues, .prev = null };
                                    if (!try self.filterKeepsRow(tbl, rowValues, function.filter, parameters, &rowOuter)) continue;
                                    try self.stepAggregateContext(tbl, rowValues, function, &agg, parameters, &rowOuter);
                                }
                                break :blk try agg.result();
                            }
                            return error.Unsupported;
                        },
                        else => return error.Unsupported,
                    };
                    defer if (leftValue == .text) self.allocator.free(leftValue.text) else if (leftValue == .blob) self.allocator.free(leftValue.blob);
                    var itemResult: bool = undefined;
                    if (having.op == .isTrue or having.op == .isNotTrue or having.op == .isFalse or having.op == .isNotFalse) {
                        itemResult = havingCompare(leftValue, having.op, .null);
                    } else {
                        const rightValue = try self.resolve(having.right, parameters);
                        const rightOwned = evalOwnsResult(having.right);
                        defer if (rightOwned) self.freeConcatText(rightValue);
                        itemResult = havingCompare(leftValue, having.op, rightValue);
                    }
                    if (!started) {
                        groupOk = itemResult;
                        started = true;
                    } else if (having.joinOr) {
                        total = total or groupOk;
                        groupOk = itemResult;
                    } else {
                        groupOk = groupOk and itemResult;
                    }
                }
                if (!(total or groupOk)) continue;
            }
            const output = try self.allocator.alloc(Value, value.projections.len);
            errdefer self.allocator.free(output);
            for (value.projections, 0..) |projection, outputIndex| switch (projection.expr) {
                .identifier => {
                    const parts = splitQualifier(projection.expr.identifier);
                    if (!std.ascii.eqlIgnoreCase(parts.column, groupParts.column) or !groupQualifierMatches(parts.qualifier, tbl, value.tableAlias)) return error.Unsupported;
                    output[outputIndex] = try self.copyValue(group.key);
                },
                .function => |function| {
                    if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                        const kind = functions.aggregate.AggKind.fromName(function.name).?;
                        const sep = try self.aggSeparator(kind, function, parameters);
                        var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
                        defer agg.deinit();
                        for (group.rows.items) |rowIndex| {
                            const rowValues = tbl.rows.items[rowIndex].values;
                            const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = rowValues, .prev = null };
                            if (!try self.filterKeepsRow(tbl, rowValues, function.filter, parameters, &rowOuter)) continue;
                            try self.stepAggregateContext(tbl, rowValues, function, &agg, parameters, &rowOuter);
                        }
                        output[outputIndex] = try agg.result();
                    } else {
                        return error.Unsupported;
                    }
                },
                else => return error.Unsupported,
            };
            try rows.append(self.allocator, output);
        }
        if (sortAfter) try self.sortJoinRows(&rows, columns.items, value.projections, value.orders);
        try self.paginateJoinRows(&rows, value.limit, value.offset);
        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn conflictRowTarget(self: *Connection, store: *Schema, tbl: *const Table, values: []const Value, targetColumns: []const []const u8, targetWhere: ?ast.Conditions, parameters: []const Value) anyerror!?usize {
        if (targetColumns.len == 0) {
            const rowIdx = (try conflicts.conflictRow(self.allocator, store, tbl, values, null)) orelse return null;
            if (targetWhere) |whereCond| {
                if (!try self.matches(tbl, tbl.rows.items[rowIdx].values, whereCond, parameters)) return null;
            }
            return rowIdx;
        }
        for (tbl.rows.items, 0..) |existing, rowIndex| {
            var allMatch = true;
            for (targetColumns) |name| {
                const columnIdx = columnIndex(tbl, name) catch {
                    allMatch = false;
                    break;
                };
                if (values[columnIdx] == .null or !sameValue(existing.values[columnIdx], values[columnIdx])) {
                    allMatch = false;
                    break;
                }
            }
            if (!allMatch) continue;
            if (targetWhere) |whereCond| {
                if (!try self.matches(tbl, existing.values, whereCond, parameters)) continue;
            }
            return rowIndex;
        }
        return null;
    }

    pub const UpsertOutcome = union(enum) {
        noConflict,
        skipped,
        updated: usize,
    };

    fn recomputeGeneratedColumns(self: *Connection, tbl: *const Table, row: []Value, freeOld: bool) !void {
        var colNames = try self.allocator.alloc([]const u8, tbl.columns.len);
        defer self.allocator.free(colNames);
        for (tbl.columns, 0..) |column, idx| colNames[idx] = column.name;

        var pass: usize = 0;
        while (pass < tbl.columns.len) : (pass += 1) {
            var anyChanged = false;
            for (tbl.columns, 0..) |column, index| {
                if (column.generatedExpr) |genExpr| {
                    const genVal = try exprEvaluator.eval(self.allocator, colNames, row, genExpr);
                    if (!sameValue(row[index], genVal)) {
                        if (freeOld or pass > 0) {
                            if (row[index] == .text) self.allocator.free(row[index].text);
                            if (row[index] == .blob) self.allocator.free(row[index].blob);
                        }
                        row[index] = genVal;
                        anyChanged = true;
                    } else {
                        exprEvaluator.freeValue(self.allocator, genVal);
                    }
                }
            }
            if (!anyChanged) break;
        }
    }

    fn applyUpsert(
        self: *Connection,
        store: *Schema,
        tbl: *Table,
        values: []const Value,
        targetColumns: []const []const u8,
        targetWhere: ?ast.Conditions,
        columns: []const []const u8,
        expressions: []const ast.Expr,
        where: ?ast.Conditions,
        parameters: []const Value,
    ) anyerror!UpsertOutcome {
        for (columns) |name| {
            const index = try columnIndex(tbl, name);
            if (tbl.columns[index].generatedExpr != null) return error.ConstraintViolation;
        }
        const rowIndex = (try self.conflictRowTarget(store, tbl, values, targetColumns, targetWhere, parameters)) orelse return .noConflict;
        const row = &tbl.rows.items[rowIndex];
        const excludedOuter = OuterRow{
            .table = tbl,
            .alias = "excluded",
            .values = values,
            .prev = null,
        };
        if (where) |conditions| {
            if (!try self.matchesContext(tbl, row.values, conditions, parameters, &excludedOuter)) return .skipped;
        }
        const oldSnapshot = try self.allocator.alloc(Value, row.values.len);
        defer {
            for (oldSnapshot) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
            self.allocator.free(oldSnapshot);
        }
        for (row.values, 0..) |item, index| oldSnapshot[index] = try self.copyValue(item);
        const candidate = try self.allocator.alloc(Value, row.values.len);
        defer {
            for (columns, expressions) |name, expr| {
                if (expr != .binary and expr != .unary and expr != .function and expr != .caseExpr) continue;
                const index = columnIndex(tbl, name) catch continue;
                self.freeConcatText(candidate[index]);
            }
            for (tbl.columns, 0..) |column, index| {
                if (column.generatedExpr != null and !sameValue(candidate[index], row.values[index])) {
                    exprEvaluator.freeValue(self.allocator, candidate[index]);
                }
            }
            self.allocator.free(candidate);
        }
        @memcpy(candidate, row.values);
        for (columns, expressions) |name, expression| {
            const index = try columnIndex(tbl, name);
            var newValue = try self.evalContext(tbl, row.values, expression, parameters, &excludedOuter);
            if (tbl.strict) {
                const oldTemp = newValue;
                newValue = try Schema.coerceStrict(self.allocator, tbl.columns[index].typeName, newValue);
                self.freeSupersededStrictTemp(expression, oldTemp, newValue);
            }
            candidate[index] = newValue;
        }
        try self.recomputeGeneratedColumns(tbl, candidate, false);
        try self.fireTriggers(store, tbl, .before, .update, candidate, oldSnapshot, columns);
        try store.validateUpdate(tbl, rowIndex, candidate);
        try fkActions.applyUpdateActions(self.allocator, store, tbl.name, row.values, candidate);
        for (columns, expressions) |name, expression| {
            const index = try columnIndex(tbl, name);
            var newValue = try self.evalContext(tbl, row.values, expression, parameters, &excludedOuter);
            // Tracks eval-produced ownership: complex expressions yield fresh
            // text/blobs that must be freed; plain references borrow storage.
            var ownedResult = expression == .binary or expression == .unary or expression == .function or expression == .caseExpr;
            if (newValue == .null and candidate[index] != .null) {
                newValue = candidate[index];
                ownedResult = false;
            }
            if (tbl.strict) {
                const oldTemp = newValue;
                newValue = try Schema.coerceStrict(self.allocator, tbl.columns[index].typeName, newValue);
                self.freeSupersededStrictTemp(expression, oldTemp, newValue);
            }
            // Duplicate before freeing: newValue may borrow the storage being
            // replaced (e.g. DO UPDATE SET label = label).
            const ownedCopy: Value = switch (newValue) {
                .text => |text| .{ .text = try self.allocator.dupe(u8, text) },
                .blob => |blob| .{ .blob = try self.allocator.dupe(u8, blob) },
                else => newValue,
            };
            if (row.values[index] == .text) self.allocator.free(row.values[index].text);
            if (row.values[index] == .blob) self.allocator.free(row.values[index].blob);
            row.values[index] = ownedCopy;
            // Free eval-owned text only when it cannot alias live storage
            // (CASE branches may pass a borrowed column through).
            if (ownedResult and !valueBorrowsFrom(newValue, &.{ row.values, candidate, excludedOuter.values })) self.freeConcatText(newValue);
        }
        try self.recomputeGeneratedColumns(tbl, row.values, true);
        try self.fireTriggers(store, tbl, .after, .update, row.values, oldSnapshot, columns);
        return .{ .updated = rowIndex };
    }

    fn deleteRowAt(self: *Connection, store: *Schema, tbl: *Table, rowIndex: usize) !void {
        try fkActions.applyDeleteActions(self.allocator, store, tbl.name, tbl.rows.items[rowIndex].values);
        try self.fireTriggers(store, tbl, .before, .delete, null, tbl.rows.items[rowIndex].values, &.{});
        const removed = tbl.rows.orderedRemove(rowIndex);
        try self.fireTriggers(store, tbl, .after, .delete, null, removed.values, &.{});
        for (removed.values) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
        self.allocator.free(removed.values);
    }

    fn replaceConflict(self: *Connection, store: *Schema, tbl: *Table, values: []const Value) anyerror!bool {
        const rowIndex = (try conflicts.conflictRow(self.allocator, store, tbl, values, null)) orelse return false;
        try self.deleteRowAt(store, tbl, rowIndex);
        return true;
    }

    fn resolveOrderColumnIndex(tbl: *const Table, projections: []const ast.Projection, orderCol: []const u8) ?usize {
        const targetCol = if (std.mem.lastIndexOfScalar(u8, orderCol, '.')) |dot| orderCol[dot + 1 ..] else orderCol;
        if (std.fmt.parseInt(usize, targetCol, 10)) |num| {
            if (num >= 1 and num <= tbl.columns.len) return num - 1;
        } else |_| {}
        if (columnIndex(tbl, targetCol)) |idx| return idx else |_| {}
        for (projections, 0..) |p, pIdx| {
            if (p.alias) |a| {
                if (std.ascii.eqlIgnoreCase(a, targetCol)) {
                    if (p.expr == .identifier) {
                        const pCol = if (std.mem.lastIndexOfScalar(u8, p.expr.identifier, '.')) |dot| p.expr.identifier[dot + 1 ..] else p.expr.identifier;
                        if (columnIndex(tbl, pCol)) |idx| return idx else |_| {}
                    }
                    if (pIdx < tbl.columns.len) return pIdx;
                }
            }
        }
        return null;
    }

    fn select(self: *Connection, value: anytype, parameters: []const Value) anyerror!Result {
        return self.selectWithOuter(value, parameters, null);
    }

    fn restoreStashedTable(self: *Connection, stashed: *?*Table, index: usize) void {
        const tbl = stashed.* orelse return;
        stashed.* = null;
        self.store.tables.insert(self.allocator, index, tbl) catch {
            self.store.tables.append(self.allocator, tbl) catch {};
        };
    }

    const EphemeralScope = struct {
        connection: *Connection,
        name: []const u8,
        stashed: ?*Table,
        stashIndex: usize,

        fn deinit(self: *@This()) void {
            self.connection.store.dropTable(self.name) catch {};
            self.connection.restoreStashedTable(&self.stashed, self.stashIndex);
        }
    };

    fn materializeDerivedTable(self: *Connection, ephemeralName: []const u8, source: *const Result) !EphemeralScope {
        const definitions = try self.allocator.alloc(ast.ColumnDef, source.columns.len);
        defer self.allocator.free(definitions);
        for (source.columns, 0..) |column, index| definitions[index] = .{ .name = column, .typeName = if (source.rows.len == 0) "" else source.rows[0][index].typeName() };
        try self.store.tables.ensureTotalCapacity(self.allocator, self.store.tables.items.len + 2);
        var scope = EphemeralScope{ .connection = self, .name = ephemeralName, .stashed = null, .stashIndex = 0 };
        for (self.store.tables.items, 0..) |existing, position| if (std.ascii.eqlIgnoreCase(existing.name, ephemeralName)) {
            scope.stashed = self.store.tables.orderedRemove(position);
            scope.stashIndex = position;
            break;
        };
        errdefer scope.deinit();
        try self.store.createTable(ephemeralName, definitions, &.{});
        const ephTable = self.store.find(ephemeralName).?;
        for (source.rows) |row| try self.store.appendRow(ephTable, row);
        return scope;
    }

    fn executeDerivedForDsl(pointer: *anyopaque, sub: @import("../dsl/ast_builder.zig").CompoundArm, outer: @import("../dsl/ast_builder.zig").CompoundArm) anyerror!Result {
        const self: *Connection = @ptrCast(@alignCast(pointer));
        return self.executeDerivedTable(sub, outer);
    }

    fn executeDerivedTable(self: *Connection, sub: @import("../dsl/ast_builder.zig").CompoundArm, outer: @import("../dsl/ast_builder.zig").CompoundArm) anyerror!Result {
        if (outer.stmt.* != .select) return error.InvalidSql;
        if (sub.stmt.* != .select or sub.stmt.select.fromSubquery != null) return error.InvalidSql;
        var source = try self.executeDslStatement(sub.stmt, sub.ctes, sub.recursive);
        defer source.deinit();
        const ephemeralName = outer.stmt.select.table orelse "__subquery__";
        var scope = try self.materializeDerivedTable(ephemeralName, &source);
        defer scope.deinit();
        return self.executeDslStatement(outer.stmt, outer.ctes, outer.recursive);
    }

    fn selectWithOuter(self: *Connection, value: anytype, parameters: []const Value, outer: ?*const OuterRow) anyerror!Result {
        // Resolve non-literal LIMIT/OFFSET once at entry so every path below
        // sees plain usize fields (re-entry clears limitExpr/offsetExpr).
        if (value.limitExpr != null or value.offsetExpr != null) {
            var resolved = value;
            if (value.limitExpr) |expr| {
                resolved.limit = try self.evalLimitOffset(expr, parameters);
                resolved.limitExpr = null;
            }
            if (value.offsetExpr) |expr| {
                resolved.offset = try self.evalLimitOffset(expr, parameters);
                resolved.offsetExpr = null;
            }
            return self.selectWithOuter(resolved, parameters, outer);
        }
        if (value.fromSubquery) |fromSubquery| {
            var source = try self.executeWithOuter(fromSubquery, parameters, outer);
            defer source.deinit();
            const ephemeralName = value.table orelse "__subquery__";
            var scope = try self.materializeDerivedTable(ephemeralName, &source);
            defer scope.deinit();
            var subValue = value;
            subValue.fromSubquery = null;
            return self.selectWithOuter(subValue, parameters, outer);
        }
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        var projections = std.ArrayList(ast.Projection).empty;
        defer projections.deinit(self.allocator);
        if (value.table) |tableName| {
            const resolved = self.resolveTableName(tableName) orelse {
                if (isSchemaCatalogName(tableName)) {
                    var source = try self.buildSchemaCatalog(&self.store);
                    defer source.deinit();
                    const ephemeralName = "__schema_catalog__";
                    var scope = try self.materializeDerivedTable(ephemeralName, &source);
                    defer scope.deinit();
                    var subValue = value;
                    subValue.table = ephemeralName;
                    return self.selectWithOuter(subValue, parameters, outer);
                }
                const resolvedView = self.resolveViewName(tableName) orelse return error.UnknownTable;
                const view = resolvedView.view;
                var source = try self.execute(view.sql, parameters);
                defer source.deinit();
                const ephemeralName = try std.fmt.allocPrint(self.allocator, "__view__{s}", .{tableName});
                defer self.allocator.free(ephemeralName);
                var scope = try self.materializeDerivedTable(ephemeralName, &source);
                defer scope.deinit();
                var subValue = value;
                subValue.table = ephemeralName;
                return self.selectWithOuter(subValue, parameters, outer);
            };
            const tbl = resolved.table;
            if (value.joins.len != 0) {
                // Multi-key or non-identifier GROUP BY over a join needs the
                // expression path; single bare/qualified identifier keys keep
                // the existing `collectJoinGrouped` fast path.
                const multiGroup = value.groupByExprs.len > 1 or (value.groupByExprs.len == 1 and value.groupByExprs[0] != .identifier);
                if (multiGroup) return try self.selectJoinGroupedByExprs(value, tbl, parameters, outer);
                return try self.selectJoin(value, tbl, parameters, outer);
            }
            // Multi-key / expression GROUP BY (or single non-simple key) uses
            // the expression path; the legacy single-column path stays for
            // `groupBy` set without `groupByExprs` (DSL builders).
            if (value.groupByExprs.len != 0 and !simpleSingleGroupBy(value)) return try self.selectGroupedByExprs(tbl, value, parameters, outer);
            if (value.groupBy) |groupName| return try self.selectGrouped(tbl, value, groupName, parameters);
            if (value.groupByExprs.len != 0) return try self.selectGroupedByExprs(tbl, value, parameters, outer);
            var anyAgg = false;
            for (value.projections) |p| {
                if (p.expr == .function and functions.classify(p.expr.function.name, functions.argCount(p.expr.function)) == .aggregate) {
                    anyAgg = true;
                    break;
                }
            }
            if (anyAgg) {
                var aggStates = try self.allocator.alloc(?functions.aggregate.AggState, value.projections.len);
                defer self.allocator.free(aggStates);
                for (value.projections, 0..) |p, i| {
                    if (p.expr == .function) {
                        if (functions.classify(p.expr.function.name, functions.argCount(p.expr.function)) == .aggregate) {
                            const kind = functions.aggregate.AggKind.fromName(p.expr.function.name).?;
                            const sep = try self.aggSeparator(kind, p.expr.function, parameters);
                            aggStates[i] = functions.aggregate.AggState.init(self.allocator, kind, sep);
                            try columns.append(self.allocator, p.alias orelse p.expr.function.name);
                            continue;
                        }
                    }
                    aggStates[i] = null;
                    switch (p.expr) {
                        .identifier => try columns.append(self.allocator, p.alias orelse p.expr.identifier),
                        else => try columns.append(self.allocator, p.alias orelse "?column?"),
                    }
                }
                defer {
                    for (aggStates) |*st| {
                        if (st.*) |*s| s.deinit();
                    }
                }
                var firstRow: ?[]const Value = null;
                for (tbl.rows.items) |row| {
                    const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = row.values, .prev = outer };
                    if (!try self.matchesContext(tbl, row.values, value.condition, parameters, &rowOuter)) continue;
                    if (firstRow == null) firstRow = row.values;
                    for (value.projections, 0..) |p, i| {
                        if (aggStates[i]) |*agg| {
                            if (!try self.filterKeepsRow(tbl, row.values, p.expr.function.filter, parameters, &rowOuter)) continue;
                            try self.stepAggregateContext(tbl, row.values, p.expr.function, agg, parameters, &rowOuter);
                        }
                    }
                }
                if (value.having) |arms| {
                    var total = false;
                    var groupOk = true;
                    var started = false;
                    for (arms) |having| {
                        const leftValue: Value = switch (having.left) {
                            .function => |function| blk: {
                                if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                                    const kind = functions.aggregate.AggKind.fromName(function.name).?;
                                    const sep = try self.aggSeparator(kind, function, parameters);
                                    var havingAgg = functions.aggregate.AggState.init(self.allocator, kind, sep);
                                    defer havingAgg.deinit();
                                    for (tbl.rows.items) |row| {
                                        const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = row.values, .prev = outer };
                                        if (!try self.matchesContext(tbl, row.values, value.condition, parameters, &rowOuter)) continue;
                                        if (!try self.filterKeepsRow(tbl, row.values, function.filter, parameters, &rowOuter)) continue;
                                        try self.stepAggregateContext(tbl, row.values, function, &havingAgg, parameters, &rowOuter);
                                    }
                                    break :blk try havingAgg.result();
                                }
                                return error.Unsupported;
                            },
                            else => if (firstRow) |frow| try self.materializeContext(tbl, frow, having.left, parameters, null) else .null,
                        };
                        defer if (leftValue == .text) self.allocator.free(leftValue.text) else if (leftValue == .blob) self.allocator.free(leftValue.blob);
                        var itemResult: bool = undefined;
                        if (having.op == .isTrue or having.op == .isNotTrue or having.op == .isFalse or having.op == .isNotFalse) {
                            itemResult = havingCompare(leftValue, having.op, .null);
                        } else {
                            const rightValue = try self.resolve(having.right, parameters);
                            const rightOwned = evalOwnsResult(having.right);
                            defer if (rightOwned) self.freeConcatText(rightValue);
                            itemResult = havingCompare(leftValue, having.op, rightValue);
                        }
                        if (!started) {
                            groupOk = itemResult;
                            started = true;
                        } else if (having.joinOr) {
                            total = total or groupOk;
                            groupOk = itemResult;
                        } else {
                            groupOk = groupOk and itemResult;
                        }
                    }
                    if (!(total or groupOk)) {
                        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try self.allocator.alloc([]Value, 0) };
                    }
                }
                const aggregateRow = try self.allocator.alloc(Value, value.projections.len);
                for (value.projections, 0..) |p, i| {
                    if (aggStates[i]) |*agg| {
                        aggregateRow[i] = try agg.result();
                    } else if (firstRow) |frow| {
                        const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = frow, .prev = outer };
                        aggregateRow[i] = try self.materializeContext(tbl, frow, p.expr, parameters, &rowOuter);
                    } else {
                        aggregateRow[i] = .null;
                    }
                }
                const aggregateRows = try self.allocator.alloc([]Value, 1);
                aggregateRows[0] = aggregateRow;
                return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = aggregateRows };
            }
            var hasWindow = false;
            for (value.projections) |projection| {
                switch (projection.expr) {
                    .wildcard => for (tbl.columns) |column| try columns.append(self.allocator, column.name),
                    .identifier => try columns.append(self.allocator, projection.alias orelse projection.expr.identifier),
                    .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
                    .window => |w| {
                        hasWindow = true;
                        try columns.append(self.allocator, projection.alias orelse w.funcName);
                    },
                    else => {},
                }
            }
            if (columns.items.len == 0) for (value.projections) |projection| try columns.append(self.allocator, projection.alias orelse "?column?");
            var rows = std.ArrayList([]Value).empty;
            errdefer {
                for (rows.items) |row| self.allocator.free(row);
                rows.deinit(self.allocator);
            }
            const orderedIndices = try self.plannedIndices(tbl, value.condition, parameters);
            defer self.allocator.free(orderedIndices);
            if (value.orders.len != 0) {
                // A bare rowid key orders by storage order (the engine's
                // rowid): ascending is already storage order, descending
                // reverses it. WITHOUT ROWID tables have no rowid at all.
                if (value.orders.len == 1) {
                    const sole = splitQualifier(value.orders[0].column).column;
                    if (isRowidAlias(sole)) {
                        if (tbl.withoutRowid) return error.UnknownColumn;
                        if (value.orders[0].descending) std.mem.reverse(usize, orderedIndices);
                    } else {
                        try self.sortIndexRows(tbl, value, orderedIndices);
                    }
                } else {
                    try self.sortIndexRows(tbl, value, orderedIndices);
                }
            }
            if (hasWindow) {
                var matchingRows = std.ArrayList([]const Value).empty;
                defer matchingRows.deinit(self.allocator);
                for (orderedIndices) |rowIndex| {
                    const row = tbl.rows.items[rowIndex];
                    const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = row.values, .prev = outer };
                    if (!try self.matchesContext(tbl, row.values, value.condition, parameters, &rowOuter)) continue;
                    try matchingRows.append(self.allocator, row.values);
                }
                const EvalHelper = struct {
                    conn: *Connection,
                    tbl: *const Table,
                    params: []const Value,

                    fn evalExpr(ctxPtr: *const anyopaque, expr: ast.Expr, row: []const Value) anyerror!Value {
                        const selfCtx: *const @This() = @ptrCast(@alignCast(ctxPtr));
                        return selfCtx.conn.eval(selfCtx.tbl, row, expr, selfCtx.params);
                    }
                };
                const helper = EvalHelper{ .conn = self, .tbl = tbl, .params = parameters };
                const winCtx = functions.window.WindowContext{
                    .allocator = self.allocator,
                    .rows = matchingRows.items,
                    .evalFn = EvalHelper.evalExpr,
                    .evalCtx = &helper,
                };
                var windowCols = try self.allocator.alloc(?[]Value, value.projections.len);
                @memset(windowCols, null);
                defer {
                    for (windowCols) |cOpt| {
                        if (cOpt) |cSlice| {
                            for (cSlice) |item| self.freeConcatText(item);
                            self.allocator.free(cSlice);
                        }
                    }
                    self.allocator.free(windowCols);
                }
                for (value.projections, 0..) |projection, pIdx| {
                    if (projection.expr == .window) {
                        windowCols[pIdx] = try functions.window.evaluateWindowFunction(self.allocator, projection.expr, winCtx);
                    }
                }
                var scanned: usize = 0;
                var count: usize = 0;
                for (matchingRows.items, 0..) |rowValues, rowIdx| {
                    if (value.offset) |offset| if (scanned < offset) {
                        scanned += 1;
                        continue;
                    };
                    scanned += 1;
                    const resultRow = try self.allocator.alloc(Value, value.projections.len);
                    var outIndex: usize = 0;
                    var rowOk = false;
                    defer {
                        if (!rowOk) {
                            for (resultRow[0..outIndex]) |item| self.freeConcatText(item);
                            self.allocator.free(resultRow);
                        }
                    }
                    const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = rowValues, .prev = outer };
                    for (value.projections, 0..) |projection, pIdx| {
                        if (projection.expr == .window) {
                            resultRow[outIndex] = windowCols[pIdx].?[rowIdx];
                            windowCols[pIdx].?[rowIdx] = .null;
                            outIndex += 1;
                        } else {
                            resultRow[outIndex] = try self.materializeContext(tbl, rowValues, projection.expr, parameters, &rowOuter);
                            outIndex += 1;
                        }
                    }
                    rowOk = true;
                    if (value.distinct) {
                        var duplicate = false;
                        for (rows.items) |existing| if (rowsEqual(existing, resultRow)) {
                            duplicate = true;
                            break;
                        };
                        if (duplicate) {
                            for (resultRow) |item| self.freeConcatText(item);
                            self.allocator.free(resultRow);
                            continue;
                        }
                    }
                    try rows.append(self.allocator, resultRow);
                    count += 1;
                    if (value.limit) |limit| if (count >= limit) break;
                }
                return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
            }
            var scanned: usize = 0;
            var count: usize = 0;
            for (orderedIndices) |rowIndex| {
                const row = tbl.rows.items[rowIndex];
                const rowOuter = OuterRow{ .table = tbl, .alias = value.tableAlias, .values = row.values, .prev = outer };
                if (!try self.matchesContext(tbl, row.values, value.condition, parameters, &rowOuter)) continue;
                if (value.offset) |offset| if (scanned < offset) {
                    scanned += 1;
                    continue;
                };
                scanned += 1;
                const resultRow = try self.allocator.alloc(Value, value.projections.len + if (value.projections.len == 1 and value.projections[0].expr == .wildcard) tbl.columns.len - 1 else 0);
                var outIndex: usize = 0;
                var rowOk = false;
                defer {
                    if (!rowOk) {
                        for (resultRow[0..outIndex]) |item| self.freeConcatText(item);
                        self.allocator.free(resultRow);
                    }
                }
                for (value.projections) |projection| if (projection.expr == .wildcard) {
                    for (row.values) |item| {
                        resultRow[outIndex] = try self.copyValue(item);
                        outIndex += 1;
                    }
                } else {
                    resultRow[outIndex] = try self.materializeContext(tbl, row.values, projection.expr, parameters, &rowOuter);
                    outIndex += 1;
                };
                rowOk = true;
                if (value.distinct) {
                    var duplicate = false;
                    for (rows.items) |existing| if (rowsEqual(existing, resultRow)) {
                        duplicate = true;
                        break;
                    };
                    if (duplicate) {
                        for (resultRow) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                        self.allocator.free(resultRow);
                        continue;
                    }
                }
                rows.append(self.allocator, resultRow) catch |err| {
                    for (resultRow) |item| self.freeConcatText(item);
                    self.allocator.free(resultRow);
                    return err;
                };
                count += 1;
                if (value.limit) |limit| if (count >= limit) break;
            }
            return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
        }
        const resultRow = try self.allocator.alloc(Value, value.projections.len);
        var done: usize = 0;
        // `live` disarms the row cleanup once an empty path frees the row
        // itself, so a later OOM cannot free it twice.
        var live = true;
        errdefer if (live) {
            for (resultRow[0..done]) |item| self.freeConcatText(item);
            self.allocator.free(resultRow);
        };
        for (value.projections, 0..) |projection, index| {
            const raw = try self.evalContext(null, &.{}, projection.expr, parameters, outer);
            resultRow[index] = switch (projection.expr) {
                .binary, .unary, .function => raw,
                else => try self.copyValue(raw),
            };
            done = index + 1;
        }
        for (value.projections) |projection| try columns.append(self.allocator, projection.alias orelse "?column?");
        // Sorting one row is a no-op, but unknown ORDER BY keys still fail
        // like the reference (positional or output-name match only).
        for (value.orders) |ord| {
            if (std.fmt.parseInt(usize, ord.column, 10)) |pos| {
                if (pos < 1 or pos > columns.items.len) return error.UnknownColumn;
            } else |_| {
                var found = false;
                for (columns.items) |colName| if (std.ascii.eqlIgnoreCase(colName, ord.column)) {
                    found = true;
                    break;
                };
                if (!found) {
                    const want = splitQualifier(ord.column).column;
                    for (columns.items) |colName| if (std.ascii.eqlIgnoreCase(splitQualifier(colName).column, want)) {
                        found = true;
                        break;
                    };
                }
                if (!found) return error.UnknownColumn;
            }
        }
        // A FROM-less SELECT still filters its single row: only a true
        // WHERE keeps it (NULL/false drop it, like the reference), unknown
        // columns fail, and LIMIT 0 / OFFSET past the row empties it.
        const dropRow = (value.condition != null and !try self.matchesConstantRow(resultRow, value.condition.?, parameters, outer)) or
            (value.limit != null and value.limit.? == 0) or
            (value.offset != null and value.offset.? > 0) or
            (value.having != null and !try self.matchesConstantHaving(&columns, resultRow, value.having.?, parameters));
        if (dropRow) {
            for (resultRow) |item| self.freeConcatText(item);
            self.allocator.free(resultRow);
            live = false;
            return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try self.allocator.alloc([]Value, 0) };
        }
        var rows = try self.allocator.alloc([]Value, 1);
        rows[0] = resultRow;
        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = rows };
    }

    /// Evaluates a WHERE clause against one FROM-less constant row. An empty
    /// shape stands in for the missing table: literals, parameters, and
    /// outer references resolve, unknown columns fail like the reference.
    fn matchesConstantRow(self: *Connection, row: []const Value, conditions: ast.Conditions, parameters: []const Value, outer: ?*const OuterRow) !bool {
        var emptyName: [1]u8 = .{0};
        var emptyTable = Table{ .name = &emptyName, .columns = &.{}, .constraints = &.{}, .rows = .empty };
        return self.matchesContext(&emptyTable, row, conditions, parameters, outer);
    }

    /// Evaluates HAVING over the implicit single group of a FROM-less
    /// SELECT. Identifiers resolve to projection aliases; anything else
    /// evaluates row-less. Unknown names fail like the reference.
    fn matchesConstantHaving(self: *Connection, columnNames: *const std.ArrayList([]const u8), row: []const Value, arms: ast.Having, parameters: []const Value) !bool {
        var emptyName: [1]u8 = .{0};
        var emptyTable = Table{ .name = &emptyName, .columns = &.{}, .constraints = &.{}, .rows = .empty };
        var total = false;
        var groupOk = true;
        var started = false;
        for (arms) |having| {
            const leftValue: Value = switch (having.left) {
                .identifier => |name| blk: {
                    for (columnNames.items, 0..) |colName, index| if (std.ascii.eqlIgnoreCase(colName, name)) break :blk try self.copyValue(row[index]);
                    return error.UnknownColumn;
                },
                else => try self.evalViewValue(&emptyTable, row, having.left, parameters),
            };
            defer self.freeConcatText(leftValue);
            const rightValue = try self.resolve(having.right, parameters);
            const rightOwned = evalOwnsResult(having.right);
            defer if (rightOwned) self.freeConcatText(rightValue);
            const itemResult = havingCompare(leftValue, having.op, rightValue);
            if (!started) {
                groupOk = itemResult;
                started = true;
            } else if (having.joinOr) {
                total = total or groupOk;
                groupOk = itemResult;
            } else {
                groupOk = groupOk and itemResult;
            }
        }
        return total or groupOk;
    }

    fn plannedIndices(self: *Connection, tbl: *const Table, condition: ?ast.Conditions, parameters: []const Value) ![]usize {
        var indexedColumn: ?usize = null;
        var lookup: Value = .null;
        if (condition) |conditions| if (conditions.len == 1 and conditions[0].op == .equal) {
            // The lookup value must resolve without a row (literals,
            // parameters, pure computed constants). Column references and
            // subqueries cannot — falling back to the full scan below, where
            // the complete predicate still filters every row. Resolving
            // blindly to NULL here would wrongly return no rows.
            const look = self.resolve(conditions[0].value, parameters) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk null;
            };
            if (look) |lookupVal| {
                for (self.store.indexes.items) |index| if (index.columns.len == 1 and std.ascii.eqlIgnoreCase(index.table, tbl.name) and std.ascii.eqlIgnoreCase(index.columns[0], conditions[0].column)) {
                    if (index.whereExpr) |predicate| {
                        if (!exprEvaluator.partialPredicateImpliedBy(predicate, conditions)) continue;
                    }
                    indexedColumn = try columnIndex(tbl, index.columns[0]);
                    lookup = lookupVal;
                    break;
                };
            }
        };
        var indices = std.ArrayList(usize).empty;
        defer indices.deinit(self.allocator);
        if (indexedColumn) |columnIdx| {
            for (tbl.rows.items, 0..) |row, rowIndex| if (compare(row.values[columnIdx], .equal, lookup)) try indices.append(self.allocator, rowIndex);
        } else {
            try indices.ensureTotalCapacity(self.allocator, tbl.rows.items.len);
            for (tbl.rows.items, 0..) |_, rowIndex| try indices.append(self.allocator, rowIndex);
        }
        return indices.toOwnedSlice(self.allocator);
    }

    fn freeJoinRow(allocator: std.mem.Allocator, row: *JoinRow) void {
        allocator.free(row.segments);
        allocator.free(row.frames);
    }

    fn freeJoinRows(allocator: std.mem.Allocator, rows: *std.ArrayList(JoinRow)) void {
        for (rows.items) |*row| freeJoinRow(allocator, row);
        rows.deinit(allocator);
    }

    fn extendJoinRow(self: *Connection, prev: ?*const JoinRow, tbl: *const Table, alias: ?[]const u8, values: []const Value, segCount: usize, outer: ?*const OuterRow) !JoinRow {
        const segments = try self.allocator.alloc(JoinSegment, segCount);
        errdefer self.allocator.free(segments);
        const frames = try self.allocator.alloc(OuterRow, segCount);
        errdefer self.allocator.free(frames);
        if (prev) |existing| std.mem.copyForwards(JoinSegment, segments[0 .. segCount - 1], existing.segments);
        segments[segCount - 1] = .{ .table = tbl, .alias = alias, .values = values };
        for (frames, 0..) |*frame, index| frame.* = .{ .table = segments[index].table, .alias = segments[index].alias, .values = segments[index].values, .prev = if (index + 1 < segCount) &frames[index + 1] else outer };
        return .{ .segments = segments, .frames = frames };
    }

    fn chainSideValue(segments: []const JoinSegment, right: *const Table, rightAlias: ?[]const u8, rightValues: []const Value, tableName: []const u8, column: []const u8, leftSide: bool) !Value {
        if (tableName.len == 0) {
            if (leftSide) {
                var found: ?usize = null;
                var foundIndex: usize = 0;
                for (segments, 0..) |seg, si| if (columnIndex(seg.table, column) catch null) |index| {
                    if (found != null) return error.AmbiguousColumn;
                    found = si;
                    foundIndex = index;
                };
                if (found) |si| return segments[si].values[foundIndex];
                return error.UnknownColumn;
            }
            return rightValues[try columnIndex(right, column)];
        }
        for (segments) |seg| if (groupQualifierMatches(tableName, seg.table, seg.alias)) return seg.values[try columnIndex(seg.table, column)];
        if (groupQualifierMatches(tableName, right, rightAlias)) return rightValues[try columnIndex(right, column)];
        return error.UnknownColumn;
    }

    fn chainPairMatches(segments: []const JoinSegment, right: *const Table, rightAlias: ?[]const u8, rightValues: []const Value, join: ast.Join, merge: ChainMerge) !bool {
        if (join.kind == .cross and !join.mergeOutput) return true;
        if (join.mergeOutput) {
            for (merge.pairs) |pair| if (!compare(segments[pair.seg].values[pair.left], .equal, rightValues[pair.right])) return false;
            return true;
        }
        const leftValue = try chainSideValue(segments, right, rightAlias, rightValues, join.leftTable, join.leftColumn, true);
        const rightValue = try chainSideValue(segments, right, rightAlias, rightValues, join.rightTable, join.rightColumn, false);
        return compare(leftValue, .equal, rightValue);
    }

    fn findMergedGroup(groups: []const MergedGroup, name: []const u8) ?usize {
        for (groups, 0..) |group, index| if (std.ascii.eqlIgnoreCase(group.name, name)) return index;
        return null;
    }

    fn collectJoinBareIdents(self: *Connection, expr: ast.Expr, out: *std.ArrayList([]const u8)) !void {
        switch (expr) {
            .identifier => |name| if (std.mem.indexOfScalar(u8, name, '.') == null) try out.append(self.allocator, name),
            .binary => |b| {
                try self.collectJoinBareIdents(b.left.*, out);
                try self.collectJoinBareIdents(b.right.*, out);
            },
            .unary => |u| try self.collectJoinBareIdents(u.expr.*, out),
            .function => |f| {
                try self.collectJoinBareIdents(f.argument.*, out);
                if (f.argument2) |a| try self.collectJoinBareIdents(a.*, out);
                if (f.argument3) |a| try self.collectJoinBareIdents(a.*, out);
                for (f.extraArgs) |a| try self.collectJoinBareIdents(a, out);
            },
            .caseExpr => |c| {
                if (c.base) |b| try self.collectJoinBareIdents(b.*, out);
                for (c.whens) |when| {
                    try self.collectJoinBareIdents(when.condition, out);
                    try self.collectJoinBareIdents(when.result, out);
                }
                if (c.otherwise) |o| try self.collectJoinBareIdents(o.*, out);
            },
            .patternMatch => |m| {
                try self.collectJoinBareIdents(m.value.*, out);
                try self.collectJoinBareIdents(m.pattern.*, out);
                if (m.escape) |e| try self.collectJoinBareIdents(e.*, out);
            },
            .collate => |node| try self.collectJoinBareIdents(node.expr.*, out),
            .inList => |l| {
                try self.collectJoinBareIdents(l.expr.*, out);
                for (l.list) |item| try self.collectJoinBareIdents(item, out);
            },
            .inSubquery => |s| try self.collectJoinBareIdents(s.expr.*, out),
            .window => |w| {
                if (w.argument) |a| try self.collectJoinBareIdents(a.*, out);
                if (w.argument2) |a| try self.collectJoinBareIdents(a.*, out);
                for (w.extraArgs) |a| try self.collectJoinBareIdents(a, out);
                for (w.partitionBy) |a| try self.collectJoinBareIdents(a, out);
                for (w.orderBy) |o| try self.collectJoinBareIdents(o.expr, out);
            },
            else => {},
        }
    }

    fn checkJoinAmbiguous(self: *Connection, tables: []const *const Table, groups: []const MergedGroup, names: []const []const u8) !void {
        _ = self;
        for (names) |name| {
            if (name.len == 0) continue;
            if (findMergedGroup(groups, name) != null) continue;
            var count: usize = 0;
            for (tables) |tbl| if (columnIndex(tbl, name) catch null) |_| {
                count += 1;
                if (count > 1) return error.AmbiguousColumn;
            };
        }
    }

    fn joinRowField(row: JoinRow, groups: []const MergedGroup, qualifier: []const u8, column: []const u8) !Value {
        if (qualifier.len != 0) {
            for (row.segments) |seg| if (groupQualifierMatches(qualifier, seg.table, seg.alias)) return seg.values[try columnIndex(seg.table, column)];
            return error.UnknownColumn;
        }
        if (findMergedGroup(groups, column)) |index| {
            var result: Value = .null;
            for (groups[index].members.items) |member| {
                const candidate = row.segments[member.seg].values[member.col];
                if (result == .null and candidate != .null) result = candidate;
            }
            return result;
        }
        for (row.segments, 0..) |seg, si| if (columnIndex(seg.table, column) catch null) |index| {
            for (row.segments, 0..) |other, oi| {
                if (oi == si) continue;
                if (columnIndex(other.table, column) catch null) |_| return error.AmbiguousColumn;
            }
            return seg.values[index];
        };
        return error.UnknownColumn;
    }

    fn joinRowPasses(self: *Connection, row: JoinRow, condition: ?ast.Conditions, parameters: []const Value) !bool {
        if (condition == null) return true;
        return self.matchesContext(row.segments[0].table, row.segments[0].values, condition, parameters, &row.frames[0]);
    }

    /// Evaluate a JOIN ON expression list against the already-extended row.
    fn joinOnPasses(self: *Connection, row: JoinRow, conditions: ast.Conditions, parameters: []const Value) !bool {
        return self.matchesContext(row.segments[0].table, row.segments[0].values, conditions, parameters, &row.frames[0]);
    }

    fn evalJoinRowExpr(self: *Connection, row: JoinRow, expr: ast.Expr, parameters: []const Value) !Value {
        return self.evalContext(null, &.{}, expr, parameters, &row.frames[0]);
    }

    fn materializeJoinRowExpr(self: *Connection, row: JoinRow, expr: ast.Expr, parameters: []const Value) !Value {
        const raw = try self.evalJoinRowExpr(row, expr, parameters);
        return switch (expr) {
            .binary, .unary, .function => raw,
            else => try self.copyValue(raw),
        };
    }

    fn freeJoinResultRows(self: *Connection, rows: *std.ArrayList([]Value)) void {
        for (rows.items) |row| {
            for (row) |item| self.freeConcatText(item);
            self.allocator.free(row);
        }
        rows.deinit(self.allocator);
    }

    const ResolvedSortKey = compareBridge.SortKey;

    fn isRowidAlias(name: []const u8) bool {
        return std.ascii.eqlIgnoreCase(name, "rowid") or std.ascii.eqlIgnoreCase(name, "_rowid_") or std.ascii.eqlIgnoreCase(name, "oid");
    }

    fn compareRowsByKeys(a: []const Value, b: []const Value, sortKeys: []const ResolvedSortKey) std.math.Order {
        return compareBridge.compareRowsByKeys(a, b, sortKeys);
    }

    fn resolveSortOutputIndex(columns: []const []const u8, projections: ?[]const ast.Projection, orderColumn: []const u8) ?usize {
        if (std.fmt.parseInt(usize, orderColumn, 10)) |pos| {
            if (pos >= 1 and pos <= columns.len) return pos - 1;
        } else |_| {}
        for (columns, 0..) |name, idx| if (std.ascii.eqlIgnoreCase(name, orderColumn)) return idx;
        const parts = splitQualifier(orderColumn);
        if (parts.qualifier.len != 0) {
            if (projections) |projs| {
                for (projs, 0..) |proj, idx| {
                    if (proj.expr == .identifier) {
                        const exprParts = splitQualifier(proj.expr.identifier);
                        if (exprParts.qualifier.len != 0 and std.ascii.eqlIgnoreCase(exprParts.qualifier, parts.qualifier) and std.ascii.eqlIgnoreCase(exprParts.column, parts.column)) return idx;
                    }
                }
            }
        }
        // A qualified key never falls back to a bare-column match: qualifiers
        // are load-bearing scope, and guessing a same-named column from another
        // table silently sorts by the wrong key. Unresolvable qualified keys
        // return null so callers use table-scope resolution or report the
        // construct as unsupported.
        if (parts.qualifier.len == 0) {
            for (columns, 0..) |name, idx| if (std.ascii.eqlIgnoreCase(splitQualifier(name).column, parts.column)) return idx;
        }
        return null;
    }

    fn sortIndexRows(self: *Connection, tbl: *const Table, value: anytype, orderedIndices: []usize) !void {
        const sortKeys = try self.allocator.alloc(ResolvedSortKey, value.orders.len);
        defer self.allocator.free(sortKeys);
        for (value.orders, 0..) |keyOrder, keyIndex| {
            sortKeys[keyIndex] = .{ .colIdx = resolveOrderColumnIndex(tbl, value.projections, keyOrder.column) orelse try columnIndex(tbl, keyOrder.column), .descending = keyOrder.descending, .collate = keyOrder.collate, .nullsFirst = keyOrder.nullsFirst };
        }
        var i: usize = 0;
        while (i < orderedIndices.len) : (i += 1) {
            var j = i + 1;
            while (j < orderedIndices.len) : (j += 1) {
                if (compareRowsByKeys(tbl.rows.items[orderedIndices[i]].values, tbl.rows.items[orderedIndices[j]].values, sortKeys) == .gt)
                    std.mem.swap(usize, &orderedIndices[i], &orderedIndices[j]);
            }
        }
    }

    fn sortJoinRows(self: *Connection, rows: *std.ArrayList([]Value), columns: []const []const u8, projections: ?[]const ast.Projection, orders: []const ast.Order) !void {
        if (orders.len == 0) return;
        const sortKeys = try self.allocator.alloc(ResolvedSortKey, orders.len);
        defer self.allocator.free(sortKeys);
        for (orders, 0..) |ord, keyIndex| {
            sortKeys[keyIndex] = .{ .colIdx = resolveSortOutputIndex(columns, projections, ord.column) orelse return error.Unsupported, .descending = ord.descending, .collate = ord.collate, .nullsFirst = ord.nullsFirst };
        }
        var i: usize = 0;
        while (i < rows.items.len) : (i += 1) {
            var j = i + 1;
            while (j < rows.items.len) : (j += 1) {
                if (compareRowsByKeys(rows.items[i], rows.items[j], sortKeys) == .gt)
                    std.mem.swap([]Value, &rows.items[i], &rows.items[j]);
            }
        }
    }

    fn paginateJoinRows(self: *Connection, rows: *std.ArrayList([]Value), limit: ?usize, offset: ?usize) !void {
        if (limit == null and offset == null) return;
        const start = @min(offset orelse 0, rows.items.len);
        var end = rows.items.len;
        if (limit) |max| end = @min(start +| max, rows.items.len);
        var kept = std.ArrayList([]Value).empty;
        errdefer kept.deinit(self.allocator);
        for (rows.items, 0..) |row, index| {
            if (index >= start and index < end) try kept.append(self.allocator, row);
        }
        for (rows.items, 0..) |row, index| {
            if (index < start or index >= end) {
                for (row) |item| self.freeConcatText(item);
                self.allocator.free(row);
            }
        }
        rows.deinit(self.allocator);
        rows.* = kept;
    }

    const QualifierParts = struct { qualifier: []const u8, column: []const u8 };

    fn splitQualifier(name: []const u8) QualifierParts {
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| return .{ .qualifier = name[0..dot], .column = name[dot + 1 ..] };
        return .{ .qualifier = "", .column = name };
    }

    fn qualifierTablePart(qualifier: []const u8) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, qualifier, '.')) |dot| return qualifier[dot + 1 ..];
        return qualifier;
    }

    fn groupQualifierMatches(qualifier: []const u8, tbl: *const Table, alias: ?[]const u8) bool {
        if (qualifier.len == 0) return true;
        const tablePart = qualifierTablePart(qualifier);
        if (std.ascii.eqlIgnoreCase(tablePart, tbl.name)) return true;
        if (alias) |name| if (std.ascii.eqlIgnoreCase(tablePart, name)) return true;
        return false;
    }

    fn stripSchemaQualifier(self: *Connection, name: []const u8) []const u8 {
        const firstDot = std.mem.indexOfScalar(u8, name, '.') orelse return name;
        if (std.mem.indexOfScalar(u8, name[firstDot + 1 ..], '.') == null) return name;
        const schemaName = name[0..firstDot];
        if (std.ascii.eqlIgnoreCase(schemaName, "main") or std.ascii.eqlIgnoreCase(schemaName, "temp")) return name[firstDot + 1 ..];
        for (self.attached.items) |*db| if (std.ascii.eqlIgnoreCase(db.name, schemaName)) return name[firstDot + 1 ..];
        return name;
    }

    const KeyLoc = struct { provider: usize, group: ?usize };

    fn resolveJoinKey(tables: []const *const Table, aliases: []const ?[]const u8, groups: []const MergedGroup, qualifier: []const u8, column: []const u8) !KeyLoc {
        if (qualifier.len != 0) {
            for (tables, 0..) |tbl, index| if (groupQualifierMatches(qualifier, tbl, aliases[index])) {
                _ = try columnIndex(tbl, column);
                return .{ .provider = index, .group = null };
            };
            return error.UnknownColumn;
        }
        if (findMergedGroup(groups, column)) |index| return .{ .provider = groups[index].members.items[0].seg, .group = index };
        var found: ?usize = null;
        for (tables, 0..) |tbl, index| if (columnIndex(tbl, column) catch null) |_| {
            if (found != null) return error.AmbiguousColumn;
            found = index;
        };
        if (found) |index| return .{ .provider = index, .group = null };
        return error.UnknownColumn;
    }

    fn keyQualifierOk(parts: QualifierParts, keyName: []const u8, tables: []const *const Table, aliases: []const ?[]const u8, loc: KeyLoc, groups: []const MergedGroup) bool {
        if (!std.ascii.eqlIgnoreCase(parts.column, keyName)) return false;
        if (parts.qualifier.len == 0) return true;
        if (groupQualifierMatches(parts.qualifier, tables[loc.provider], aliases[loc.provider])) return true;
        if (loc.group) |gi| {
            for (groups[gi].members.items) |member| if (groupQualifierMatches(parts.qualifier, tables[member.seg], aliases[member.seg])) return true;
        }
        return false;
    }

    fn joinKeyValue(self: *Connection, row: JoinRow, groups: []const MergedGroup, parts: QualifierParts, loc: KeyLoc) !Value {
        if (loc.group) |gi| {
            var result: Value = .null;
            for (groups[gi].members.items) |member| {
                const candidate = row.segments[member.seg].values[member.col];
                if (result == .null and candidate != .null) result = try self.copyValue(candidate);
            }
            return result;
        }
        const seg = row.segments[loc.provider];
        return try self.copyValue(seg.values[try columnIndex(seg.table, parts.column)]);
    }

    fn nullExtendJoinRow(self: *Connection, tables: []const *const Table, aliases: []const ?[]const u8, slabs: []const []Value, right: *const Table, rightAlias: ?[]const u8, rightValues: []const Value, segCount: usize, outer: ?*const OuterRow) !JoinRow {
        const segments = try self.allocator.alloc(JoinSegment, segCount);
        errdefer self.allocator.free(segments);
        const frames = try self.allocator.alloc(OuterRow, segCount);
        errdefer self.allocator.free(frames);
        for (0..segCount - 1) |index| segments[index] = .{ .table = tables[index], .alias = aliases[index], .values = slabs[index] };
        segments[segCount - 1] = .{ .table = right, .alias = rightAlias, .values = rightValues };
        for (frames, 0..) |*frame, index| frame.* = .{ .table = segments[index].table, .alias = segments[index].alias, .values = segments[index].values, .prev = if (index + 1 < segCount) &frames[index + 1] else outer };
        return .{ .segments = segments, .frames = frames };
    }

    fn selectJoinGroupedByExprs(self: *Connection, value: anytype, left: *const Table, parameters: []const Value, outer: ?*const OuterRow) !Result {
        // Build join pairs first (same as selectJoin), then group by exprs.
        // Reuse selectJoin's pair-building by calling through a temporary
        // shape: we duplicate the minimal setup here.
        const joins = value.joins;
        var tables = std.ArrayList(*const Table).empty;
        defer tables.deinit(self.allocator);
        try tables.append(self.allocator, left);
        for (joins) |join| {
            const resolvedJoin = self.resolveTableName(join.table) orelse return error.UnknownTable;
            try tables.append(self.allocator, resolvedJoin.table);
        }
        var aliases = std.ArrayList(?[]const u8).empty;
        defer aliases.deinit(self.allocator);
        try aliases.append(self.allocator, value.tableAlias);
        for (joins) |join| try aliases.append(self.allocator, join.tableAlias);
        // For simplicity, only inner/cross equi/OFF pairs are supported on
        // this multi-key path when merges are required — merge groups still
        // work because chainPairMatches is applied below; skip selectJoin
        // fallback to avoid mutual recursion with selectJoin.
        var current = std.ArrayList(JoinRow).empty;
        defer freeJoinRows(self.allocator, &current);
        for (left.rows.items) |leftRow| try current.append(self.allocator, try self.extendJoinRow(null, left, value.tableAlias, leftRow.values, 1, outer));
        for (joins, 0..) |join, joinIndex| {
            const right = tables.items[joinIndex + 1];
            const rightAlias = join.tableAlias;
            var next = std.ArrayList(JoinRow).empty;
            errdefer freeJoinRows(self.allocator, &next);
            const rightMatched = try self.allocator.alloc(bool, right.rows.items.len);
            defer self.allocator.free(rightMatched);
            @memset(rightMatched, false);
            for (current.items) |*row| {
                var matched = false;
                for (right.rows.items, 0..) |rightRow, rightRowIndex| {
                    if (join.onExpr != null) {
                        var candidate = try self.extendJoinRow(row, right, rightAlias, rightRow.values, joinIndex + 2, outer);
                        const passes = self.joinOnPasses(candidate, join.onExpr.?, parameters) catch |err| {
                            freeJoinRow(self.allocator, &candidate);
                            return err;
                        };
                        if (!passes) {
                            freeJoinRow(self.allocator, &candidate);
                            continue;
                        }
                        matched = true;
                        rightMatched[rightRowIndex] = true;
                        try next.append(self.allocator, candidate);
                        continue;
                    }
                    // Simple pair or cross join without merge groups.
                    const dummyMerge = ChainMerge{ .pairs = &.{}, .droppedRight = &.{} };
                    if (!try chainPairMatches(row.segments, right, rightAlias, rightRow.values, join, dummyMerge)) continue;
                    matched = true;
                    rightMatched[rightRowIndex] = true;
                    try next.append(self.allocator, try self.extendJoinRow(row, right, rightAlias, rightRow.values, joinIndex + 2, outer));
                }
                if ((join.kind == .left or join.kind == .full) and !matched) {
                    const nullVals = try self.allocator.alloc(Value, right.columns.len);
                    defer self.allocator.free(nullVals);
                    @memset(nullVals, .null);
                    try next.append(self.allocator, try self.extendJoinRow(row, right, rightAlias, nullVals, joinIndex + 2, outer));
                }
            }
            freeJoinRows(self.allocator, &current);
            current = next;
        }
        var pairs = std.ArrayList(JoinRow).empty;
        defer {
            freeJoinRows(self.allocator, &pairs);
        }
        for (current.items) |row| {
            if (try self.joinRowPasses(row, value.condition, parameters)) {
                try pairs.append(self.allocator, row);
            } else {
                freeJoinRow(self.allocator, @constCast(&row));
            }
        }
        // Ownership: pairs took ownership of filtered rows from current;
        // current still owns unfiltered — clear current without free.
        current.clearRetainingCapacity();
        return try self.selectJoinGroupedByExprsFromPairs(pairs.items, value, parameters, outer);
    }

    /// Group already-built join pairs by `groupByExprs` and project.
    fn selectJoinGroupedByExprsFromPairs(self: *Connection, pairs: []const JoinRow, value: anytype, parameters: []const Value, outer: ?*const OuterRow) !Result {
        _ = outer;
        const keyExprs = value.groupByExprs;
        if (keyExprs.len == 0) return error.InvalidSql;
        const Group = struct { keys: []Value, rows: std.ArrayList(usize) };
        var groups = std.ArrayList(Group).empty;
        defer {
            for (groups.items) |*group| {
                for (group.keys) |k| self.freeConcatText(k);
                self.allocator.free(group.keys);
                group.rows.deinit(self.allocator);
            }
            groups.deinit(self.allocator);
        }
        for (pairs, 0..) |pair, pairIndex| {
            const rowKeys = try self.allocator.alloc(Value, keyExprs.len);
            var keyCount: usize = 0;
            errdefer {
                for (rowKeys[0..keyCount]) |k| self.freeConcatText(k);
                self.allocator.free(rowKeys);
            }
            for (keyExprs, 0..) |keyExpr, ki| {
                rowKeys[ki] = try self.materializeJoinRowExpr(pair, keyExpr, parameters);
                keyCount = ki + 1;
            }
            var found: ?usize = null;
            outerGroup: for (groups.items, 0..) |group, position| {
                if (group.keys.len != rowKeys.len) continue;
                for (group.keys, rowKeys) |gk, rk| if (!sameValue(gk, rk)) continue :outerGroup;
                found = position;
                break;
            }
            if (found) |position| {
                for (rowKeys) |k| self.freeConcatText(k);
                self.allocator.free(rowKeys);
                try groups.items[position].rows.append(self.allocator, pairIndex);
            } else {
                try groups.append(self.allocator, .{ .keys = rowKeys, .rows = .empty });
                try groups.items[groups.items.len - 1].rows.append(self.allocator, pairIndex);
            }
        }
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        for (value.projections) |projection| switch (projection.expr) {
            .identifier => try columns.append(self.allocator, projection.alias orelse splitQualifier(projection.expr.identifier).column),
            .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
            else => try columns.append(self.allocator, projection.alias orelse "?column?"),
        };
        var rows = std.ArrayList([]Value).empty;
        errdefer self.freeJoinResultRows(&rows);
        for (groups.items) |group| {
            const firstPair = pairs[group.rows.items[0]];
            if (value.having) |arms| {
                var total = false;
                var groupOk = true;
                var started = false;
                for (arms) |having| {
                    var leftVal: Value = undefined;
                    var leftOwned = false;
                    if (having.left == .identifier) {
                        var matched: ?Value = null;
                        for (keyExprs, group.keys) |keyExpr, keyValue| {
                            if (keyExpr == .identifier and std.ascii.eqlIgnoreCase(keyExpr.identifier, having.left.identifier)) {
                                matched = keyValue;
                                break;
                            }
                        }
                        if (matched) |k| {
                            leftVal = try self.copyValue(k);
                            leftOwned = true;
                        }
                    }
                    if (!leftOwned) {
                        if (having.left == .function and functions.classify(having.left.function.name, functions.argCount(having.left.function)) == .aggregate) {
                            leftVal = try self.evalJoinAggregateOverGroup(pairs, group.rows.items, having.left.function, parameters);
                            leftOwned = true;
                        } else {
                            leftVal = try self.materializeJoinRowExpr(firstPair, having.left, parameters);
                            leftOwned = having.left == .binary or having.left == .unary or having.left == .function;
                        }
                    }
                    if (leftOwned) {
                        if (leftVal == .text or leftVal == .blob) self.freeConcatText(leftVal);
                    }
                    var itemResult: bool = undefined;
                    if (having.op == .isTrue or having.op == .isNotTrue or having.op == .isFalse or having.op == .isNotFalse) {
                        itemResult = havingCompare(leftVal, having.op, .null);
                    } else {
                        const rightValue = try self.resolve(having.right, parameters);
                        const rightOwned = evalOwnsResult(having.right);
                        defer if (rightOwned) self.freeConcatText(rightValue);
                        itemResult = havingCompare(leftVal, having.op, rightValue);
                    }
                    if (!started) {
                        groupOk = itemResult;
                        started = true;
                    } else if (having.joinOr) {
                        total = total or groupOk;
                        groupOk = itemResult;
                    } else {
                        groupOk = groupOk and itemResult;
                    }
                }
                if (!(total or groupOk)) continue;
            }
            const output = try self.allocator.alloc(Value, value.projections.len);
            var outDone: usize = 0;
            errdefer {
                for (output[0..outDone]) |item| self.freeConcatText(item);
                self.allocator.free(output);
            }
            for (value.projections, 0..) |projection, oi| {
                switch (projection.expr) {
                    .identifier => {
                        var matched: ?Value = null;
                        for (keyExprs, group.keys) |keyExpr, keyValue| {
                            if (keyExpr == .identifier and std.ascii.eqlIgnoreCase(keyExpr.identifier, projection.expr.identifier)) {
                                matched = keyValue;
                                break;
                            }
                        }
                        if (matched) |k| {
                            output[oi] = try self.copyValue(k);
                        } else {
                            output[oi] = try self.materializeJoinRowExpr(firstPair, projection.expr, parameters);
                        }
                    },
                    .function => |function| {
                        if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                            output[oi] = try self.evalJoinAggregateOverGroup(pairs, group.rows.items, function, parameters);
                        } else {
                            output[oi] = try self.materializeJoinRowExpr(firstPair, projection.expr, parameters);
                        }
                    },
                    else => output[oi] = try self.materializeJoinRowExpr(firstPair, projection.expr, parameters),
                }
                outDone = oi + 1;
            }
            try rows.append(self.allocator, output);
        }
        try self.sortJoinRows(&rows, columns.items, value.projections, value.orders);
        try self.paginateJoinRows(&rows, value.limit, value.offset);
        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn evalJoinAggregateOverGroup(self: *Connection, pairs: []const JoinRow, rowIndices: []const usize, function: anytype, parameters: []const Value) !Value {
        const kind = functions.aggregate.AggKind.fromName(function.name).?;
        const sep = try self.aggSeparator(kind, function, parameters);
        var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
        defer agg.deinit();
        for (rowIndices) |pairIndex| {
            const pair = pairs[pairIndex];
            if (!try self.filterKeepsRow(pair.segments[0].table, pair.segments[0].values, function.filter, parameters, &pair.frames[0])) continue;
            if (function.argument.* == .wildcard) {
                agg.stepWildcard();
            } else {
                const item = try self.evalJoinRowExpr(pair, function.argument.*, parameters);
                try agg.step(item, function.distinct);
                if (function.argument2 != null and kind == .jsonGroupObject) {
                    const valItem = try self.evalJoinRowExpr(pair, function.argument2.?.*, parameters);
                    try agg.step(valItem, false);
                }
            }
        }
        return try agg.result();
    }

    fn selectJoin(self: *Connection, value: anytype, left: *const Table, parameters: []const Value, outer: ?*const OuterRow) !Result {
        // Multi-key GROUP BY over joins: build the pair set once, then group
        // by evaluating key expressions against each join row's frames.
        if (value.groupByExprs.len != 0 and (value.groupByExprs.len > 1 or value.groupByExprs[0] != .identifier)) {
            return try self.selectJoinGroupedByExprs(value, left, parameters, outer);
        }
        const joins = value.joins;
        var tables = std.ArrayList(*const Table).empty;
        defer tables.deinit(self.allocator);
        try tables.append(self.allocator, left);
        for (joins) |join| {
            const resolved = self.resolveTableName(join.table) orelse return error.UnknownTable;
            try tables.append(self.allocator, resolved.table);
        }
        var aliases = std.ArrayList(?[]const u8).empty;
        defer aliases.deinit(self.allocator);
        try aliases.append(self.allocator, value.tableAlias);
        for (joins) |join| try aliases.append(self.allocator, join.tableAlias);
        var merges = std.ArrayList(ChainMerge).empty;
        defer {
            for (merges.items) |merge| {
                if (merge.pairs.len != 0) self.allocator.free(merge.pairs);
                if (merge.droppedRight.len != 0) self.allocator.free(merge.droppedRight);
            }
            merges.deinit(self.allocator);
        }
        var mergedGroups = std.ArrayList(MergedGroup).empty;
        defer {
            for (mergedGroups.items) |*group| group.members.deinit(self.allocator);
            mergedGroups.deinit(self.allocator);
        }
        for (joins, 0..) |join, joinIndex| {
            const right = tables.items[joinIndex + 1];
            var mergePairs = std.ArrayList(ChainMergePair).empty;
            errdefer mergePairs.deinit(self.allocator);
            var dropped = std.ArrayList(bool).empty;
            errdefer dropped.deinit(self.allocator);
            try dropped.appendNTimes(self.allocator, false, right.columns.len);
            if (join.mergeOutput) {
                if (join.leftTable.len == 0) {
                    for (right.columns, 0..) |rightColumn, rightIdx| {
                        var found = false;
                        for (tables.items[0 .. joinIndex + 1], 0..) |segTable, segIdx| {
                            if (columnIndex(segTable, rightColumn.name) catch null) |leftIdx| {
                                try mergePairs.append(self.allocator, .{ .seg = segIdx, .left = leftIdx, .right = rightIdx });
                                found = true;
                                break;
                            }
                        }
                        if (found) dropped.items[rightIdx] = true;
                    }
                } else {
                    const mergeNames: []const []const u8 = if (join.usingColumns.len != 0) join.usingColumns else &[_][]const u8{join.leftColumn};
                    for (mergeNames) |name| {
                        var accSeg: ?usize = null;
                        var accIdx: usize = 0;
                        for (tables.items[0 .. joinIndex + 1], 0..) |segTable, segIdx| {
                            if (columnIndex(segTable, name) catch null) |idx| {
                                accSeg = segIdx;
                                accIdx = idx;
                                break;
                            }
                        }
                        const found = accSeg orelse return error.UnknownColumn;
                        const rightIdx = try columnIndex(right, name);
                        try mergePairs.append(self.allocator, .{ .seg = found, .left = accIdx, .right = rightIdx });
                        dropped.items[rightIdx] = true;
                    }
                }
                for (mergePairs.items) |pair| {
                    const colName = tables.items[pair.seg].columns[pair.left].name;
                    if (findMergedGroup(mergedGroups.items, colName)) |groupIndex| {
                        try mergedGroups.items[groupIndex].members.append(self.allocator, .{ .seg = joinIndex + 1, .col = pair.right });
                    } else {
                        var members = std.ArrayList(MergeMember).empty;
                        errdefer members.deinit(self.allocator);
                        try members.append(self.allocator, .{ .seg = pair.seg, .col = pair.left });
                        try members.append(self.allocator, .{ .seg = joinIndex + 1, .col = pair.right });
                        try mergedGroups.append(self.allocator, .{ .name = colName, .members = members });
                    }
                }
            }
            try merges.append(self.allocator, .{
                .pairs = if (mergePairs.items.len == 0) &.{} else try mergePairs.toOwnedSlice(self.allocator),
                .droppedRight = if (dropped.items.len == 0) &.{} else try dropped.toOwnedSlice(self.allocator),
            });
        }
        // SQLite resolves unqualified join references against every table in
        // scope and reports ambiguity instead of guessing. USING/NATURAL
        // merged columns coalesce and are exempt.
        {
            var bare = std.ArrayList([]const u8).empty;
            defer bare.deinit(self.allocator);
            if (value.condition) |conds| for (conds) |cond| {
                if (cond.column.len != 0 and std.mem.indexOfScalar(u8, cond.column, '.') == null) try bare.append(self.allocator, cond.column);
                if (cond.leftExpr) |e| try self.collectJoinBareIdents(e, &bare);
                try self.collectJoinBareIdents(cond.value, &bare);
                if (cond.value2) |v| try self.collectJoinBareIdents(v, &bare);
                for (cond.listValues) |v| try self.collectJoinBareIdents(v, &bare);
                if (cond.escape) |e| try self.collectJoinBareIdents(e, &bare);
            };
            for (value.projections) |projection| try self.collectJoinBareIdents(projection.expr, &bare);
            if (value.having) |arms| {
                for (arms) |having| {
                    try self.collectJoinBareIdents(having.left, &bare);
                    try self.collectJoinBareIdents(having.right, &bare);
                }
            }
            for (value.orders) |ord| {
                const parts = splitQualifier(ord.column);
                if (parts.qualifier.len == 0) {
                    var inOutput = false;
                    for (value.projections) |projection| {
                        if (projection.alias) |a| {
                            if (std.ascii.eqlIgnoreCase(a, parts.column)) {
                                inOutput = true;
                                break;
                            }
                        } else if (projection.expr == .identifier) {
                            if (std.ascii.eqlIgnoreCase(splitQualifier(projection.expr.identifier).column, parts.column)) {
                                inOutput = true;
                                break;
                            }
                        }
                    }
                    if (!inOutput) try bare.append(self.allocator, parts.column);
                }
            }
            try self.checkJoinAmbiguous(tables.items, mergedGroups.items, bare.items);
        }
        var slabs = std.ArrayList([]Value).empty;
        defer {
            for (slabs.items) |slab| self.allocator.free(slab);
            slabs.deinit(self.allocator);
        }
        for (tables.items) |tbl| {
            const slab = try self.allocator.alloc(Value, tbl.columns.len);
            @memset(slab, .null);
            try slabs.append(self.allocator, slab);
        }
        var current = std.ArrayList(JoinRow).empty;
        defer freeJoinRows(self.allocator, &current);
        for (left.rows.items) |leftRow| try current.append(self.allocator, try self.extendJoinRow(null, left, value.tableAlias, leftRow.values, 1, outer));
        for (joins, 0..) |join, joinIndex| {
            const right = tables.items[joinIndex + 1];
            const rightAlias = join.tableAlias;
            const merge = merges.items[joinIndex];
            var next = std.ArrayList(JoinRow).empty;
            errdefer freeJoinRows(self.allocator, &next);
            const rightMatched = try self.allocator.alloc(bool, right.rows.items.len);
            defer self.allocator.free(rightMatched);
            @memset(rightMatched, false);
            for (current.items) |*row| {
                var matched = false;
                for (right.rows.items, 0..) |rightRow, rightRowIndex| {
                    // General ON expressions need the extended row in scope;
                    // evaluate after extending, then drop non-matching pairs.
                    if (join.onExpr != null) {
                        var candidate = try self.extendJoinRow(row, right, rightAlias, rightRow.values, joinIndex + 2, outer);
                        const passes = self.joinOnPasses(candidate, join.onExpr.?, parameters) catch |err| {
                            freeJoinRow(self.allocator, &candidate);
                            return err;
                        };
                        if (!passes) {
                            freeJoinRow(self.allocator, &candidate);
                            continue;
                        }
                        matched = true;
                        rightMatched[rightRowIndex] = true;
                        try next.append(self.allocator, candidate);
                        continue;
                    }
                    if (!try chainPairMatches(row.segments, right, rightAlias, rightRow.values, join, merge)) continue;
                    matched = true;
                    rightMatched[rightRowIndex] = true;
                    try next.append(self.allocator, try self.extendJoinRow(row, right, rightAlias, rightRow.values, joinIndex + 2, outer));
                }
                if ((join.kind == .left or join.kind == .full) and !matched) {
                    try next.append(self.allocator, try self.extendJoinRow(row, right, rightAlias, slabs.items[joinIndex + 1], joinIndex + 2, outer));
                }
            }
            if (join.kind == .right or join.kind == .full) {
                for (right.rows.items, 0..) |rightRow, rightRowIndex| if (!rightMatched[rightRowIndex]) {
                    try next.append(self.allocator, try self.nullExtendJoinRow(tables.items, aliases.items, slabs.items, right, rightAlias, rightRow.values, joinIndex + 2, outer));
                };
            }
            freeJoinRows(self.allocator, &current);
            current = next;
        }
        var pairs = std.ArrayList(JoinRow).empty;
        defer pairs.deinit(self.allocator);
        for (current.items) |row| if (try self.joinRowPasses(row, value.condition, parameters)) try pairs.append(self.allocator, row);
        if (value.groupByExprs.len != 0 and (value.groupByExprs.len > 1 or value.groupByExprs[0] != .identifier)) {
            return try self.selectJoinGroupedByExprsFromPairs(pairs.items, value, parameters, outer);
        }
        if (value.groupBy) |groupName| {
            var groupedRows = std.ArrayList([]Value).empty;
            errdefer self.freeJoinResultRows(&groupedRows);
            var groupedColumns = std.ArrayList([]const u8).empty;
            defer groupedColumns.deinit(self.allocator);
            const sortGrouped = try self.collectJoinGrouped(pairs.items, mergedGroups.items, tables.items, aliases.items, value, groupName, parameters, &groupedRows, &groupedColumns);
            if (sortGrouped) try self.sortJoinRows(&groupedRows, groupedColumns.items, value.projections, value.orders);
            try self.paginateJoinRows(&groupedRows, value.limit, value.offset);
            return .{ .allocator = self.allocator, .columns = try self.ownedColumns(groupedColumns.items), .rows = try groupedRows.toOwnedSlice(self.allocator) };
        }
        var anyAgg = false;
        for (value.projections) |projection| {
            if (projection.expr == .function and functions.classify(projection.expr.function.name, functions.argCount(projection.expr.function)) == .aggregate) {
                anyAgg = true;
                break;
            }
        }
        if (anyAgg) {
            var aggRows = std.ArrayList([]Value).empty;
            errdefer self.freeJoinResultRows(&aggRows);
            var aggColumns = std.ArrayList([]const u8).empty;
            defer aggColumns.deinit(self.allocator);
            try self.collectJoinAggregate(pairs.items, value, parameters, &aggRows, &aggColumns);
            try self.sortJoinRows(&aggRows, aggColumns.items, value.projections, value.orders);
            try self.paginateJoinRows(&aggRows, value.limit, value.offset);
            return .{ .allocator = self.allocator, .columns = try self.ownedColumns(aggColumns.items), .rows = try aggRows.toOwnedSlice(self.allocator) };
        }
        var columns = std.ArrayList([]const u8).empty;
        defer columns.deinit(self.allocator);
        for (value.projections) |projection| {
            if (projection.expr == .wildcard) {
                for (tables.items, 0..) |segTable, segIdx| {
                    for (segTable.columns, 0..) |column, colIdx| {
                        if (segIdx != 0 and merges.items[segIdx - 1].droppedRight[colIdx]) continue;
                        try columns.append(self.allocator, column.name);
                    }
                }
            } else if (projection.expr == .identifier) {
                const name = projection.expr.identifier;
                const dot = std.mem.lastIndexOfScalar(u8, name, '.');
                const columnName = if (dot) |position| name[position + 1 ..] else name;
                try columns.append(self.allocator, projection.alias orelse columnName);
            } else if (projection.expr == .function) {
                try columns.append(self.allocator, projection.alias orelse projection.expr.function.name);
            } else if (projection.expr == .window) {
                try columns.append(self.allocator, projection.alias orelse projection.expr.window.funcName);
            } else {
                try columns.append(self.allocator, projection.alias orelse "?column?");
            }
        }
        var rows = std.ArrayList([]Value).empty;
        errdefer self.freeJoinResultRows(&rows);
        var pairOrder: ?[]usize = null;
        defer if (pairOrder) |indices| self.allocator.free(indices);
        var hasWindow = false;
        for (value.projections) |projection| {
            if (projection.expr == .window) {
                hasWindow = true;
                break;
            }
        }
        var windowCols: ?[]?[]Value = null;
        defer if (windowCols) |wCols| {
            for (wCols) |cOpt| {
                if (cOpt) |cSlice| {
                    for (cSlice) |item| self.freeConcatText(item);
                    self.allocator.free(cSlice);
                }
            }
            self.allocator.free(wCols);
        };
        if (hasWindow) {
            const dummyValues = try self.allocator.alloc(Value, pairs.items.len);
            defer self.allocator.free(dummyValues);
            const fakeRows = try self.allocator.alloc([]const Value, pairs.items.len);
            defer self.allocator.free(fakeRows);
            for (0..pairs.items.len) |i| {
                dummyValues[i] = .{ .integer = @intCast(i) };
                fakeRows[i] = dummyValues[i .. i + 1];
            }
            const JoinEvalHelper = struct {
                conn: *Connection,
                pairs: []const JoinRow,
                groups: []const MergedGroup,
                params: []const Value,

                fn evalExpr(ctxPtr: *const anyopaque, expr: ast.Expr, rowSlice: []const Value) anyerror!Value {
                    const selfCtx: *const @This() = @ptrCast(@alignCast(ctxPtr));
                    const rowIndex: usize = @intCast(rowSlice[0].integer);
                    const joinRow = selfCtx.pairs[rowIndex];
                    if (expr == .identifier) {
                        const parts = splitQualifier(expr.identifier);
                        if (parts.qualifier.len == 0 and findMergedGroup(selfCtx.groups, parts.column) != null) {
                            return joinRowField(joinRow, selfCtx.groups, "", parts.column);
                        }
                    }
                    return selfCtx.conn.evalJoinRowExpr(joinRow, expr, selfCtx.params);
                }
            };
            const helper = JoinEvalHelper{
                .conn = self,
                .pairs = pairs.items,
                .groups = mergedGroups.items,
                .params = parameters,
            };
            const winCtx = functions.window.WindowContext{
                .allocator = self.allocator,
                .rows = fakeRows,
                .evalFn = JoinEvalHelper.evalExpr,
                .evalCtx = &helper,
            };
            const wCols = try self.allocator.alloc(?[]Value, value.projections.len);
            @memset(wCols, null);
            windowCols = wCols;
            for (value.projections, 0..) |projection, pIdx| {
                if (projection.expr == .window) {
                    wCols[pIdx] = try functions.window.evaluateWindowFunction(self.allocator, projection.expr, winCtx);
                }
            }
        }
        if (value.orders.len != 0) {
            var allInOutput = true;
            for (value.orders) |keyOrder| {
                if (resolveSortOutputIndex(columns.items, value.projections, keyOrder.column) == null) {
                    allInOutput = false;
                    break;
                }
            }
            if (!allInOutput) {
                // SQLite rejects SELECT DISTINCT ... ORDER BY col when col is
                // not in the result set: "ORDER BY term does not match any
                // column in the result set". Mirror that error exactly.
                if (value.distinct) return error.InvalidSql;
                const indices = try self.allocator.alloc(usize, pairs.items.len);
                errdefer self.allocator.free(indices);
                for (indices, 0..) |*slot, position| slot.* = position;
                var i: usize = 0;
                while (i < indices.len) : (i += 1) {
                    var j = i + 1;
                    while (j < indices.len) : (j += 1) {
                        // Multi-key compare over pre-projection pairs, using
                        // the same first-non-equal-key plus per-key DESC
                        // inversion as compareRowsByKeys. joinRowField
                        // resolves qualifiers against the joined tables (with
                        // ambiguity detection) and borrows values, so no
                        // per-comparison allocation occurs.
                        var swap = false;
                        for (value.orders) |ord| {
                            const orderParts = splitQualifier(ord.column);
                            const first = try joinRowField(pairs.items[indices[i]], mergedGroups.items, orderParts.qualifier, orderParts.column);
                            const second = try joinRowField(pairs.items[indices[j]], mergedGroups.items, orderParts.qualifier, orderParts.column);
                            const resolved = compareBridge.compareKey(first, second, ord.descending, ord.nullsFirst, .binary);
                            if (resolved == .eq) continue;
                            swap = resolved == .gt;
                            break;
                        }
                        if (swap) std.mem.swap(usize, &indices[i], &indices[j]);
                    }
                }
                pairOrder = indices;
            }
        }
        if (pairOrder) |indices| {
            for (indices) |pairIndex| try self.appendJoinRow(&rows, value.projections, pairs.items[pairIndex], tables.items, merges.items, mergedGroups.items, parameters, windowCols, pairIndex);
        } else {
            for (pairs.items, 0..) |pair, pairIndex| try self.appendJoinRow(&rows, value.projections, pair, tables.items, merges.items, mergedGroups.items, parameters, windowCols, pairIndex);
            if (value.distinct) {
                var index: usize = 0;
                while (index < rows.items.len) {
                    var duplicateIndex = index + 1;
                    while (duplicateIndex < rows.items.len) {
                        if (rowsEqual(rows.items[index], rows.items[duplicateIndex])) {
                            const duplicate = rows.orderedRemove(duplicateIndex);
                            for (duplicate) |item| self.freeConcatText(item);
                            self.allocator.free(duplicate);
                        } else duplicateIndex += 1;
                    }
                    index += 1;
                }
            }
            try self.sortJoinRows(&rows, columns.items, value.projections, value.orders);
        }
        try self.paginateJoinRows(&rows, value.limit, value.offset);
        return .{ .allocator = self.allocator, .columns = try self.ownedColumns(columns.items), .rows = try rows.toOwnedSlice(self.allocator) };
    }

    fn appendJoinRow(self: *Connection, rows: *std.ArrayList([]Value), projections: []const ast.Projection, row: JoinRow, tables: []const *const Table, merges: []const ChainMerge, groups: []const MergedGroup, parameters: []const Value, windowCols: ?[]const ?[]Value, pairIndex: usize) !void {
        var width: usize = 0;
        for (projections) |projection| {
            if (projection.expr == .wildcard) {
                for (tables, 0..) |segTable, segIdx| {
                    for (segTable.columns, 0..) |_, colIdx| {
                        if (segIdx != 0 and merges[segIdx - 1].droppedRight[colIdx]) continue;
                        width += 1;
                    }
                }
            } else width += 1;
        }
        const output = try self.allocator.alloc(Value, width);
        var outputIndex: usize = 0;
        errdefer {
            for (output[0..outputIndex]) |item| self.freeConcatText(item);
            self.allocator.free(output);
        }
        for (projections, 0..) |projection, pIdx| {
            if (projection.expr == .wildcard) {
                for (row.segments, 0..) |seg, segIdx| {
                    for (seg.values, 0..) |item, colIdx| {
                        if (segIdx != 0 and merges[segIdx - 1].droppedRight[colIdx]) continue;
                        output[outputIndex] = try self.copyValue(item);
                        outputIndex += 1;
                    }
                }
            } else if (projection.expr == .window) {
                if (windowCols) |wCols| {
                    if (wCols[pIdx]) |colSlice| {
                        output[outputIndex] = colSlice[pairIndex];
                        colSlice[pairIndex] = .null;
                        outputIndex += 1;
                        continue;
                    }
                }
                return error.Unsupported;
            } else if (projection.expr == .identifier) {
                const parts = splitQualifier(projection.expr.identifier);
                if (parts.qualifier.len == 0) {
                    if (findMergedGroup(groups, parts.column)) |groupIndex| {
                        var merged: Value = .null;
                        for (groups[groupIndex].members.items) |member| {
                            const candidate = row.segments[member.seg].values[member.col];
                            if (merged == .null and candidate != .null) merged = try self.copyValue(candidate);
                        }
                        output[outputIndex] = merged;
                        outputIndex += 1;
                        continue;
                    }
                }
                const raw = try self.evalJoinRowExpr(row, projection.expr, parameters);
                output[outputIndex] = try self.copyValue(raw);
                outputIndex += 1;
            } else {
                const raw = try self.evalJoinRowExpr(row, projection.expr, parameters);
                output[outputIndex] = switch (projection.expr) {
                    .binary, .unary, .function => raw,
                    else => try self.copyValue(raw),
                };
                outputIndex += 1;
            }
        }
        try rows.append(self.allocator, output);
    }

    fn collectJoinAggregate(self: *Connection, pairs: []const JoinRow, value: anytype, parameters: []const Value, rows: *std.ArrayList([]Value), columns: *std.ArrayList([]const u8)) !void {
        var aggStates = try self.allocator.alloc(?functions.aggregate.AggState, value.projections.len);
        defer self.allocator.free(aggStates);
        for (value.projections, 0..) |projection, index| {
            if (projection.expr == .function) {
                if (functions.classify(projection.expr.function.name, functions.argCount(projection.expr.function)) == .aggregate) {
                    const kind = functions.aggregate.AggKind.fromName(projection.expr.function.name).?;
                    const sep = try self.aggSeparator(kind, projection.expr.function, parameters);
                    aggStates[index] = functions.aggregate.AggState.init(self.allocator, kind, sep);
                    try columns.append(self.allocator, projection.alias orelse projection.expr.function.name);
                    continue;
                }
            }
            aggStates[index] = null;
            switch (projection.expr) {
                .identifier => try columns.append(self.allocator, projection.alias orelse projection.expr.identifier),
                else => try columns.append(self.allocator, projection.alias orelse "?column?"),
            }
        }
        defer {
            for (aggStates) |*state| {
                if (state.*) |*agg| agg.deinit();
            }
        }
        var firstPair: ?JoinRow = null;
        for (pairs) |pair| {
            if (firstPair == null) firstPair = pair;
            for (value.projections, 0..) |projection, index| {
                if (aggStates[index]) |*agg| {
                    if (!try self.filterKeepsJoinRow(pair, projection.expr.function.filter, parameters)) continue;
                    if (projection.expr.function.argument.* == .wildcard) {
                        agg.stepWildcard();
                    } else {
                        const item = try self.evalJoinRowExpr(pair, projection.expr.function.argument.*, parameters);
                        try agg.step(item, projection.expr.function.distinct);
                        const kind = functions.aggregate.AggKind.fromName(projection.expr.function.name).?;
                        if (kind == .jsonGroupObject) {
                            if (projection.expr.function.argument2) |a2| {
                                const valItem = try self.evalJoinRowExpr(pair, a2.*, parameters);
                                try agg.step(valItem, false);
                            }
                        }
                    }
                }
            }
        }
        const aggregateRow = try self.allocator.alloc(Value, value.projections.len);
        var done: usize = 0;
        errdefer {
            for (aggregateRow[0..done]) |item| self.freeConcatText(item);
            self.allocator.free(aggregateRow);
        }
        for (value.projections, 0..) |projection, index| {
            done = index;
            if (aggStates[index]) |*agg| {
                aggregateRow[index] = try agg.result();
            } else if (firstPair) |pair| {
                aggregateRow[index] = try self.materializeJoinRowExpr(pair, projection.expr, parameters);
            } else {
                aggregateRow[index] = .null;
            }
            done = index + 1;
        }
        try rows.append(self.allocator, aggregateRow);
    }

    fn collectJoinGrouped(self: *Connection, pairs: []const JoinRow, groups: []const MergedGroup, tables: []const *const Table, aliases: []const ?[]const u8, value: anytype, groupName: []const u8, parameters: []const Value, rows: *std.ArrayList([]Value), columns: *std.ArrayList([]const u8)) !bool {
        const groupParts = splitQualifier(groupName);
        const keyName = groupParts.column;
        const loc = try resolveJoinKey(tables, aliases, groups, groupParts.qualifier, keyName);
        const Group = struct { key: Value, rows: std.ArrayList(usize) };
        var grouped = std.ArrayList(Group).empty;
        defer {
            for (grouped.items) |*group| {
                self.freeConcatText(group.key);
                group.rows.deinit(self.allocator);
            }
            grouped.deinit(self.allocator);
        }
        for (pairs, 0..) |pair, pairIndex| {
            const key = try self.joinKeyValue(pair, groups, groupParts, loc);
            var found: ?usize = null;
            for (grouped.items, 0..) |group, position| if (sameValue(group.key, key)) {
                found = position;
                break;
            };
            if (found) |position| {
                self.freeConcatText(key);
                try grouped.items[position].rows.append(self.allocator, pairIndex);
            } else {
                try grouped.append(self.allocator, .{ .key = key, .rows = .empty });
                try grouped.items[grouped.items.len - 1].rows.append(self.allocator, pairIndex);
            }
        }
        for (value.projections) |projection| switch (projection.expr) {
            .identifier => |name| try columns.append(self.allocator, projection.alias orelse splitQualifier(name).column),
            .function => try columns.append(self.allocator, projection.alias orelse projection.expr.function.name),
            else => return error.Unsupported,
        };
        var sortAfter = false;
        if (value.orders.len != 0) {
            sortAfter = true;
            for (value.orders) |keyOrder| {
                if (resolveSortOutputIndex(columns.items, value.projections, keyOrder.column) == null) {
                    sortAfter = false;
                    break;
                }
            }
            if (!sortAfter) {
                if (value.orders.len != 1) return error.Unsupported;
                const ord = value.orders[0];
                if (!keyQualifierOk(splitQualifier(ord.column), keyName, tables, aliases, loc, groups)) return error.Unsupported;
                var gi: usize = 0;
                while (gi < grouped.items.len) : (gi += 1) {
                    var gj = gi + 1;
                    while (gj < grouped.items.len) : (gj += 1) {
                        const placed = compareBridge.compareKey(grouped.items[gi].key, grouped.items[gj].key, ord.descending, ord.nullsFirst, .binary);
                        if (placed == .gt)
                            std.mem.swap(Group, &grouped.items[gi], &grouped.items[gj]);
                    }
                }
            }
        }
        for (grouped.items) |group| {
            if (value.having) |arms| {
                var total = false;
                var groupOk = true;
                var started = false;
                for (arms) |having| {
                    const leftValue: Value = switch (having.left) {
                        .identifier => |name| blk: {
                            if (!keyQualifierOk(splitQualifier(name), keyName, tables, aliases, loc, groups)) return error.Unsupported;
                            break :blk try self.copyValue(group.key);
                        },
                        .function => |function| blk: {
                            if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                                const kind = functions.aggregate.AggKind.fromName(function.name).?;
                                const sep = try self.aggSeparator(kind, function, parameters);
                                var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
                                defer agg.deinit();
                                for (group.rows.items) |pairIndex| {
                                    const pair = pairs[pairIndex];
                                    if (!try self.filterKeepsJoinRow(pair, function.filter, parameters)) continue;
                                    if (function.argument.* == .wildcard) {
                                        agg.stepWildcard();
                                    } else {
                                        const item = try self.evalJoinRowExpr(pair, function.argument.*, parameters);
                                        try agg.step(item, function.distinct);
                                        if (function.argument2 != null and kind == .jsonGroupObject) {
                                            const valItem = try self.evalJoinRowExpr(pair, function.argument2.?.*, parameters);
                                            try agg.step(valItem, false);
                                        }
                                    }
                                }
                                break :blk try agg.result();
                            }
                            return error.Unsupported;
                        },
                        else => return error.Unsupported,
                    };
                    defer self.freeConcatText(leftValue);
                    var itemResult: bool = undefined;
                    if (having.op == .isTrue or having.op == .isNotTrue or having.op == .isFalse or having.op == .isNotFalse) {
                        itemResult = havingCompare(leftValue, having.op, .null);
                    } else {
                        const rightValue = try self.resolve(having.right, parameters);
                        const rightOwned = evalOwnsResult(having.right);
                        defer if (rightOwned) self.freeConcatText(rightValue);
                        itemResult = havingCompare(leftValue, having.op, rightValue);
                    }
                    if (!started) {
                        groupOk = itemResult;
                        started = true;
                    } else if (having.joinOr) {
                        total = total or groupOk;
                        groupOk = itemResult;
                    } else {
                        groupOk = groupOk and itemResult;
                    }
                }
                if (!(total or groupOk)) continue;
            }
            const output = try self.allocator.alloc(Value, value.projections.len);
            var done: usize = 0;
            errdefer {
                for (output[0..done]) |item| self.freeConcatText(item);
                self.allocator.free(output);
            }
            for (value.projections, 0..) |projection, outputIndex| {
                done = outputIndex;
                switch (projection.expr) {
                    .identifier => {
                        if (!keyQualifierOk(splitQualifier(projection.expr.identifier), keyName, tables, aliases, loc, groups)) return error.Unsupported;
                        output[outputIndex] = try self.copyValue(group.key);
                    },
                    .function => |function| {
                        if (functions.classify(function.name, functions.argCount(function)) == .aggregate) {
                            const kind = functions.aggregate.AggKind.fromName(function.name).?;
                            const sep = try self.aggSeparator(kind, function, parameters);
                            var agg = functions.aggregate.AggState.init(self.allocator, kind, sep);
                            defer agg.deinit();
                            for (group.rows.items) |pairIndex| {
                                const pair = pairs[pairIndex];
                                if (!try self.filterKeepsJoinRow(pair, function.filter, parameters)) continue;
                                if (function.argument.* == .wildcard) {
                                    agg.stepWildcard();
                                } else {
                                    const item = try self.evalJoinRowExpr(pair, function.argument.*, parameters);
                                    try agg.step(item, function.distinct);
                                    if (function.argument2 != null and kind == .jsonGroupObject) {
                                        const valItem = try self.evalJoinRowExpr(pair, function.argument2.?.*, parameters);
                                        try agg.step(valItem, false);
                                    }
                                }
                            }
                            output[outputIndex] = try agg.result();
                        } else {
                            return error.Unsupported;
                        }
                    },
                    else => return error.Unsupported,
                }
                done = outputIndex + 1;
            }
            try rows.append(self.allocator, output);
        }
        return sortAfter;
    }

    fn updateFrom(self: *Connection, value: anytype, parameters: []const Value) anyerror!Result {
        if (self.cteActive(value.table)) return error.InvalidSql;
        const resolved = self.resolveTableName(value.table) orelse return error.UnknownTable;
        const store = self.storeFor(resolved.ref);
        const tbl = resolved.table;
        for (value.columns) |name| {
            const index = try columnIndex(tbl, name);
            if (tbl.columns[index].generatedExpr != null) return error.ConstraintViolation;
        }
        const resolvedSource = if (value.from.?.tableSchema.len != 0)
            self.findTableQualified(value.from.?.tableSchema, splitSchemaName(value.from.?.table).object) orelse return error.UnknownTable
        else
            self.resolveTableName(value.from.?.table) orelse return error.UnknownTable;
        const source = resolvedSource.table;
        const sourceSpec = value.from.?;
        const hasPair = sourceSpec.leftColumn.len != 0 and sourceSpec.rightColumn.len != 0;
        const leftTable = if (sourceSpec.leftTable.len == 0) tbl else if (std.ascii.eqlIgnoreCase(sourceSpec.leftTable, tbl.name)) tbl else source;
        const rightTable = if (sourceSpec.rightTable.len == 0) tbl else if (std.ascii.eqlIgnoreCase(sourceSpec.rightTable, tbl.name)) tbl else source;
        const leftColumn: usize = if (hasPair) try columnIndex(leftTable, sourceSpec.leftColumn) else 0;
        const rightColumn: usize = if (hasPair) try columnIndex(rightTable, sourceSpec.rightColumn) else 0;
        var changes: usize = 0;
        var affectedRows = std.ArrayList([]const Value).empty;
        defer affectedRows.deinit(self.allocator);
        for (tbl.rows.items, 0..) |*row, rowIndex| {
            for (source.rows.items) |sourceRow| {
                if (hasPair) {
                    const leftValue = if (leftTable == tbl) row.values[leftColumn] else sourceRow.values[leftColumn];
                    const rightValue = if (rightTable == tbl) row.values[rightColumn] else sourceRow.values[rightColumn];
                    if (!compare(leftValue, .equal, rightValue)) continue;
                }
                if (value.condition) |conds| {
                    const sourceOuter = OuterRow{ .table = source, .alias = null, .values = sourceRow.values, .prev = null };
                    if (!try self.matchesContext(tbl, row.values, conds, parameters, &sourceOuter)) continue;
                }
                const candidate = try self.allocator.alloc(Value, row.values.len);
                defer {
                    for (value.columns, value.values) |name, expression| {
                        if (expression != .binary and expression != .unary) continue;
                        const index = columnIndex(tbl, name) catch continue;
                        self.freeConcatText(candidate[index]);
                    }
                    for (tbl.columns, 0..) |column, index| {
                        if (column.generatedExpr != null and !sameValue(candidate[index], row.values[index])) {
                            exprEvaluator.freeValue(self.allocator, candidate[index]);
                        }
                    }
                    self.allocator.free(candidate);
                }
                @memcpy(candidate, row.values);
                for (value.columns, value.values) |name, expression| {
                    const index = try columnIndex(tbl, name);
                    var newValue = if (expression == .identifier and std.mem.indexOfScalar(u8, expression.identifier, '.') != null) blk: {
                        const dot = std.mem.indexOfScalar(u8, expression.identifier, '.').?;
                        const qualifier = expression.identifier[0..dot];
                        const columnName = expression.identifier[dot + 1 ..];
                        if (std.ascii.eqlIgnoreCase(qualifier, source.name)) break :blk sourceRow.values[try columnIndex(source, columnName)];
                        break :blk try self.resolve(expression, parameters);
                    } else try self.resolve(expression, parameters);
                    if (tbl.strict) {
                        const oldTemp = newValue;
                        newValue = try Schema.coerceStrict(self.allocator, tbl.columns[index].typeName, newValue);
                        self.freeSupersededStrictTemp(expression, oldTemp, newValue);
                    }
                    candidate[index] = newValue;
                }
                try self.recomputeGeneratedColumns(tbl, candidate, false);
                try self.fireTriggers(store, tbl, .before, .update, candidate, row.values, value.columns);
                store.validateUpdate(tbl, rowIndex, candidate) catch |err| {
                    if (err != error.ConstraintViolation) return err;
                    switch (effectiveConflict(value.conflict, store.lastConstraintConflict)) {
                        .ignore => continue,
                        else => return err,
                    }
                };
                fkActions.applyUpdateActions(self.allocator, store, tbl.name, row.values, candidate) catch |err| {
                    if (err != error.ConstraintViolation) return err;
                    switch (effectiveConflict(value.conflict, store.lastConstraintConflict)) {
                        .ignore => continue,
                        else => return err,
                    }
                };
                const oldSnapshot = try self.allocator.alloc(Value, row.values.len);
                defer {
                    for (oldSnapshot) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                    self.allocator.free(oldSnapshot);
                }
                for (row.values, 0..) |item, snapshotIndex| oldSnapshot[snapshotIndex] = try self.copyValue(item);
                for (value.columns, 0..) |name, updateIndex| {
                    const targetIndex = try columnIndex(tbl, name);
                    const newValue = candidate[targetIndex];
                    // Duplicate before freeing: newValue may borrow the storage
                    // being replaced (e.g. SET label = label).
                    const ownedCopy: Value = switch (newValue) {
                        .text => |text| .{ .text = try self.allocator.dupe(u8, text) },
                        .blob => |blob| .{ .blob = try self.allocator.dupe(u8, blob) },
                        else => newValue,
                    };
                    if (row.values[targetIndex] == .text) self.allocator.free(row.values[targetIndex].text);
                    if (row.values[targetIndex] == .blob) self.allocator.free(row.values[targetIndex].blob);
                    row.values[targetIndex] = ownedCopy;
                    _ = updateIndex;
                }
                try self.recomputeGeneratedColumns(tbl, row.values, true);
                if (Schema.rowidAliasColumn(tbl)) |alias| {
                    if (row.values[alias] == .integer) row.rowid = @bitCast(row.values[alias].integer);
                }
                try self.fireTriggers(store, tbl, .after, .update, candidate, oldSnapshot, value.columns);
                changes += 1;
                try affectedRows.append(self.allocator, row.values);
                break;
            }
        }
        if (value.returning.len > 0) return self.evaluateReturning(tbl, value.returning, affectedRows.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = changes };
    }

    fn update(self: *Connection, value: anytype, parameters: []const Value) !Result {
        if (value.from != null) {
            if (self.resolveTableName(value.table) == null and self.resolveViewName(value.table) != null) return error.Unsupported;
            return self.updateFrom(value, parameters);
        }
        if (self.cteActive(value.table)) return error.InvalidSql;
        const resolved = self.resolveTableName(value.table) orelse {
            const resolvedView = self.resolveViewName(value.table) orelse return error.UnknownTable;
            return self.updateView(self.storeFor(resolvedView.ref), resolvedView.ref, resolvedView.view, value, parameters);
        };
        const store = self.storeFor(resolved.ref);
        const tbl = resolved.table;
        try validateReturningColumns(tbl, value.returning);
        for (value.columns) |name| {
            const index = try columnIndex(tbl, name);
            if (tbl.columns[index].generatedExpr != null) return error.ConstraintViolation;
        }
        var affectedRows = std.ArrayList([]const Value).empty;
        defer affectedRows.deinit(self.allocator);
        // Select target rows before any row changes. A WHERE subquery can read
        // the same table (a job claim uses `WHERE id = (SELECT id ... ORDER BY
        // ... LIMIT 1)`); re-running it after an earlier row changed would pick
        // and change more rows. A set of rowids keeps the main pass linear.
        var targets: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer targets.deinit(self.allocator);
        for (tbl.rows.items) |row| {
            if (try self.matches(tbl, row.values, value.condition, parameters)) try targets.put(self.allocator, row.rowid, {});
        }
        var changes: usize = 0;
        var rowIndex: usize = 0;
        update_rows: while (rowIndex < tbl.rows.items.len) {
            if (!targets.contains(tbl.rows.items[rowIndex].rowid)) {
                rowIndex += 1;
                continue;
            }
            var currentIndex = rowIndex;
            rowIndex += 1;
            var row = &tbl.rows.items[currentIndex];
            const candidate = try self.allocator.alloc(Value, row.values.len);
            defer {
                for (value.columns, value.values) |name, expr| {
                    if (expr != .binary and expr != .unary) continue;
                    const index = columnIndex(tbl, name) catch continue;
                    self.freeConcatText(candidate[index]);
                }
                for (tbl.columns, 0..) |column, index| {
                    if (column.generatedExpr != null and !sameValue(candidate[index], row.values[index])) {
                        exprEvaluator.freeValue(self.allocator, candidate[index]);
                    }
                }
                self.allocator.free(candidate);
            }
            @memcpy(candidate, row.values);
            for (value.columns, value.values) |name, expr| {
                const index = try columnIndex(tbl, name);
                var newValue = try self.eval(tbl, row.values, expr, parameters);
                if (newValue == .null and tbl.columns[index].notNull) {
                    if (effectiveConflict(value.conflict, tbl.columns[index].conflict) == .ignore) continue :update_rows;
                    return error.ConstraintViolation;
                }
                if (tbl.strict) {
                    const oldTemp = newValue;
                    newValue = Schema.coerceStrict(self.allocator, tbl.columns[index].typeName, newValue) catch |err| {
                        if (evalOwnsResult(expr)) self.freeConcatText(oldTemp);
                        if (err == error.ConstraintViolation and effectiveConflict(value.conflict, tbl.columns[index].conflict) == .ignore) continue :update_rows;
                        return err;
                    };
                    self.freeSupersededStrictTemp(expr, oldTemp, newValue);
                }
                candidate[index] = newValue;
            }
            try self.recomputeGeneratedColumns(tbl, candidate, false);
            try self.fireTriggers(store, tbl, .before, .update, candidate, row.values, value.columns);
            store.validateUpdate(tbl, currentIndex, candidate) catch |err| {
                if (err != error.ConstraintViolation) return err;
                switch (effectiveConflict(value.conflict, store.lastConstraintConflict)) {
                    .ignore => continue :update_rows,
                    .replace => {
                        while (try conflicts.conflictRow(self.allocator, store, tbl, candidate, currentIndex)) |bad| {
                            try self.deleteRowAt(store, tbl, bad);
                            if (bad < currentIndex) {
                                currentIndex -= 1;
                                rowIndex -= 1;
                                if (currentIndex >= tbl.rows.items.len) continue :update_rows;
                                row = &tbl.rows.items[currentIndex];
                            }
                        }
                        try store.validateUpdate(tbl, currentIndex, candidate);
                    },
                    else => return err,
                }
            };
            fkActions.applyUpdateActions(self.allocator, store, tbl.name, row.values, candidate) catch |err| {
                if (err != error.ConstraintViolation) return err;
                switch (effectiveConflict(value.conflict, store.lastConstraintConflict)) {
                    .ignore => continue :update_rows,
                    else => return err,
                }
            };
            const oldSnapshot = try self.allocator.alloc(Value, row.values.len);
            defer {
                for (oldSnapshot) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                self.allocator.free(oldSnapshot);
            }
            for (row.values, 0..) |item, snapshotIndex| oldSnapshot[snapshotIndex] = try self.copyValue(item);
            for (value.columns, value.values) |name, expr| {
                const index = try columnIndex(tbl, name);
                var newValue = try self.eval(tbl, row.values, expr, parameters);
                // Tracks eval-produced ownership: complex expressions yield
                // fresh text/blobs that must be freed; plain references borrow.
                var ownedResult = expr == .binary or expr == .unary or expr == .function or expr == .caseExpr;
                if (newValue == .null and candidate[index] != .null) {
                    newValue = candidate[index];
                    ownedResult = false;
                }
                if (tbl.strict) {
                    const oldTemp = newValue;
                    newValue = try Schema.coerceStrict(self.allocator, tbl.columns[index].typeName, newValue);
                    self.freeSupersededStrictTemp(expr, oldTemp, newValue);
                    // A fresh rendering is owned even when the temp was
                    // borrowed, so the duplicate-then-free below releases it.
                    const fresh = switch (newValue) {
                        .text => |t| oldTemp != .text or oldTemp.text.ptr != t.ptr,
                        .blob => |b| oldTemp != .blob or oldTemp.blob.ptr != b.ptr,
                        else => false,
                    };
                    ownedResult = ownedResult or fresh;
                }
                // Duplicate before freeing: newValue may borrow the storage
                // being replaced (e.g. SET label = label).
                const ownedCopy: Value = switch (newValue) {
                    .text => |v| .{ .text = try self.allocator.dupe(u8, v) },
                    .blob => |v| .{ .blob = try self.allocator.dupe(u8, v) },
                    else => newValue,
                };
                if (row.values[index] == .text) self.allocator.free(row.values[index].text);
                if (row.values[index] == .blob) self.allocator.free(row.values[index].blob);
                row.values[index] = ownedCopy;
                // Free eval-owned text only when it cannot alias live storage
                // (CASE branches may pass a borrowed column through).
                if (ownedResult and !valueBorrowsFrom(newValue, &.{ row.values, candidate })) self.freeConcatText(newValue);
            }
            try self.recomputeGeneratedColumns(tbl, row.values, true);
            // Keep the stored rowid in step when the alias column changes.
            if (Schema.rowidAliasColumn(tbl)) |alias| {
                if (row.values[alias] == .integer) row.rowid = @bitCast(row.values[alias].integer);
            }
            changes += 1;
            try affectedRows.append(self.allocator, row.values);
            try self.fireTriggers(store, tbl, .after, .update, candidate, oldSnapshot, value.columns);
        }
        if (value.returning.len > 0) return self.evaluateReturning(tbl, value.returning, affectedRows.items, parameters);
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = changes };
    }

    fn sameValue(left: Value, right: Value) bool {
        return compareBridge.sameValue(left, right);
    }

    fn delete(self: *Connection, value: anytype, parameters: []const Value) !Result {
        if (self.cteActive(value.table)) return error.InvalidSql;
        const resolved = self.resolveTableName(value.table) orelse {
            const resolvedView = self.resolveViewName(value.table) orelse return error.UnknownTable;
            return self.deleteView(self.storeFor(resolvedView.ref), resolvedView.ref, resolvedView.view, value, parameters);
        };
        const store = self.storeFor(resolved.ref);
        const tbl = resolved.table;
        try validateReturningColumns(tbl, value.returning);
        var affectedRows = std.ArrayList([]Value).empty;
        defer {
            for (affectedRows.items) |r| {
                for (r) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
                self.allocator.free(r);
            }
            affectedRows.deinit(self.allocator);
        }
        // Select targets before deleting any row, for the same reason as
        // UPDATE: a subquery in WHERE must see the pre-statement table.
        var targets: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer targets.deinit(self.allocator);
        for (tbl.rows.items) |row| {
            if (try self.matches(tbl, row.values, value.condition, parameters)) try targets.put(self.allocator, row.rowid, {});
        }
        var changes: usize = 0;
        var index: usize = 0;
        while (index < tbl.rows.items.len) {
            if (!targets.contains(tbl.rows.items[index].rowid)) {
                index += 1;
                continue;
            }
            try self.fireTriggers(store, tbl, .before, .delete, null, tbl.rows.items[index].values, &.{});
            try fkActions.applyDeleteActions(self.allocator, store, tbl.name, tbl.rows.items[index].values);
            const row = tbl.rows.orderedRemove(index);
            try self.fireTriggers(store, tbl, .after, .delete, null, row.values, &.{});
            if (value.returning.len > 0) {
                const cloned = try self.allocator.alloc(Value, row.values.len);
                for (row.values, 0..) |item, i| cloned[i] = try self.copyValue(item);
                try affectedRows.append(self.allocator, cloned);
            }
            for (row.values) |item| if (item == .text) self.allocator.free(item.text) else if (item == .blob) self.allocator.free(item.blob);
            self.allocator.free(row.values);
            changes += 1;
        }
        if (value.returning.len > 0) {
            const sliceOfSlices = try self.allocator.alloc([]const Value, affectedRows.items.len);
            defer self.allocator.free(sliceOfSlices);
            for (affectedRows.items, 0..) |r, i| sliceOfSlices[i] = r;
            return self.evaluateReturning(tbl, value.returning, sliceOfSlices, parameters);
        }
        return .{ .allocator = self.allocator, .columns = try self.allocator.alloc([]const u8, 0), .rows = try self.allocator.alloc([]Value, 0), .changes = changes };
    }
};

fn freshDb(path: []const u8) !*Connection {
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    return Connection.open(std.testing.allocator, path);
}

fn dropDb(db: *Connection, path: []const u8) void {
    db.close();
    std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
}

fn expectSameSortCell(a: Value, b: Value) !void {
    if (a == .null or b == .null) {
        try std.testing.expect(a == .null and b == .null);
        return;
    }
    try std.testing.expectEqual(a.order(b, .binary), .eq);
}
