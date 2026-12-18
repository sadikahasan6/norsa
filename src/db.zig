//! A minimal Postgres (frontend v3) client for `query(sql, params)`.
//!
//! Both `ns dev` and `ns serve` answer `POST /_norsa/query` through this
//! module, so the database configured in `.env` is the one dynamic routes
//! query in production too.
//!
//! Postgres is the default engine, so the client speaks it the way a
//! deployed driver does: TLS by default (`DB_SSLMODE`), password entry with
//! SCRAM-SHA-256, and the extended query protocol, where `$n` parameters
//! travel in `Bind` messages as protocol-level values instead of being
//! pasted into the SQL text. A parameter can therefore change the values a
//! statement sees, never the statement itself. Results come back as typed
//! rows: booleans and integers become JSON-native values, everything else a
//! string. The studio's script editor runs several statements per request
//! through the simple query protocol (it has no parameters to bind); the
//! endpoint that runs SQL from the browser stays on the extended one.
//! Connections come from a small process-wide pool (`DB_POOL`, default 8),
//! so queries reuse an open connection instead of paying a fresh TCP +
//! TLS + SCRAM handshake each time; a `Session` pins one pooled connection
//! for a whole transaction. SQLite keeps its single shared connection.

const std = @import("std");
const request_body = @import("body.zig");
const sqlite_db = @import("sqlite_db.zig");
const security_headers = @import("security_headers.zig");

/// One column of a result set.
pub const PgCol = struct {
    name: []u8,
    /// Postgres type OID, used to decide how to represent the value.
    typ: u32,
};

/// One cell of a result row.
pub const PgCell = union(enum) {
    null,
    text: []u8,
    integer: i64,
    boolean: bool,
    real: f64,
};

pub const PgRow = []const PgCell;

pub const PgResult = struct {
    cols: []const PgCol,
    rows: []const PgRow,
    /// Rows a write statement changed. Postgres reports this in the statement
    /// tag this client does not parse, so only SQLite fills it in.
    changes: usize = 0,
};

/// Which engine `query(sql, params)` and the studio talk to. Postgres is the
/// default; a project points `DB_ENGINE=sqlite` (or a `DB_DATABASE` file name)
/// at a SQLite file and everything above this line stays the same.
pub const Engine = enum { postgres, sqlite };
pub var engine: Engine = .postgres;

/// Whether any `DB_*` setting pointed this process at a database (set by
/// `initSqlite`/`initAddress`). Server data blocks check it so a project
/// with no database configured seeds empty rows instead of dialing the
/// Postgres default address on every render.
pub var configured: bool = false;

/// The SQLite file in use, for the studio's info panel.
pub fn sqlitePath() []const u8 {
    return sqlite_db.databasePath();
}

/// Turns on sqlite_db's per-write clone/encode timing report
/// (`NORSA_SQLITE_TIMING`), for diagnosing SQLite write latency.
pub fn setSqliteTimingEnabled(on: bool) void {
    sqlite_db.setTimingEnabled(on);
}

/// Switches the process to a SQLite database file, with automatic safe
/// copies on (`backups=true`, the default) or off.
pub fn initSqlite(io: std.Io, path: []const u8, backups: bool) !void {
    if (std.fs.path.dirname(path)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    sqlite_db.setBackupsEnabled(backups);
    try sqlite_db.configure(path, io);
    engine = .sqlite;
    configured = true;
}

/// How the client protects the connection to Postgres. `DB_SSLMODE` selects
/// it, spelled the way psql spells it.
pub const SslMode = enum {
    /// Plain TCP (`DB_SSLMODE=disable`). The password crosses the wire in
    /// cleartext, so this is only acceptable on a trusted local socket.
    disable,
    /// TLS, but the server certificate is not verified (`DB_SSLMODE=require`,
    /// the default). The password and rows are encrypted in transit.
    require,
    /// TLS verified against the system CA bundle — or `DB_SSLROOTCERT`, when
    /// set — including the host name (`DB_SSLMODE=verify-full`).
    verify_full,
};

/// Address of the Postgres the dev server talks to.
var pg_address: ?std.Io.net.IpAddress = null;
var pg_host_name: ?std.Io.net.HostName = null;
var pg_port: u16 = 5432;
var pg_host: []const u8 = "127.0.0.1";
var pg_database: []const u8 = "";
var pg_user: []const u8 = "";
var pg_password: []const u8 = "";
var pg_ssl_mode: SslMode = .require;
var pg_ssl_root: ?[]const u8 = null;

/// The last error the server itself reported (unknown database, bad
/// credentials, syntax error), copied out of the protocol message so it
/// outlives the connection buffer. Thread-local so concurrent requests
/// never race on it.
threadlocal var last_error_buf: [400]u8 = undefined;
pub threadlocal var last_error: []const u8 = "";

fn rememberError(text: []const u8) void {
    const n = @min(text.len, last_error_buf.len);
    @memcpy(last_error_buf[0..n], text[0..n]);
    last_error = last_error_buf[0..n];
}

/// Checks that the configured database answers, for the dev server's startup
/// notice. `last_error` carries the server's own reason when there is one.
pub fn probe(io: std.Io) !void {
    last_error = "";
    if (engine == .sqlite) {
        sqlite_db.probe() catch |err| {
            rememberError(@errorName(err));
            return err;
        };
        return;
    }
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    _ = try pgQuery(io, arena_state.allocator(), "SELECT 1", &.{});
}

pub fn initAddress(
    host: []const u8,
    port: u16,
    database: []const u8,
    user: []const u8,
    password: []const u8,
    ssl_mode: SslMode,
    ssl_root: ?[]const u8,
) !void {
    if (std.Io.net.IpAddress.parse(host, port)) |ip| {
        pg_address = ip;
        pg_host_name = null;
    } else |_| {
        pg_address = null;
        pg_host_name = try std.Io.net.HostName.init(host);
    }
    pg_port = port;
    pg_host = host;
    pg_database = database;
    pg_user = user;
    pg_password = password;
    pg_ssl_mode = ssl_mode;
    pg_ssl_root = ssl_root;
    configured = true;
}

/// A maximum-size TLS record is a 16 KiB payload plus its overhead, so the
/// raw socket reader handed to TLS must hold one whole record: the TLS client
/// asserts that when it starts.
const tls_socket_buffer_len = std.crypto.tls.Client.min_buffer_len;

/// One open connection: the socket, the reader/writer protocol messages go
/// through, and — when TLS was negotiated — the TLS layer they belong to.
const Conn = struct {
    io: std.Io,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    /// The raw socket writer TLS buffers its records in; TLS advances its
    /// buffer but does not flush the socket, so writes flush this too.
    socket_writer: *std.Io.Writer,
};

fn closeTls(client: *?std.crypto.tls.Client) void {
    if (client.*) |*tls| tls.end() catch {};
}

/// Transaction state of a pooled Postgres connection, as last reported by
/// its ReadyForQuery message ('I' idle, 'T' in transaction, 'E' failed).
const TxStatus = enum { idle, in_tx, failed_tx };

/// One pooled Postgres connection: the socket, its buffers, and the TLS
/// layer live here so the connection can move between request threads.
/// The struct is heap-allocated once and never moved, so the self-pointers
/// (Conn into the socket reader/writer, TLS into both) stay valid.
const PooledConn = struct {
    stream: std.Io.net.Stream,
    socket_read_buf: ?[]u8 = null,
    socket_write_buf: ?[]u8 = null,
    plain_buf: ?[]u8 = null,
    tls_write_buf: ?[]u8 = null,
    socket_reader: std.Io.net.Stream.Reader = undefined,
    socket_writer: std.Io.net.Stream.Writer = undefined,
    tls_client: ?std.crypto.tls.Client = null,
    ca_bundle: std.crypto.Certificate.Bundle = .empty,
    ca_lock: std.Io.RwLock = .init,
    conn: Conn = undefined,
    tx_status: TxStatus = .idle,
    busy: bool = false,
    /// Prepared statement names this connection holds (`norsa_<hash>` of
    /// the SQL), so repeat queries skip Parse. Mirrors server-side state;
    /// entries are evicted on any server error and the set is cleared
    /// (with DEALLOCATE ALL) when full.
    stmt_names: std.StringHashMapUnmanaged(void) = .empty,
};

/// Process-wide Postgres connection pool. Connections open lazily up to
/// `pool_max` (`DB_POOL`, default 8) and are reused, removing the TCP +
/// TLS + SCRAM handshake every query used to pay. Checkout blocks while
/// every connection is busy, up to 30 seconds.
var pool_mutex: std.Io.Mutex = .init;
var pool_cond: std.Io.Condition = .init;
var pool_slots: [64]?*PooledConn = @splat(null);
var pool_total: usize = 0;
var pool_max: usize = 8;

/// Caps the pool at `max` connections (1..64). Call before serving.
pub fn setPoolMax(io: std.Io, max: usize) void {
    pool_mutex.lockUncancelable(io);
    defer pool_mutex.unlock(io);
    pool_max = std.math.clamp(max, 1, pool_slots.len);
}

fn pgCloseConn(io: std.Io, pooled: *PooledConn) void {
    const a = std.heap.page_allocator;
    if (pooled.tls_client) |*tls| {
        tls.end() catch {};
        pooled.socket_writer.interface.flush() catch {};
    }
    pooled.stream.close(io);
    pooled.ca_bundle.deinit(a);
    var stmt_keys = pooled.stmt_names.keyIterator();
    while (stmt_keys.next()) |key| a.free(key.*);
    pooled.stmt_names.deinit(a);
    if (pooled.socket_read_buf) |buf| a.free(buf);
    if (pooled.socket_write_buf) |buf| a.free(buf);
    if (pooled.plain_buf) |buf| a.free(buf);
    if (pooled.tls_write_buf) |buf| a.free(buf);
    a.destroy(pooled);
}

/// Opens one Postgres connection (TCP, optional TLS, startup handshake
/// until ReadyForQuery) and returns it ready for pooled reuse.
fn pgOpenConn(io: std.Io) !*PooledConn {
    const a = std.heap.page_allocator;
    var stream = if (pg_address) |ip|
        try ip.connect(io, .{ .mode = .stream })
    else if (pg_host_name) |hn|
        try hn.connect(io, pg_port, .{ .mode = .stream })
    else
        return error.DatabaseNotConfigured;

    const pooled = a.create(PooledConn) catch |err| {
        stream.close(io);
        return err;
    };
    pooled.* = .{ .stream = stream };
    errdefer pgCloseConn(io, pooled);

    pooled.socket_read_buf = try a.alloc(u8, tls_socket_buffer_len);
    pooled.socket_write_buf = try a.alloc(u8, tls_socket_buffer_len);
    pooled.plain_buf = try a.alloc(u8, tls_socket_buffer_len);
    pooled.tls_write_buf = try a.alloc(u8, 4096);
    pooled.socket_reader = pooled.stream.reader(io, pooled.socket_read_buf.?);
    pooled.socket_writer = pooled.stream.writer(io, pooled.socket_write_buf.?);
    pooled.conn = .{
        .io = io,
        .reader = &pooled.socket_reader.interface,
        .writer = &pooled.socket_writer.interface,
        .socket_writer = &pooled.socket_writer.interface,
    };

    if (pg_ssl_mode != .disable) {
        const now = std.Io.Clock.real.now(io);

        // SSLRequest: int32 length (8) and the SSL request code. Postgres
        // answers with a single `S` (proceed) or `N` (no TLS available) on
        // the still-plain socket.
        try pooled.conn.writer.writeAll(&[_]u8{ 0, 0, 0, 8, 4, 210, 22, 47 });
        try pooled.conn.writer.flush();
        const answer = try pooled.conn.reader.take(1);
        switch (answer[0]) {
            'S' => {},
            'N' => return error.TlsUnsupported,
            else => return error.Protocol,
        }

        if (pg_ssl_mode == .verify_full) {
            if (pg_ssl_root) |path| {
                // `DB_SSLROOTCERT` is a path as typed in `.env`: absolute
                // for a system CA, or relative to the project root.
                if (std.fs.path.isAbsolute(path)) {
                    try pooled.ca_bundle.addCertsFromFilePathAbsolute(a, io, now, path);
                } else {
                    try pooled.ca_bundle.addCertsFromFilePath(a, io, now, .cwd(), path);
                }
            } else {
                try pooled.ca_bundle.rescan(a, io, now);
            }
        }

        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        io.random(&entropy);
        pooled.tls_client = try std.crypto.tls.Client.init(&pooled.socket_reader.interface, &pooled.socket_writer.interface, .{
            .host = if (pg_ssl_mode == .verify_full) .{ .explicit = pg_host } else .no_verification,
            .ca = if (pg_ssl_mode == .verify_full)
                .{ .bundle = .{ .gpa = a, .io = io, .lock = &pooled.ca_lock, .bundle = &pooled.ca_bundle } }
            else
                .no_verification,
            .read_buffer = pooled.plain_buf.?,
            .write_buffer = pooled.tls_write_buf.?,
            .entropy = &entropy,
            .realtime_now = now,
            // Every message below carries its own length, so a stream that
            // stops early can never pass for a complete answer.
            .allow_truncation_attacks = false,
        });
        pooled.conn.reader = &pooled.tls_client.?.reader;
        pooled.conn.writer = &pooled.tls_client.?.writer;
        try pooled.socket_writer.interface.flush();
    }

    try pgStartup(a, &pooled.conn);
    return pooled;
}

fn poolCheckout(io: std.Io) !*PooledConn {
    try pool_mutex.lock(io);
    defer pool_mutex.unlock(io);
    var waited: usize = 0;
    while (true) {
        for (&pool_slots) |*slot| {
            if (slot.*) |pooled| {
                if (!pooled.busy) {
                    pooled.busy = true;
                    return pooled;
                }
            }
        }
        var free_slot: ?usize = null;
        for (pool_slots, 0..) |slot, idx| {
            if (slot == null) {
                free_slot = idx;
                break;
            }
        }
        if (pool_total < pool_max) {
            if (free_slot) |idx| {
                pool_total += 1;
                pool_mutex.unlock(io);
                const pooled = pgOpenConn(io) catch |err| {
                    pool_mutex.lockUncancelable(io);
                    pool_total -= 1;
                    pool_cond.signal(io);
                    // Leave the mutex locked: the function's defer unlocks it.
                    return err;
                };
                pool_mutex.lockUncancelable(io);
                pooled.busy = true;
                pool_slots[idx] = pooled;
                return pooled;
            }
        }
        if (waited >= 30) return error.PoolTimeout;
        waited += 1;
        pool_cond.waitTimeout(io, &pool_mutex, .{ .duration = .{ .raw = .fromSeconds(1), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }
}

fn poolCheckin(io: std.Io, pooled: *PooledConn, healthy: bool) void {
    var discard = false;
    pool_mutex.lockUncancelable(io);
    if (healthy and pooled.tx_status == .idle) {
        pooled.busy = false;
    } else {
        for (&pool_slots) |*slot| {
            if (slot.* == pooled) slot.* = null;
        }
        pool_total -= 1;
        discard = true;
    }
    pool_cond.signal(io);
    pool_mutex.unlock(io);
    if (discard) pgCloseConn(io, pooled);
}

/// A pinned database session: one pooled Postgres connection checked out
/// for the caller's whole transaction, or (on SQLite) the shared engine
/// connection, whose BEGIN/COMMIT the engine itself tracks. Statements run
/// through a session stay on that one connection, so BEGIN…COMMIT groups
/// them atomically.
pub const Session = struct {
    io: std.Io,
    pooled: ?*PooledConn = null,

    pub fn query(self: *Session, gpa: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) !PgResult {
        if (self.pooled) |pooled| return pgRunOnConn(gpa, pooled, sql, params, .extended);
        return sqliteQuery(gpa, sql, params);
    }

    /// Runs a whole script (several statements, no parameters) on this
    /// session — the migrations path.
    pub fn script(self: *Session, gpa: std.mem.Allocator, sql: []const u8) !PgResult {
        if (self.pooled) |pooled| return pgRunOnConn(gpa, pooled, sql, &.{}, .simple);
        return sqliteQuery(gpa, sql, &.{});
    }

    pub fn begin(self: *Session, gpa: std.mem.Allocator) !void {
        _ = try self.query(gpa, "BEGIN", &.{});
    }

    pub fn commit(self: *Session, gpa: std.mem.Allocator) !void {
        _ = try self.query(gpa, "COMMIT", &.{});
    }

    pub fn rollback(self: *Session, gpa: std.mem.Allocator) !void {
        _ = try self.query(gpa, "ROLLBACK", &.{});
    }

    /// Ends the session: best-effort rollback of anything still open, then
    /// the connection returns to the pool (or is discarded when the
    /// rollback could not clean it).
    pub fn end(self: *Session) void {
        const pooled = self.pooled orelse return;
        self.pooled = null;
        if (pooled.tx_status != .idle) {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            _ = pgRunOnConn(arena_state.allocator(), pooled, "ROLLBACK", &.{}, .extended) catch {};
        }
        poolCheckin(self.io, pooled, pooled.tx_status == .idle);
    }
};

/// Checks out a session for the caller's transaction span; pair with
/// `destroySession` after `Session.end`.
pub fn checkoutSession(io: std.Io) !*Session {
    const a = std.heap.page_allocator;
    const session = try a.create(Session);
    session.* = .{ .io = io };
    if (engine != .sqlite) {
        session.pooled = poolCheckout(io) catch |err| {
            a.destroy(session);
            return err;
        };
    }
    return session;
}

pub fn destroySession(session: *Session) void {
    std.heap.page_allocator.destroy(session);
}

fn pgRun(
    io: std.Io,
    gpa: std.mem.Allocator,
    sql: []const u8,
    params: []const std.json.Value,
    wire: Wire,
) !PgResult {
    if (engine == .sqlite) return sqliteQuery(gpa, sql, params);

    const pooled = try poolCheckout(io);
    var healthy = false;
    defer poolCheckin(io, pooled, healthy);
    const result = pgRunOnConn(gpa, pooled, sql, params, wire) catch |err| {
        // A server error arrives after Sync, with the answer consumed to
        // ReadyForQuery: the connection is clean and reusable when idle.
        healthy = err == error.ServerError and pooled.tx_status == .idle;
        return err;
    };
    healthy = pooled.tx_status == .idle;
    return result;
}

/// How the statements travel to the server. One statement with parameters
/// uses the extended protocol; the studio's script editor sends a whole script,
/// which only the simple query protocol accepts.
const Wire = enum { extended, simple };

/// Run one SQL query and return its rows.
///
/// The statement and the parameters travel separately: `Parse` carries `sql`,
/// `Bind` carries each parameter as a text-format value, so the server parses
/// the values according to the types it inferred and never executes them as
/// SQL. No escaping or quoting happens on this side.
pub fn pgQuery(
    io: std.Io,
    gpa: std.mem.Allocator,
    sql: []const u8,
    params: []const std.json.Value,
) !PgResult {
    return pgRun(io, gpa, sql, params, .extended);
}

/// Run a script of several statements from the studio's query editor, which
/// takes no parameters: the simple query protocol sends the text as typed, so
/// no value is ever pasted into it. The endpoint that runs SQL from the
/// browser keeps using `pgQuery`, where values travel in `Bind`.
pub fn pgScript(io: std.Io, gpa: std.mem.Allocator, sql: []const u8) !PgResult {
    return pgRun(io, gpa, sql, &.{}, .simple);
}

/// The prepared-statement name for `sql`: `norsa_` plus the first 8
/// bytes of its SHA-256 as hex. Deterministic, so a connection's cache
/// is a plain name set.
fn stmtNameFor(sql: []const u8, buf: *[23]u8) []const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(sql, &digest, .{});
    @memcpy(buf[0..6], "norsa_");
    const hex = std.fmt.bytesToHex(digest[0..8], .lower);
    @memcpy(buf[6..][0..16], &hex);
    return buf[0..22];
}

const max_cached_statements: usize = 128;

/// Runs one statement on a pooled connection, reusing a cached prepared
/// statement when this connection already holds one for the SQL. A server
/// error evicts the name and (when idle) retries once after DEALLOCATE,
/// which covers cache/server divergence such as a rollback discarding a
/// statement the cache still believes in.
fn pgRunOnConn(
    gpa: std.mem.Allocator,
    pooled: *PooledConn,
    sql: []const u8,
    params: []const std.json.Value,
    wire: Wire,
) !PgResult {
    if (wire == .simple) return pgRunOnConnInner(gpa, pooled, sql, params, wire, null, true);

    var name_buf: [23]u8 = undefined;
    const name = stmtNameFor(sql, &name_buf);
    const a = std.heap.page_allocator;

    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const cached = pooled.stmt_names.contains(name);
        if (!cached and pooled.stmt_names.count() >= max_cached_statements and pooled.tx_status == .idle) {
            // Cache full: drop every prepared statement server-side (only
            // safe to do in autocommit) and start the cache over.
            _ = pgRunOnConnInner(gpa, pooled, "DEALLOCATE ALL", &.{}, .simple, null, true) catch {};
            var keys = pooled.stmt_names.keyIterator();
            while (keys.next()) |key| a.free(key.*);
            pooled.stmt_names.clearRetainingCapacity();
        }
        const use_name: ?[]const u8 = if (cached or pooled.stmt_names.count() < max_cached_statements or pooled.tx_status != .idle) name else null;
        const result = pgRunOnConnInner(gpa, pooled, sql, params, wire, use_name, !cached) catch |err| {
            if (err != error.ServerError) return err;
            if (use_name) |n| {
                if (pooled.stmt_names.fetchRemove(n)) |kv| a.free(kv.key);
            }
            if (attempt > 0 or pooled.tx_status != .idle) return err;
            if (use_name) |n| {
                var dealloc_buf: [64]u8 = undefined;
                const dealloc = std.fmt.bufPrint(&dealloc_buf, "DEALLOCATE {s}", .{n}) catch null;
                if (dealloc) |d| _ = pgRunOnConnInner(gpa, pooled, d, &.{}, .simple, null, true) catch {};
            }
            continue;
        };
        if (use_name) |n| {
            if (!cached) {
                const owned = a.dupe(u8, n) catch null;
                if (owned) |owned_name| pooled.stmt_names.put(a, owned_name, {}) catch a.free(owned_name);
            }
        }
        return result;
    }
}

fn pgRunOnConnInner(
    gpa: std.mem.Allocator,
    pooled: *PooledConn,
    sql: []const u8,
    params: []const std.json.Value,
    wire: Wire,
    stmt_name: ?[]const u8,
    need_parse: bool,
) !PgResult {
    const conn = &pooled.conn;

    // Every message of the request is framed into one buffer and written
    // once. Flushing per message made each small frame its own TCP
    // segment, and Nagle + delayed ACK then stalled every query by ~40 ms
    // — more than the query itself. One write, one segment, no stall.
    var send_buf: std.ArrayList(u8) = .empty;
    defer send_buf.deinit(gpa);
    if (wire == .simple) {
        // The simple query protocol carries the whole script as one
        // null-terminated string, so the server runs every statement in it,
        // one after another, in this session.
        if (std.mem.indexOfScalar(u8, sql, 0) != null) return error.Protocol;
        var query: std.ArrayList(u8) = .empty;
        defer query.deinit(gpa);
        try query.appendSlice(gpa, sql);
        try query.append(gpa, 0);
        try frameInto(&send_buf, gpa, 'Q', query.items);
    } else {
        // Parse (named when the connection cache holds this SQL, unnamed
        // otherwise; types inferred), Bind the parameters as text values,
        // Describe the portal to learn the columns, Execute it, then
        // Sync: one round trip, one statement.
        if (need_parse) {
            var parse: std.ArrayList(u8) = .empty;
            defer parse.deinit(gpa);
            if (std.mem.indexOfScalar(u8, sql, 0) != null) return error.Protocol;
            if (stmt_name) |n| try parse.appendSlice(gpa, n);
            try parse.append(gpa, 0); // statement name terminator (empty = unnamed)
            try parse.appendSlice(gpa, sql);
            try parse.appendSlice(gpa, &.{ 0, 0, 0 }); // terminator + 0 parameter types
            try frameInto(&send_buf, gpa, 'P', parse.items);
        }
        // Cache hit: no Parse — Bind to the named statement directly.

        if (params.len > std.math.maxInt(i16)) return error.InvalidParameter;
        var bind: std.ArrayList(u8) = .empty;
        defer bind.deinit(gpa);
        try bind.append(gpa, 0); // unnamed portal
        if (stmt_name) |n| try bind.appendSlice(gpa, n);
        try bind.append(gpa, 0); // statement name terminator
        try appendI16(&bind, gpa, if (params.len == 0) 0 else 1);
        if (params.len != 0) try appendI16(&bind, gpa, 0); // text format for all
        try appendI16(&bind, gpa, @intCast(params.len));
        for (params) |value| try appendParam(&bind, gpa, value);
        try appendI16(&bind, gpa, 0); // text results
        try frameInto(&send_buf, gpa, 'B', bind.items);

        try frameInto(&send_buf, gpa, 'D', &.{ 'P', 0 }); // Describe portal
        try frameInto(&send_buf, gpa, 'E', &.{ 0, 0, 0, 0, 0 }); // Execute portal
        try frameInto(&send_buf, gpa, 'S', &.{}); // Sync
    }
    try conn.writer.writeAll(send_buf.items);
    try conn.writer.flush();
    try conn.socket_writer.flush();

    var cols: []const PgCol = &[_]PgCol{};
    var rows: std.ArrayList([]const PgCell) = .empty;
    errdefer rows.deinit(gpa);
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(gpa);
    var failed = false;

    while (true) {
        const msg = try pgMessage(gpa, conn, &msg_buf);
        switch (msg[0]) {
            'T' => {
                cols = try parseRowDescription(gpa, msg[5..]);
                // A script can hold several result sets: the studio's grid
                // shows the latest one, and keeps the earlier rows when the
                // final statement reports none of its own.
                rows.clearRetainingCapacity();
            },
            'D' => {
                const row = try parseDataRow(gpa, cols, msg[5..]);
                try rows.append(gpa, row);
            },
            'C', 'I', 'N', 'S' => {}, // CommandComplete, EmptyQueryResponse, NoticeResponse, ParameterStatus
            '1', '2', 't', 'n', 's' => {}, // ParseComplete, BindComplete, ParameterDescription, NoData, PortalSuspended
            'Z' => { // ReadyForQuery, sent in response to Sync; its status
                // byte says whether the connection is idle, inside a
                // transaction, or in a failed one (pool + sessions rely on it).
                pooled.tx_status = switch (msg[5]) {
                    'T' => .in_tx,
                    'E' => .failed_tx,
                    else => .idle,
                };
                break;
            },
            'E' => {
                // The server reported a problem with the statement itself.
                // Sync was already sent, so the rest of the answer (ending
                // in ReadyForQuery) is read before the connection closes.
                const detail = pgErrorText(msg[5..]);
                rememberError(detail);
                std.debug.print("pg: server error {s}\n", .{detail});
                failed = true;
            },
            else => return error.Protocol,
        }
    }
    if (failed) return error.ServerError;

    return .{
        .cols = cols,
        .rows = try rows.toOwnedSlice(gpa),
    };
}

/// The hint for the answer local dev servers most often give: with
/// `ssl = off`, the server answers the TLS request with `N`, and the reason
/// names the setting that fixes it instead of a bare error name. `where`
/// names the address; empty when the caller has none.
pub fn tlsHint(where: []const u8, buf: []u8) []const u8 {
    const hint = "{s} does not offer TLS (`ssl = off`). Set DB_SSLMODE=disable in .env only for a trusted local socket, or run the server with ssl = on.";
    if (where.len == 0) return "The server does not offer TLS (`ssl = off`). Set DB_SSLMODE=disable in .env only for a trusted local socket, or run the server with ssl = on.";
    return std.fmt.bufPrint(buf, hint, .{where}) catch "The server does not offer TLS (`ssl = off`). Set DB_SSLMODE=disable only for a trusted local socket.";
}

/// Perform the Postgres startup handshake until ReadyForQuery: password
/// authentication with SCRAM-SHA-256, or the older cleartext exchange when
/// the server asks for it over an already-encrypted connection.
fn pgStartup(gpa: std.mem.Allocator, conn: *const Conn) !void {
    // Startup packet: int32 length (including itself), int32 protocol 3.0,
    // then null-terminated key/value pairs. No message type byte.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    try body.appendSlice(gpa, "user");
    try body.append(gpa, 0);
    try body.appendSlice(gpa, pg_user);
    try body.append(gpa, 0);
    try body.appendSlice(gpa, "database");
    try body.append(gpa, 0);
    try body.appendSlice(gpa, pg_database);
    try body.appendSlice(gpa, &.{ 0, 0 });

    const packet = try gpa.alloc(u8, 8 + body.items.len);
    defer gpa.free(packet);
    std.mem.writeInt(u32, packet[0..4], @intCast(packet.len), .big);
    std.mem.writeInt(u32, packet[4..8], 196608, .big); // protocol 3.0
    @memcpy(packet[8..], body.items);
    try conn.writer.writeAll(packet);
    try conn.writer.flush();
    try conn.socket_writer.flush();

    // SCRAM state, kept across the two SASL rounds.
    var nonce_raw: [18]u8 = undefined;
    var nonce_b64: [24]u8 = undefined;
    // GS2 header ("n,," = no channel binding) plus the bare
    // "n=,r=<nonce>": the server reads the header first.
    var client_first: [8 + 24]u8 = undefined;
    var salted: [32]u8 = undefined;
    var auth_message: std.ArrayList(u8) = .empty;
    defer auth_message.deinit(gpa);
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(gpa);
    var scram_started = false;

    while (true) {
        const msg = try pgMessage(gpa, conn, &msg_buf);
        switch (msg[0]) {
            'R' => {
                if (msg.len < 9) return error.Protocol;
                const code = std.mem.readInt(u32, msg[5..9], .big);
                switch (code) {
                    0 => {}, // AuthenticationOk
                    3 => { // CleartextPassword: only safe over TLS.
                        const pw = try gpa.alloc(u8, pg_password.len + 1);
                        defer gpa.free(pw);
                        @memcpy(pw[0..pg_password.len], pg_password);
                        pw[pg_password.len] = 0;
                        try pgSend(conn, 'p', pw);
                    },
                    5 => return error.AuthUnsupported, // MD5, which this client does not do.
                    10 => { // AuthenticationSASL: pick SCRAM-SHA-256.
                        // The payload is a list of null-terminated mechanism
                        // names ending with an empty one. SCRAM-SHA-256-PLUS
                        // needs channel binding and is not implemented.
                        if (!hasMechanism(msg[9..], "SCRAM-SHA-256")) return error.AuthUnsupported;

                        conn.io.random(&nonce_raw);
                        _ = std.base64.standard.Encoder.encode(&nonce_b64, &nonce_raw);
                        @memcpy(client_first[0..8], "n,,n=,r=");
                        @memcpy(client_first[8..], &nonce_b64);

                        const mechanism = "SCRAM-SHA-256\x00";
                        var sasl: [mechanism.len + 4 + client_first.len]u8 = undefined;
                        @memcpy(sasl[0..mechanism.len], mechanism);
                        std.mem.writeInt(u32, sasl[mechanism.len..][0..4], client_first.len, .big);
                        @memcpy(sasl[mechanism.len + 4 ..], &client_first);
                        try pgSend(conn, 'p', &sasl);
                    },
                    11 => { // AuthenticationSASLContinue: server-first-message.
                        const payload = msg[9..];
                        if (!std.mem.startsWith(u8, payload, "r=")) return error.Protocol;
                        var cursor: usize = 2;
                        const server_nonce = try readUntilComma(payload, &cursor);
                        // The server must echo the nonce this client chose;
                        // otherwise this is not the handshake it started.
                        if (!std.mem.startsWith(u8, server_nonce, &nonce_b64)) return error.Protocol;
                        if (!std.mem.startsWith(u8, payload[cursor..], "s=")) return error.Protocol;
                        cursor += 2;
                        const salt_b64 = try readUntilComma(payload, &cursor);
                        if (!std.mem.startsWith(u8, payload[cursor..], "i=")) return error.Protocol;
                        cursor += 2;
                        const iterations = std.fmt.parseInt(u32, payload[cursor..], 10) catch return error.Protocol;

                        const salt_len = std.base64.standard.Decoder.calcSizeForSlice(salt_b64) catch return error.Protocol;
                        if (salt_len > 64) return error.Protocol;
                        var salt: [64]u8 = undefined;
                        std.base64.standard.Decoder.decode(salt[0..salt_len], salt_b64) catch return error.Protocol;

                        // SaltedPassword = PBKDF2-HMAC-SHA256(password, salt, i)
                        std.crypto.pwhash.pbkdf2(
                            &salted,
                            pg_password,
                            salt[0..salt_len],
                            iterations,
                            std.crypto.auth.hmac.sha2.HmacSha256,
                        ) catch return error.AuthUnsupported;

                        var client_key: [32]u8 = undefined;
                        std.crypto.auth.hmac.sha2.HmacSha256.create(&client_key, "Client Key", &salted);
                        var stored_key: [32]u8 = undefined;
                        std.crypto.hash.sha2.Sha256.hash(&client_key, &stored_key, .{});

                        // AuthMessage = client-first-bare + "," + server-first
                        // + "," + client-final-without-proof.
                        auth_message.clearRetainingCapacity();
                        // AuthMessage uses the bare client-first message:
                        // the GS2 header ("n,,") is not part of it.
                        try auth_message.appendSlice(gpa, client_first[3..]);
                        try auth_message.append(gpa, ',');
                        try auth_message.appendSlice(gpa, payload);
                        try auth_message.appendSlice(gpa, ",c=biws,r=");
                        try auth_message.appendSlice(gpa, server_nonce);

                        var client_signature: [32]u8 = undefined;
                        std.crypto.auth.hmac.sha2.HmacSha256.create(
                            &client_signature,
                            auth_message.items,
                            &stored_key,
                        );
                        var proof: [32]u8 = undefined;
                        for (&proof, client_key, client_signature) |*byte, key, signature| {
                            byte.* = key ^ signature;
                        }
                        var proof_b64: [44]u8 = undefined;
                        _ = std.base64.standard.Encoder.encode(&proof_b64, &proof);

                        var client_final: std.ArrayList(u8) = .empty;
                        defer client_final.deinit(gpa);
                        try client_final.appendSlice(gpa, "c=biws,r=");
                        try client_final.appendSlice(gpa, server_nonce);
                        try client_final.appendSlice(gpa, ",p=");
                        try client_final.appendSlice(gpa, &proof_b64);
                        try pgSend(conn, 'p', client_final.items);
                        scram_started = true;
                    },
                    12 => { // AuthenticationSASLFinal: verify the server.
                        if (!scram_started) return error.Protocol;
                        const payload = msg[9..];
                        if (!std.mem.startsWith(u8, payload, "v=")) return error.AuthFailed;
                        var server_signature: [32]u8 = undefined;
                        std.base64.standard.Decoder.decode(&server_signature, payload[2..]) catch
                            return error.AuthFailed;

                        // ServerSignature = HMAC(HMAC(SaltedPassword,
                        // "Server Key"), AuthMessage), and the server proves
                        // it knows the password by sending that value.
                        var server_key: [32]u8 = undefined;
                        std.crypto.auth.hmac.sha2.HmacSha256.create(&server_key, "Server Key", &salted);
                        var expected: [32]u8 = undefined;
                        std.crypto.auth.hmac.sha2.HmacSha256.create(
                            &expected,
                            auth_message.items,
                            &server_key,
                        );
                        if (!std.crypto.timing_safe.eql([32]u8, expected, server_signature)) {
                            return error.AuthFailed;
                        }
                    },
                    else => return error.AuthUnsupported,
                }
            },
            'S', 'K' => {}, // ParameterStatus, BackendKeyData: ignored.
            'Z' => return, // ReadyForQuery.
            'E' => {
                // A failed startup (unknown database, bad credentials) is the
                // most common way `query()` breaks, so name the reason.
                const detail = pgErrorText(msg[5..]);
                rememberError(detail);
                std.debug.print("pg: server error {s}\n", .{detail});
                return error.ServerError;
            },
            else => return error.Protocol,
        }
    }
}

const max_pg_message_bytes: usize = 64 * 1024 * 1024;

/// Reads one framed protocol message into `buf`, so messages larger than the
/// socket/TLS read buffer are still received completely.
fn pgMessage(gpa: std.mem.Allocator, conn: *const Conn, buf: *std.ArrayList(u8)) ![]u8 {
    var header: [5]u8 = undefined;
    try conn.reader.readSliceAll(&header);
    const length = std.mem.readInt(u32, header[1..5], .big);
    if (length < 4) return error.Protocol;
    const frame_len = 1 + @as(usize, length);
    if (frame_len > max_pg_message_bytes) return error.Protocol;
    buf.clearRetainingCapacity();
    try buf.resize(gpa, frame_len);
    @memcpy(buf.items[0..5], &header);
    try conn.reader.readSliceAll(buf.items[5..]);
    return buf.items;
}

/// Appends one framed message (type byte, big-endian int32 length
/// including itself, payload) to `out` without writing, so a whole
/// request can go out in a single write (see `pgRunOnConn`).
fn frameInto(out: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: u8, payload: []const u8) !void {
    var header: [5]u8 = undefined;
    header[0] = kind;
    std.mem.writeInt(u32, header[1..5], @intCast(4 + payload.len), .big);
    try out.appendSlice(gpa, &header);
    try out.appendSlice(gpa, payload);
}

/// Write one framed message: one type byte, a big-endian int32 length
/// (including itself), then the payload.
fn pgSend(conn: *const Conn, kind: u8, payload: []const u8) !void {
    var header: [5]u8 = undefined;
    header[0] = kind;
    std.mem.writeInt(u32, header[1..5], @intCast(4 + payload.len), .big);
    try conn.writer.writeAll(&header);
    try conn.writer.writeAll(payload);
    try conn.writer.flush();
    try conn.socket_writer.flush();
}

/// Reads up to the next comma into a slice of `payload`, leaving `cursor`
/// after the separator.
fn readUntilComma(payload: []const u8, cursor: *usize) ![]const u8 {
    const start = cursor.*;
    var i = start;
    while (i < payload.len and payload[i] != ',') i += 1;
    if (i == payload.len) return error.Protocol;
    cursor.* = i + 1;
    return payload[start..i];
}

/// True when a SASL mechanism list (null-terminated names, ending with an
/// empty one) contains `wanted`.
fn hasMechanism(payload: []const u8, wanted: []const u8) bool {
    var cursor: usize = 0;
    while (cursor < payload.len) {
        if (payload[cursor] == 0) return false; // end of the list
        const end = std.mem.indexOfScalarPos(u8, payload, cursor, 0) orelse return false;
        if (std.mem.eql(u8, payload[cursor..end], wanted)) return true;
        cursor = end + 1;
    }
    return false;
}

/// The `M` (message) field of an ErrorResponse payload, for diagnostics.
fn pgErrorText(payload: []const u8) []const u8 {
    var i: usize = 0;
    while (i < payload.len) {
        const kind = payload[i];
        if (kind == 0) break;
        const start = i + 1;
        const end = std.mem.indexOfScalarPos(u8, payload, start, 0) orelse break;
        if (kind == 'M') return payload[start..end];
        i = end + 1;
    }
    return "unknown server error";
}

fn readCstring(cursor: *usize, payload: []const u8) ![]const u8 {
    const start = cursor.*;
    var i = start;
    while (i < payload.len) : (i += 1) {
        if (payload[i] == '\x00') {
            cursor.* = i + 1;
            return payload[start..i];
        }
    }
    return error.Protocol;
}

/// Parse `RowDescription` ('T'): column names and type OIDs.
fn parseRowDescription(gpa: std.mem.Allocator, payload: []const u8) ![]const PgCol {
    var cursor: usize = 0;
    const raw_count = try readI16(&cursor, payload);
    if (raw_count < 0) return error.Protocol;
    const count: usize = @intCast(raw_count);
    var cols: std.ArrayList(PgCol) = .empty;
    errdefer cols.deinit(gpa);
    var i: usize = 0;
    while (i < count) {
        const name = try readCstring(&cursor, payload);
        if (cursor + 18 > payload.len) return error.Protocol;
        cursor += 6; // skip tableOID(4) tableAttr(2)
        const typ = std.mem.readInt(u32, payload[cursor..][0..4], .big);
        cursor += 4;
        cursor += 8; // skip typLen(2) typModifier(4) format(2)
        try cols.append(gpa, .{ .name = try allocCopy(gpa, name), .typ = typ });
        i += 1;
    }
    return try cols.toOwnedSlice(gpa);
}

/// Parse `DataRow` ('D') against the column descriptors.
fn parseDataRow(gpa: std.mem.Allocator, cols: []const PgCol, payload: []const u8) ![]const PgCell {
    var cursor: usize = 0;
    const raw_count = try readI16(&cursor, payload);
    if (raw_count < 0) return error.Protocol;
    const count: usize = @intCast(raw_count);
    if (count != cols.len) return error.Protocol;
    var cells: std.ArrayList(PgCell) = .empty;
    errdefer cells.deinit(gpa);
    var i: usize = 0;
    while (i < count) {
        const len = try readI32(&cursor, payload);
        var cell: PgCell = .null;
        if (len >= 0) {
            const len_u: usize = @intCast(len);
            if (cursor + len_u > payload.len) return error.Protocol;
            const bytes = payload[cursor .. cursor + len_u];
            cursor += len_u;
            cell = switch (cols[i].typ) {
                16 => .{ .boolean = bytesEqualBool(bytes) }, // bool
                20, 21, 23 => .{ .integer = try parseIntText(bytes) }, // int8/int2/int4
                else => .{ .text = try allocCopy(gpa, bytes) }, // float4/float8/text/…: keep text
            };
        }
        try cells.append(gpa, cell);
        i += 1;
    }
    return try cells.toOwnedSlice(gpa);
}

fn bytesEqualBool(bytes: []const u8) bool {
    return bytes.len == 1 and bytes[0] == 't';
}

fn parseIntText(bytes: []const u8) !i64 {
    return std.fmt.parseInt(i64, bytes, 10) catch return error.Protocol;
}

fn allocCopy(gpa: std.mem.Allocator, src: []const u8) ![]u8 {
    return try gpa.dupe(u8, src);
}

/// Append one parameter as a text value to a `Bind` payload: an int32 length
/// followed by the bytes, or -1 for NULL. The value is data the server parses,
/// never SQL, so it cannot change the statement.
fn appendParam(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: std.json.Value) !void {
    switch (value) {
        .string => |text| {
            // A NUL cannot be represented in a text value and is never a
            // legitimate value here, so it is refused rather than truncated.
            if (std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidParameter;
            try appendI32(out, gpa, @intCast(text.len));
            try out.appendSlice(gpa, text);
        },
        .number_string => |text| {
            // The JSON parser normally hands back a validated number, but the
            // value is encoded here instead of trusted, so it is checked.
            if (!isNumberLiteral(text)) return error.InvalidParameter;
            try appendI32(out, gpa, @intCast(text.len));
            try out.appendSlice(gpa, text);
        },
        .integer => |number| {
            var number_buf: [24]u8 = undefined;
            const text = intToBuf(number, &number_buf);
            try appendI32(out, gpa, @intCast(text.len));
            try out.appendSlice(gpa, text);
        },
        .float => |number| {
            var number_buf: [64]u8 = undefined;
            const text = try std.fmt.bufPrint(&number_buf, "{}", .{number});
            try appendI32(out, gpa, @intCast(text.len));
            try out.appendSlice(gpa, text);
        },
        .bool => |flag| {
            // "1"/"0", not "true"/"false": Postgres accepts those for both
            // boolean and integer columns, while "false" is rejected for
            // integer parameters (the scaffold's `completed` column is an
            // integer on Postgres, matching the SQLite shape).
            const text = if (flag) "1" else "0";
            try appendI32(out, gpa, @intCast(text.len));
            try out.appendSlice(gpa, text);
        },
        .null => try appendI32(out, gpa, -1),
        .array, .object => return error.InvalidParameter,
    }
}

fn appendI16(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: i16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    try out.appendSlice(gpa, &bytes);
}

fn appendI32(out: *std.ArrayList(u8), gpa: std.mem.Allocator, value: i32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &bytes, value, .big);
    try out.appendSlice(gpa, &bytes);
}

/// True when `text` is a plain JSON number: an optional minus sign, digits, an
/// optional fraction and an optional exponent. Nothing else is sent.
fn isNumberLiteral(text: []const u8) bool {
    if (text.len == 0) return false;
    var i: usize = 0;
    if (text[i] == '-') i += 1;
    const integer_start = i;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    if (i == integer_start) return false;
    if (i < text.len and text[i] == '.') {
        i += 1;
        const fraction_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == fraction_start) return false;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        i += 1;
        if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
        const exponent_start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
        if (i == exponent_start) return false;
    }
    return i == text.len;
}

/// Write a signed 64-bit integer as decimal text into `buf` (from the end).
fn intToBuf(v: i64, buf: []u8) []u8 {
    var i = buf.len;
    // @abs on a signed integer returns its unsigned magnitude, including
    // the minimum value (which a plain @intCast to u64 would reject).
    var n: u64 = @abs(v);
    if (n == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (n > 0) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(@mod(n, 10)));
        n = n / 10;
    }
    if (v < 0) {
        i -= 1;
        buf[i] = '-';
    }
    return buf[i..];
}

fn readI32(cursor: *usize, payload: []const u8) !i32 {
    if (cursor.* + 4 > payload.len) return error.Protocol;
    const v = std.mem.readInt(i32, @as(*const [4]u8, @ptrCast(payload[cursor.*..].ptr)), .big);
    cursor.* += 4;
    return v;
}

fn readI16(cursor: *usize, payload: []const u8) !i16 {
    if (cursor.* + 2 > payload.len) return error.Protocol;
    const v = std.mem.readInt(i16, @as(*const [2]u8, @ptrCast(payload[cursor.*..].ptr)), .big);
    cursor.* += 2;
    return v;
}

// ---------------------------------------------------------------------------
// `POST /_norsa/query`
// ---------------------------------------------------------------------------

/// The body of one `query(sql, params)` call from the browser. `params` is
/// optional in the protocol and defaults to none, so a caller may send just
/// `{"sql":"…"}`.
pub const QueryRequest = struct {
    sql: []const u8 = "",
    params: ?[]const std.json.Value = null,
    /// Transaction control for the browser `tx()` helper: "begin",
    /// "commit" or "rollback" (the last two with `tx_id`). Absent on a
    /// statement request that carries `tx_id` to run inside that session.
    tx: ?[]const u8 = null,
    tx_id: ?[]const u8 = null,
};

/// The largest `POST /_norsa/query` body accepted. Both servers refuse a
/// bigger one with a 413 before parsing it.
pub const default_max_request_bytes: usize = 64 * 1024;

// ---------------------------------------------------------------------------
// Statement allowlist
// ---------------------------------------------------------------------------

/// The statements a browser may run, keyed by their exact source text. Only the
/// `query("…")` literals written in the project's own `src/` files are added, so
/// the endpoint runs SQL the developer wrote and never SQL a client invents.
/// Connection threads read the map, so it is guarded by a mutex and replaced
/// whole by each reload.
var allowed: std.StringHashMapUnmanaged(void) = .empty;
var allowed_mutex: std.Io.Mutex = .init;

/// Rebuilds the allowlist from the project sources: every `.nsn` page and
/// `.html` document under `src/`, looking for the string literal first argument
/// of a `query(...)` call. A statement assembled by concatenation or
/// interpolation is not registered, so such a query has to become a plain
/// literal to be runnable from the browser.
pub fn loadProjectStatements(io: std.Io, allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var found: std.StringHashMapUnmanaged(void) = .empty;
    errdefer freeStatements(allocator, &found);

    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer src.close(io);

    var walker = try src.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".nsn") and
            !std.mem.endsWith(u8, entry.basename, ".html")) continue;
        const source = src.readFileAlloc(io, entry.path, arena, .limited(4 * 1024 * 1024)) catch continue;
        try collectStatements(allocator, &found, source);
    }

    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    freeStatements(allocator, &allowed);
    allowed = found;
}

fn freeStatements(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(void)) void {
    var keys = map.keyIterator();
    while (keys.next()) |key| allocator.free(key.*);
    map.deinit(allocator);
    map.* = .empty;
}

fn collectStatements(
    allocator: std.mem.Allocator,
    out: *std.StringHashMapUnmanaged(void),
    source: []const u8,
) !void {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "query(")) |at| {
        cursor = at + "query(".len;
        var i = cursor;
        while (i < source.len and std.ascii.isWhitespace(source[i])) i += 1;
        if (i >= source.len) return;
        const quote = source[i];
        if (quote != '"' and quote != '\'' and quote != '`') continue;
        const literal = statementLiteral(source, i + 1, quote) orelse continue;
        const sql = std.mem.trim(u8, literal, " \t\r\n");
        if (!isRunnableStatement(sql) or out.contains(sql)) continue;
        const copy = try allocator.dupe(u8, sql);
        errdefer allocator.free(copy);
        try out.put(allocator, copy, {});
    }

    // `model(name, { method: "SQL …" })` groups statements under one object;
    // every SQL-looking literal inside such a call is registered too.
    cursor = 0;
    while (std.mem.indexOfPos(u8, source, cursor, "model(")) |at| {
        cursor = at + "model(".len;
        var depth: usize = 1;
        var quote: ?u8 = null;
        var i = cursor;
        while (i < source.len and depth > 0) : (i += 1) {
            const c = source[i];
            if (quote) |open| {
                if (c == '\\') {
                    i += 1;
                } else if (c == open) {
                    quote = null;
                }
                continue;
            }
            switch (c) {
                '"', '\'', '`' => quote = c,
                '(' => depth += 1,
                ')' => depth -= 1,
                else => {},
            }
        }
        const end = i;
        var scan = cursor;
        while (scan < end) {
            const quote_start = std.mem.indexOfAny(u8, source[scan..end], "\"'`") orelse break;
            const start = scan + quote_start;
            const q = source[start];
            const literal = statementLiteral(source, start + 1, q) orelse {
                scan = start + 1;
                continue;
            };
            scan = start + 1 + literal.len;
            const sql = std.mem.trim(u8, literal, " \t\r\n");
            if (!looksLikeSql(sql) or out.contains(sql)) continue;
            const copy = try allocator.dupe(u8, sql);
            errdefer allocator.free(copy);
            try out.put(allocator, copy, {});
        }
    }
}

/// True for text starting with a SQL keyword, so model metadata like
/// `"orders"` or `"find"` is not registered as a statement.
fn looksLikeSql(text: []const u8) bool {
    const keywords = [_][]const u8{ "SELECT", "INSERT", "UPDATE", "DELETE", "WITH", "PRAGMA", "BEGIN", "COMMIT", "ROLLBACK", "CREATE", "ALTER", "DROP" };
    for (keywords) |keyword| {
        if (std.ascii.startsWithIgnoreCase(text, keyword)) return true;
    }
    return false;
}

/// The text between `start` and its closing `quote`, or null when the literal
/// uses an escape sequence: the scan does not decode escapes, so registering
/// the mangled text would only ever produce a statement that never matches.
fn statementLiteral(source: []const u8, start: usize, quote: u8) ?[]const u8 {
    var i = start;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\') return null;
        if (source[i] == quote) return source[start..i];
    }
    return null;
}

/// True for SQL the query endpoint may run: one statement, no NUL bytes and not
/// blank. Semicolons inside string literals are fine; a second statement after
/// one is not, so a single request can never smuggle in a batch.
pub fn isRunnableStatement(sql: []const u8) bool {
    if (std.mem.trim(u8, sql, " \t\r\n").len == 0) return false;
    if (std.mem.indexOfScalar(u8, sql, 0) != null) return false;

    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < sql.len) : (i += 1) {
        const c = sql[i];
        if (quote) |open| {
            if (c != open) continue;
            // A doubled quote is an escaped quote, not the end of the literal.
            if (i + 1 < sql.len and sql[i + 1] == open) {
                i += 1;
                continue;
            }
            quote = null;
        } else switch (c) {
            '-' => if (i + 1 < sql.len and sql[i + 1] == '-') {
                i += 2;
                while (i < sql.len and sql[i] != '\n') i += 1;
            },
            '/' => if (i + 1 < sql.len and sql[i + 1] == '*') {
                i += 2;
                while (i + 1 < sql.len and !(sql[i] == '*' and sql[i + 1] == '/')) i += 1;
                if (i + 1 < sql.len) i += 1 else i = sql.len - 1;
            },
            '\'', '"' => quote = c,
            ';' => if (std.mem.trim(u8, sql[i + 1 ..], " \t\r\n").len != 0) return false,
            else => {},
        }
    }
    return true;
}

fn statementAllowed(io: std.Io, allocator: std.mem.Allocator, sql: []const u8) bool {
    if (hasStatement(io, sql)) return true;
    // A statement added to a source file since the last scan (an edit in
    // `ns dev`) is picked up here instead of requiring a restart.
    loadProjectStatements(io, allocator) catch {};
    return hasStatement(io, sql);
}

fn hasStatement(io: std.Io, sql: []const u8) bool {
    allowed_mutex.lockUncancelable(io);
    defer allowed_mutex.unlock(io);
    return allowed.contains(sql);
}

/// True when the browser says it sent this request from another site. The
/// endpoint runs project SQL with the server's database identity, so a
/// cross-site POST is refused even though a JSON body would normally need a
/// CORS preflight first.
fn isCrossSite(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "sec-fetch-site")) continue;
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, header.value, " \t"), "cross-site");
    }
    return false;
}

fn respondError(allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool, status: std.http.Status, text: []const u8) !void {
    try security_headers.respond(allocator, request, status, text, &.{
        .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
    }, secure);
}

/// The 401 for `POST /_norsa/query` when the request has no session and the
/// project has not opted into anonymous access. Both servers answer it here so
/// the response is identical.
pub fn respondSignInRequired(allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool) !void {
    try security_headers.respond(allocator, request, .unauthorized, "{\"error\":\"sign in required\"}\n", &.{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    }, secure);
}

/// Serializes one result as `{"rows":[...]}` with typed cells: booleans and
/// numbers become JSON-native values, everything else a string (blobs as hex
/// on SQLite). Shared by the query endpoint and server-side data blocks so a
/// seeded row and a queried row are indistinguishable to page scripts.
pub fn appendResultJson(allocator: std.mem.Allocator, out: *std.ArrayList(u8), result: PgResult) !void {
    try out.appendSlice(allocator, "{\"rows\":[");
    for (result.rows, 0..) |row, row_index| {
        if (row_index > 0) try out.append(allocator, ',');
        try out.append(allocator, '{');
        for (row, 0..) |cell, cell_index| {
            if (cell_index > 0) try out.append(allocator, ',');
            try appendJsonString(allocator, out, result.cols[cell_index].name);
            try out.append(allocator, ':');
            switch (cell) {
                .null => try out.appendSlice(allocator, "null"),
                .boolean => try out.appendSlice(allocator, if (cell.boolean) "true" else "false"),
                .integer => {
                    var number_buf: [24]u8 = undefined;
                    try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{}", .{cell.integer}));
                },
                .text => try appendJsonString(allocator, out, cell.text),
                .real => {
                    if (!std.math.isFinite(cell.real)) {
                        try out.appendSlice(allocator, "null");
                    } else {
                        var number_buf: [40]u8 = undefined;
                        try out.appendSlice(allocator, try std.fmt.bufPrint(&number_buf, "{d}", .{cell.real}));
                    }
                },
            }
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, "]}");
}

/// `appendResultJson` into an owned slice.
pub fn resultJsonAlloc(allocator: std.mem.Allocator, result: PgResult) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendResultJson(allocator, &out, result);
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Browser transactions (`tx()` in page scripts)
// ---------------------------------------------------------------------------

/// Sessions pinned by `tx()` calls, keyed by an unguessable id the client
/// echoes back. A session idle too long (its page vanished without commit
/// or rollback) is swept: rolled back and its connection returned.
const TxEntry = struct {
    session: *Session,
    last_used: i96,
};
var tx_mutex: std.Io.Mutex = .init;
var tx_sessions: std.StringHashMapUnmanaged(TxEntry) = .empty;
const tx_idle_timeout_ns: i96 = 120 * std.time.ns_per_s;

fn txNow(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn txSweep(io: std.Io) void {
    const a = std.heap.page_allocator;
    const now = txNow(io);
    var expired: std.ArrayList([]const u8) = .empty;
    tx_mutex.lockUncancelable(io);
    var it = tx_sessions.iterator();
    while (it.next()) |entry| {
        if (now - entry.value_ptr.last_used > tx_idle_timeout_ns) {
            expired.append(a, entry.key_ptr.*) catch {};
        }
    }
    var sessions: std.ArrayList(*Session) = .empty;
    for (expired.items) |key| {
        if (tx_sessions.fetchRemove(key)) |kv| {
            a.free(kv.key);
            sessions.append(a, kv.value.session) catch {};
        }
    }
    tx_mutex.unlock(io);
    expired.deinit(a);
    for (sessions.items) |session| {
        session.end();
        destroySession(session);
    }
    sessions.deinit(a);
}

fn txRegister(io: std.Io, session: *Session) ![]const u8 {
    const a = std.heap.page_allocator;
    var raw: [16]u8 = undefined;
    io.random(&raw);
    var id_buf: [32]u8 = undefined;
    const encoded = std.base64.url_safe.Encoder.encode(&id_buf, &raw);
    const id = try a.dupe(u8, encoded);
    errdefer a.free(id);
    tx_mutex.lockUncancelable(io);
    defer tx_mutex.unlock(io);
    try tx_sessions.put(a, id, .{ .session = session, .last_used = txNow(io) });
    return id;
}

fn txPeek(io: std.Io, id: []const u8) ?*Session {
    tx_mutex.lockUncancelable(io);
    defer tx_mutex.unlock(io);
    const entry = tx_sessions.getPtr(id) orelse return null;
    entry.last_used = txNow(io);
    return entry.session;
}

fn txTake(io: std.Io, id: []const u8) ?*Session {
    tx_mutex.lockUncancelable(io);
    defer tx_mutex.unlock(io);
    const kv = tx_sessions.fetchRemove(id) orelse return null;
    std.heap.page_allocator.free(kv.key);
    return kv.value.session;
}

fn respondDatabaseError(request: *std.http.Server.Request, allocator: std.mem.Allocator, err: anyerror, secure: bool) !void {
    const message = try std.fmt.allocPrint(allocator, "database error: {s}\n", .{@errorName(err)});
    defer allocator.free(message);
    try respondError(allocator, request, secure, .internal_server_error, message);
}

fn respondJsonOk(allocator: std.mem.Allocator, request: *std.http.Server.Request, secure: bool, text: []const u8) !void {
    try security_headers.respond(allocator, request, .ok, text, &.{
        .{ .name = "content-type", .value = "application/json; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    }, secure);
}

/// Answers `POST /_norsa/query`: one round trip to Postgres, typed rows back as
/// `{"rows":[...]}`. Shared by the development and production servers so both
/// use the same database settings and the same JSON shape.
///
/// Access is decided by the caller (`auth.queryAuthorized`): a session is
/// required unless the project sets `QUERY_ALLOW_ANONYMOUS`. On top of that,
/// the browser does not get to choose the SQL freely: only statements present
/// in the project's own sources run (see `loadProjectStatements`), values can
/// only arrive as `$n` parameters, and only one statement per request is
/// accepted. A crafted request therefore cannot read the auth tables or write
/// rows no page asked for.
pub fn respondQueryRequest(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: *std.http.Server.Request,
    max_body: usize,
    secure: bool,
) !void {
    if (isCrossSite(request)) return respondError(allocator, request, secure, .forbidden, "cross-site query rejected\n");

    const body = request_body.readAlloc(allocator, request, max_body) catch |err| switch (err) {
        error.BodyTooLarge => return respondError(allocator, request, secure, .payload_too_large, "query body too large\n"),
        else => return err,
    };
    defer allocator.free(body);

    const parsed = std.json.parseFromSlice(QueryRequest, allocator, body, .{ .ignore_unknown_fields = true }) catch {
        return respondError(allocator, request, secure, .bad_request, "invalid query body\n");
    };
    defer parsed.deinit();

    // Transaction control (`tx()` in page scripts): begin pins a pooled
    // session and answers with its id; commit/rollback end it. Statements
    // carrying `tx_id` below run inside the session instead of checking a
    // connection out per statement, which is what makes the group atomic.
    txSweep(io);
    if (parsed.value.tx) |op| {
        if (std.mem.eql(u8, op, "begin")) {
            const session = checkoutSession(io) catch |err| return respondDatabaseError(request, allocator, err, secure);
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            session.begin(arena_state.allocator()) catch |err| {
                session.end();
                destroySession(session);
                return respondDatabaseError(request, allocator, err, secure);
            };
            const id = txRegister(io, session) catch |err| {
                session.end();
                destroySession(session);
                return respondDatabaseError(request, allocator, err, secure);
            };
            const text = try std.fmt.allocPrint(allocator, "{{\"rows\":[],\"tx\":\"{s}\"}}", .{id});
            defer allocator.free(text);
            return respondJsonOk(allocator, request, secure, text);
        }
        if (std.mem.eql(u8, op, "commit") or std.mem.eql(u8, op, "rollback")) {
            const id = parsed.value.tx_id orelse return respondError(allocator, request, secure, .bad_request, "tx_id required\n");
            const session = txTake(io, id) orelse return respondError(allocator, request, secure, .bad_request, "unknown transaction\n");
            defer {
                session.end();
                destroySession(session);
            }
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            if (std.mem.eql(u8, op, "commit")) {
                session.commit(arena_state.allocator()) catch |err| return respondDatabaseError(request, allocator, err, secure);
            } else {
                session.rollback(arena_state.allocator()) catch |err| return respondDatabaseError(request, allocator, err, secure);
            }
            return respondJsonOk(allocator, request, secure, "{\"rows\":[]}");
        }
        return respondError(allocator, request, secure, .bad_request, "invalid tx operation\n");
    }

    const sql = std.mem.trim(u8, parsed.value.sql, " \t\r\n");
    if (!isRunnableStatement(sql)) {
        return respondError(allocator, request, secure, .bad_request, "query must be a single statement\n");
    }
    if (!statementAllowed(io, allocator, sql)) {
        return respondError(allocator, request, secure, .forbidden, "query is not part of this project\n");
    }

    const params = if (parsed.value.params) |values| values else &[_]std.json.Value{};
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const result = if (parsed.value.tx_id) |id| blk: {
        const session = txPeek(io, id) orelse return respondError(allocator, request, secure, .bad_request, "unknown transaction\n");
        break :blk session.query(arena_state.allocator(), parsed.value.sql, params) catch |err| return respondDatabaseError(request, allocator, err, secure);
    } else pgQuery(io, arena_state.allocator(), parsed.value.sql, params) catch |err| return respondDatabaseError(request, allocator, err, secure);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendResultJson(allocator, &out, result);
    if (parsed.value.tx_id) |id| {
        // Echo the session id so the client knows the statement ran inside
        // its transaction: {"rows":[...],"tx":"…"}.
        _ = out.pop();
        try out.appendSlice(allocator, ",\"tx\":");
        try appendJsonString(allocator, &out, id);
        try out.append(allocator, '}');
    }

    try respondJsonOk(allocator, request, secure, out.items);
}

/// Runs one SQLite statement and reports it in the same shape the Postgres
/// client uses, so the query endpoint, the statement allowlist and the studio
/// do not need a second code path.
fn sqliteQuery(gpa: std.mem.Allocator, sql: []const u8, params: []const std.json.Value) !PgResult {
    const result = sqlite_db.query(gpa, sql, params) catch |err| {
        rememberError(@errorName(err));
        return err;
    };

    const cols = try gpa.alloc(PgCol, result.columns.len);
    for (result.columns, 0..) |name, index| {
        cols[index] = .{ .name = try gpa.dupe(u8, name), .typ = sqliteColumnOid(result, index) };
    }

    const rows = try gpa.alloc(PgRow, result.rows.len);
    for (result.rows, 0..) |row, row_index| {
        const cells = try gpa.alloc(PgCell, row.len);
        for (row, 0..) |value, cell_index| {
            cells[cell_index] = switch (value) {
                .null => .null,
                .integer => |number| .{ .integer = number },
                .real => |number| .{ .real = number },
                .text => |bytes| .{ .text = try gpa.dupe(u8, bytes) },
                .blob => |bytes| .{ .text = try hexAlloc(gpa, bytes) },
            };
        }
        rows[row_index] = cells;
    }
    return .{ .cols = cols, .rows = rows, .changes = result.changes };
}

/// A blob has no JSON representation; showing its bytes as `0x…` keeps the
/// value visible and copyable in the studio instead of dropping it.
fn hexAlloc(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const digits = "0123456789abcdef";
    const out = try gpa.alloc(u8, bytes.len * 2 + 2);
    out[0] = '0';
    out[1] = 'x';
    for (bytes, 0..) |byte, index| {
        out[2 + index * 2] = digits[byte >> 4];
        out[3 + index * 2] = digits[byte & 0x0f];
    }
    return out;
}

/// SQLite columns carry no declared type in a result set, so the first
/// non-NULL value decides which Postgres OID the shared JSON writer reports.
fn sqliteColumnOid(result: sqlite_db.Result, index: usize) u32 {
    for (result.rows) |row| {
        if (index >= row.len) continue;
        return switch (row[index]) {
            .null => continue,
            .integer => 20,
            .real => 701,
            .blob => 17,
            .text => 25,
        };
    }
    return 25;
}

/// Appends `text` as a JSON string literal. Markup characters are escaped as
/// `\uXXXX`, so a value can never terminate a surrounding script tag.
pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '<', '>', '&' => {
                var escaped: [6]u8 = undefined;
                try out.appendSlice(allocator, try std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}));
            },
            else => if (c < 0x20) {
                var escaped: [6]u8 = undefined;
                try out.appendSlice(allocator, try std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}));
            } else try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

test "the TLS hint names the setting that fixes it" {
    var buf: [400]u8 = undefined;
    const named = tlsHint("postgres@127.0.0.1:5432/myapp", &buf);
    try std.testing.expect(std.mem.indexOf(u8, named, "postgres@127.0.0.1:5432/myapp") != null);
    try std.testing.expect(std.mem.indexOf(u8, named, "DB_SSLMODE=disable") != null);

    const bare = tlsHint("", &buf);
    try std.testing.expect(std.mem.indexOf(u8, bare, "DB_SSLMODE=disable") != null);
}

test "a query request without params is valid" {
    const parsed = try std.json.parseFromSlice(
        QueryRequest,
        std.testing.allocator,
        "{\"sql\":\"SELECT 1\"}",
        .{ .ignore_unknown_fields = true },
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("SELECT 1", parsed.value.sql);
    try std.testing.expect(parsed.value.params == null);
}

test "prepared statement names are deterministic per SQL" {
    var buf1: [23]u8 = undefined;
    var buf2: [23]u8 = undefined;
    const a = stmtNameFor("SELECT 1", &buf1);
    const b = stmtNameFor("SELECT 1", &buf2);
    try std.testing.expectEqualStrings(a, b);
    try std.testing.expect(std.mem.startsWith(u8, a, "norsa_"));
    try std.testing.expectEqual(@as(usize, 22), a.len);
    var buf3: [23]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, a, stmtNameFor("SELECT 2", &buf3)));
}

test "a query request can carry a transaction operation" {
    const begun = try std.json.parseFromSlice(
        QueryRequest,
        std.testing.allocator,
        "{\"tx\":\"begin\"}",
        .{ .ignore_unknown_fields = true },
    );
    defer begun.deinit();
    try std.testing.expectEqualStrings("begin", begun.value.tx.?);
    try std.testing.expectEqualStrings("", begun.value.sql);
    try std.testing.expect(begun.value.tx_id == null);

    const stmt = try std.json.parseFromSlice(
        QueryRequest,
        std.testing.allocator,
        "{\"sql\":\"SELECT 1\",\"tx_id\":\"abc\"}",
        .{ .ignore_unknown_fields = true },
    );
    defer stmt.deinit();
    try std.testing.expect(stmt.value.tx == null);
    try std.testing.expectEqualStrings("abc", stmt.value.tx_id.?);
}

test "only a single statement is runnable" {
    try std.testing.expect(isRunnableStatement("SELECT 1"));
    try std.testing.expect(isRunnableStatement("SELECT ';' AS semicolon"));
    try std.testing.expect(isRunnableStatement("SELECT 1;   "));
    try std.testing.expect(!isRunnableStatement("SELECT 1; DROP TABLE todos"));
    try std.testing.expect(!isRunnableStatement("SELECT 1 -- ';\n; DROP TABLE todos"));
    try std.testing.expect(!isRunnableStatement("SELECT 1\x00"));
    try std.testing.expect(!isRunnableStatement("  \n\t "));
}

test "malformed row description frames fail with error.Protocol instead of panicking" {
    try std.testing.expectError(error.Protocol, parseRowDescription(std.testing.allocator, &.{ 0xff, 0xff }));
    try std.testing.expectError(error.Protocol, parseRowDescription(std.testing.allocator, &.{ 0, 1, 'a', 0, 0, 0 }));
    try std.testing.expectError(error.Protocol, parseDataRow(std.testing.allocator, &.{}, &.{ 0xff, 0xff }));
}

test "parameters are encoded as text values, never as SQL" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    // A value that would end a SQL literal is sent as data: the payload is
    // a length followed by the bytes, so the statement text cannot change.
    try appendParam(&out, std.testing.allocator, .{ .string = "it's" });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 4, 'i', 't', '\'', 's' }, out.items);

    out.clearRetainingCapacity();
    try appendParam(&out, std.testing.allocator, .{ .number_string = "12" });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 2, '1', '2' }, out.items);

    out.clearRetainingCapacity();
    try appendParam(&out, std.testing.allocator, .{ .integer = -5 });
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 2, '-', '5' }, out.items);

    out.clearRetainingCapacity();
    try appendParam(&out, std.testing.allocator, .null);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xff, 0xff, 0xff, 0xff }, out.items);
}

test "a parameter is sent as data, never as SQL" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    const attack = "'; DROP TABLE todos; --";
    try appendParam(&out, std.testing.allocator, .{ .string = attack });
    // The statement text is untouched: only the value travels.
    try std.testing.expectEqualSlices(u8, attack, out.items[4..]);

    try std.testing.expectError(error.InvalidParameter, appendParam(&out, std.testing.allocator, .{ .string = "a\x00b" }));
    try std.testing.expectError(error.InvalidParameter, appendParam(&out, std.testing.allocator, .{ .number_string = "1; DROP TABLE todos" }));
    try std.testing.expectError(error.InvalidParameter, appendParam(&out, std.testing.allocator, .{ .number_string = "--" }));
}

test "project sources register the statements the browser may run" {
    var map: std.StringHashMapUnmanaged(void) = .empty;
    defer freeStatements(std.testing.allocator, &map);

    try collectStatements(
        std.testing.allocator,
        &map,
        "const rows = query(\n  \"SELECT id FROM todos WHERE id = $1\", [1]).rows;\n" ++
            "query(\"SELECT * FROM norsa_users\");\n" ++
            "query('DELETE FROM todos WHERE id = $1', [id]);\n",
    );

    try std.testing.expect(map.contains("SELECT id FROM todos WHERE id = $1"));
    try std.testing.expect(map.contains("DELETE FROM todos WHERE id = $1"));
    // A statement nobody wrote in the sources is absent, so it is refused.
    try std.testing.expect(!map.contains("SELECT password_hash FROM norsa_users"));
    // ... but the literal that *was* written is registered, which is the point:
    // the allowlist is what stops a crafted request from inventing SQL.
    try std.testing.expect(map.contains("SELECT * FROM norsa_users"));
}

test "query response strings are escaped as JSON" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try appendJsonString(std.testing.allocator, &out, "a\"b\\c\n</script><b>");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\u003c/script\\u003e\\u003cb\\u003e\"", out.items);
}
