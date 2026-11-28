//! Applies versioned migrations in order.
//!
//! Borrows the migration slice; history rows become engine-owned.
//! Gaps, duplicates, or edits fail; each migration commits atomically.

const std = @import("std");
const Migration = @import("migration.zig").Migration;
const Connection = @import("../connection/connection.zig").Connection;

/// Borrowed runner over a caller-owned migration slice. Owns nothing; the
/// slice and its strings must outlive every `apply`/`rollback` call.
pub const Runner = struct {
    allocator: std.mem.Allocator,
    migrations: []const Migration,

    /// Borrow the allocator (for transient sorted copies/records) and the
    /// caller-owned migration slice. Copies nothing. Never fails.
    pub fn init(allocator: std.mem.Allocator, migrations: []const Migration) Runner {
        return .{ .allocator = allocator, .migrations = migrations };
    }

    /// One applied history row. `name` is an owned dupe freed with `applied`;
    /// `hasChecksum` is false for legacy rows predating the checksum column.
    const Applied = struct {
        version: u32,
        name: []const u8,
        checksum: u64,
        hasChecksum: bool,
    };

    /// Create `_zig_migrations` if missing and add `name`/`checksum` columns
    /// to databases created by older versions. Idempotent; no rows touched.
    fn ensureHistoryTable(connection: *Connection) !void {
        var create = try connection.exec(
            "CREATE TABLE IF NOT EXISTS _zig_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT '', checksum TEXT NOT NULL DEFAULT '');",
        );
        create.deinit();
        // Upgrade databases created by older versions that only had `version`.
        var probe = try connection.exec("SELECT * FROM _zig_migrations LIMIT 0;");
        defer probe.deinit();
        var hasName = false;
        var hasChecksum = false;
        for (probe.columns) |c| {
            if (std.ascii.eqlIgnoreCase(c, "name")) hasName = true;
            if (std.ascii.eqlIgnoreCase(c, "checksum")) hasChecksum = true;
        }
        if (!hasName) {
            var alter = try connection.exec("ALTER TABLE _zig_migrations ADD COLUMN name TEXT NOT NULL DEFAULT '';");
            alter.deinit();
        }
        if (!hasChecksum) {
            var alter = try connection.exec("ALTER TABLE _zig_migrations ADD COLUMN checksum TEXT NOT NULL DEFAULT '';");
            alter.deinit();
        }
    }

    /// Load history rows ordered by version. `name` strings are owned dupes;
    /// the caller frees each plus the slice. Malformed version cells fail.
    fn loadApplied(self: Runner, connection: *Connection) ![]Applied {
        var result = try connection.exec("SELECT version, name, checksum FROM _zig_migrations ORDER BY version;");
        defer result.deinit();
        const out = try self.allocator.alloc(Applied, result.rows.len);
        errdefer self.allocator.free(out);
        for (result.rows, 0..) |row, i| {
            const version: u32 = switch (row[0]) {
                .integer => |v| @intCast(v),
                .real => |v| @intFromFloat(v),
                .null => return error.InvalidSql,
                else => return error.InvalidSql,
            };
            const name = switch (row[1]) {
                .text => |t| try self.allocator.dupe(u8, t),
                .null => try self.allocator.dupe(u8, ""),
                else => try self.allocator.dupe(u8, ""),
            };
            errdefer self.allocator.free(name);
            var checksum: u64 = 0;
            var hasChecksum = false;
            switch (row[2]) {
                .text => |t| {
                    if (t.len != 0) {
                        checksum = std.fmt.parseInt(u64, t, 16) catch 0;
                        hasChecksum = t.len != 0;
                    }
                },
                .integer => |v| {
                    checksum = @bitCast(v);
                    hasChecksum = true;
                },
                .null => {},
                else => {},
            }
            out[i] = .{ .version = version, .name = name, .checksum = checksum, .hasChecksum = hasChecksum };
        }
        return out;
    }

    /// Owned ascending copy of the defs. Fails `DuplicateMigration` on repeat
    /// versions. Caller frees the slice (structs only; strings stay borrowed).
    fn sortedMigrations(self: Runner) ![]Migration {
        const out = try self.allocator.alloc(Migration, self.migrations.len);
        errdefer self.allocator.free(out);
        @memcpy(out, self.migrations);
        std.mem.sort(Migration, out, {}, struct {
            fn lessThan(_: void, a: Migration, b: Migration) bool {
                return a.version < b.version;
            }
        }.lessThan);
        var i: usize = 1;
        while (i < out.len) : (i += 1) {
            if (out[i].version == out[i - 1].version) return error.DuplicateMigration;
        }
        return out;
    }

    fn findMigration(sorted: []const Migration, version: u32) ?Migration {
        for (sorted) |m| if (m.version == version) return m;
        return null;
    }

    fn isApplied(applied: []const Applied, version: u32) bool {
        for (applied) |a| if (a.version == version) return true;
        return false;
    }

    fn checksumText(self: Runner, sum: u64) ![]u8 {
        return std.fmt.allocPrint(self.allocator, "{x}", .{sum});
    }

    /// Record one applied migration via bound parameters (names never touch
    /// SQL text, so quoting is a non-issue). Caller owns transaction scope.
    fn recordApplied(self: Runner, connection: *Connection, version: u32, name: []const u8, sumHex: []const u8) !void {
        _ = self;
        var stmt = try connection.prepare("INSERT INTO _zig_migrations (version, name, checksum) VALUES (?, ?, ?);");
        defer stmt.finalize();
        try stmt.bind(1, version);
        try stmt.bind(2, name);
        try stmt.bind(3, sumHex);
        try stmt.step();
    }

    /// Backfill a legacy history row (pre-checksum era) via bound parameters.
    fn backfillApplied(self: Runner, connection: *Connection, version: u32, name: []const u8, sumHex: []const u8) !void {
        _ = self;
        var stmt = try connection.prepare("UPDATE _zig_migrations SET name = ?, checksum = ? WHERE version = ?;");
        defer stmt.finalize();
        try stmt.bind(1, name);
        try stmt.bind(2, sumHex);
        try stmt.bind(3, version);
        try stmt.step();
    }

    /// Delete one history row via a bound version (rollback path).
    fn deleteApplied(self: Runner, connection: *Connection, version: u32) !void {
        _ = self;
        var stmt = try connection.prepare("DELETE FROM _zig_migrations WHERE version = ?;");
        defer stmt.finalize();
        try stmt.bind(1, version);
        try stmt.step();
    }

    /// True when the script's first real keyword is VACUUM (comments and
    /// empty statements skipped, case-insensitive). VACUUM bodies must run
    /// outside a transaction; see `applyOne`.
    fn isVacuumMigration(sql: []const u8) bool {
        var i: usize = 0;
        while (i < sql.len) {
            while (i < sql.len and (sql[i] == ' ' or sql[i] == '\t' or sql[i] == '\n' or sql[i] == '\r' or sql[i] == ';')) : (i += 1) {}
            if (i >= sql.len) break;
            if (i + 1 < sql.len and sql[i] == '-' and sql[i + 1] == '-') {
                while (i < sql.len and sql[i] != '\n') : (i += 1) {}
                continue;
            }
            var j = i;
            while (j < sql.len and (std.ascii.isAlphanumeric(sql[j]) or sql[j] == '_')) : (j += 1) {}
            if (j == i) {
                i += 1;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(sql[i..j], "VACUUM")) return true;
            // Skip to the next statement boundary.
            while (j < sql.len and sql[j] != ';') : (j += 1) {}
            i = j;
        }
        return false;
    }

    /// Applies one migration plus its history row; VACUUM runs unwrapped.
    fn applyOne(self: Runner, connection: *Connection, m: Migration) !void {
        const sum = m.checksum();
        const sumText = try self.checksumText(sum);
        defer self.allocator.free(sumText);
        if (isVacuumMigration(m.upSql)) {
            // VACUUM must run outside a transaction and alone; the engine
            // rejects it inside BEGIN..COMMIT, so enforce self-containment.
            var count: usize = 0;
            var start: usize = 0;
            var idx: usize = 0;
            var quote: u8 = 0;
            while (idx < m.upSql.len) : (idx += 1) {
                const b = m.upSql[idx];
                if (quote != 0) {
                    if (b == quote) quote = 0;
                    continue;
                }
                if (b == '\'' or b == '"') {
                    quote = b;
                    continue;
                }
                if (b == ';') {
                    if (std.mem.trim(u8, m.upSql[start..idx], " \t\r\n").len != 0) count += 1;
                    start = idx + 1;
                }
            }
            if (std.mem.trim(u8, m.upSql[start..], " \t\r\n").len != 0) count += 1;
            if (count != 1) return error.InvalidSql;
            var body = try connection.exec(m.upSql);
            body.deinit();
            try self.recordApplied(connection, m.version, m.name, sumText);
            return;
        }
        const wasActive = connection.transactionActive;
        if (!wasActive) try connection.beginImmediate();
        errdefer {
            if (!wasActive) connection.rollback() catch {};
        }
        var body = try connection.exec(m.upSql);
        body.deinit();
        // History advances only after the body succeeded.
        try self.recordApplied(connection, m.version, m.name, sumText);
        if (!wasActive) try connection.commit();
    }

    /// Apply all pending migrations in order; returns the highest version.
    /// Validates history first and backfills legacy rows.
    pub fn apply(self: Runner, connection: *Connection) !u32 {
        try ensureHistoryTable(connection);
        const sorted = try self.sortedMigrations();
        defer self.allocator.free(sorted);
        const applied = try self.loadApplied(connection);
        defer {
            for (applied) |a| self.allocator.free(a.name);
            self.allocator.free(applied);
        }

        // Supplied history must explain every applied row.
        for (applied) |a| {
            const def = findMigration(sorted, a.version) orelse return error.MissingMigration;
            if (a.hasChecksum) {
                if (!std.mem.eql(u8, a.name, def.name) or a.checksum != def.checksum()) return error.ModifiedMigration;
            } else {
                // Legacy rows predate checksums: backfill after name check.
                if (a.name.len != 0 and !std.mem.eql(u8, a.name, def.name)) return error.ModifiedMigration;
                const sumText = try self.checksumText(def.checksum());
                defer self.allocator.free(sumText);
                try self.backfillApplied(connection, def.version, def.name, sumText);
            }
        }

        var maxApplied: u32 = 0;
        for (applied) |a| maxApplied = @max(maxApplied, a.version);

        if (sorted.len != 0 and maxApplied != 0) {
            // e.g. history peaks at 5 but the set starts at 7: version 6 is
            // missing — fail loudly instead of skipping.
            if (sorted[0].version > maxApplied + 1) return error.MissingMigration;
            for (sorted) |m| {
                if (m.version <= maxApplied and !isApplied(applied, m.version)) return error.MissingMigration;
            }
        }

        var top: u32 = maxApplied;
        for (sorted) |m| {
            if (isApplied(applied, m.version)) {
                top = @max(top, m.version);
                continue;
            }
            // Never apply a migration below the history peak that was not
            // previously applied (reordered set).
            if (m.version < top) return error.MissingMigration;
            try self.applyOne(connection, m);
            top = @max(top, m.version);
        }
        return top;
    }

    /// Roll back the single newest applied migration via its `downSql` and
    /// delete its history row atomically. Returns the rolled-back version.
    /// Fails `NoMigrationsApplied` when empty, `NoDownMigration` when the def
    /// has no down SQL, and `ModifiedMigration` on checksum drift.
    pub fn rollback(self: Runner, connection: *Connection) !u32 {
        try ensureHistoryTable(connection);
        const sorted = try self.sortedMigrations();
        defer self.allocator.free(sorted);
        const applied = try self.loadApplied(connection);
        defer {
            for (applied) |a| self.allocator.free(a.name);
            self.allocator.free(applied);
        }
        if (applied.len == 0) return error.NoMigrationsApplied;
        var newest = applied[0];
        for (applied[1..]) |a| {
            if (a.version > newest.version) newest = a;
        }
        const def = findMigration(sorted, newest.version) orelse return error.MissingMigration;
        if (def.downSql.len == 0) return error.NoDownMigration;
        if (def.checksum() != newest.checksum and newest.hasChecksum) return error.ModifiedMigration;

        const wasActive = connection.transactionActive;
        if (!wasActive) try connection.beginImmediate();
        errdefer {
            if (!wasActive) connection.rollback() catch {};
        }
        var body = try connection.exec(def.downSql);
        body.deinit();
        try self.deleteApplied(connection, def.version);
        if (!wasActive) try connection.commit();
        return def.version;
    }
};
