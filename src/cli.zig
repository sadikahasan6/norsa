//! Command-line entry point for Norsa.
//!
//! This module parses user commands, handles `ns dev`, `ns init`, and `ns
//! version`, resolves configuration such as `PORT`, and starts the local
//! development server used to serve `.nsn` pages and static assets.

const std = @import("std");
const build_target = @import("builtin");
const Io = std.Io;
const build_options = @import("build_options");
const router = @import("router.zig");
const template = @import("template.zig");
const styles = @import("styles.zig");
const production = @import("production.zig");
const diagnostic = @import("diagnostic.zig");
const port_owner = @import("port.zig");
const db = @import("db.zig");
const studio = @import("studio.zig");
const auth = @import("auth.zig");
const request_body = @import("body.zig");
const ws = @import("ws.zig");
const bindings = @import("bindings.zig");
const navigation = @import("navigation.zig");
const admin = @import("admin.zig");
const api = @import("api.zig");
const worker_pool_mod = @import("worker_pool.zig");
const imap = @import("imap.zig");
const jobs = @import("jobs.zig");
const storage = @import("storage.zig");
const test_runner = @import("test_runner.zig");
const mail = @import("mail.zig");
const middleware = @import("middleware.zig");
const telemetry = @import("telemetry.zig");
const migrate = @import("migrate.zig");
const prompt = @import("prompt.zig");
const cli_style = @import("cli_style.zig");

const default_port: u16 = 6677;

/// Default SQLite database path when `ns init db` needs one and the project
/// did not supply one. Kept out of the project root so a SQLite scaffold does
/// not clutter the directory with a data file next to the source.
const default_sqlite_path: []const u8 = "db/app.db";

/// `ns serve` binds this unless `--host`, `HOST` in the environment, or `HOST`
/// in `.env` says otherwise. Loopback keeps an unconfigured server local.
const default_host: []const u8 = "127.0.0.1";

/// Where `ns upgrade` finds the newest release version and the install script
/// for this platform. The site publishes both next to the archives.
const update_base_url: []const u8 = "https://sadikahasan6.github.io/norsa";

/// Whether `POST /_norsa/query` accepts requests without a session. Set once at
/// startup from `QUERY_ALLOW_ANONYMOUS`; the dev server has no context struct to
/// carry it, and both servers must enforce the same rule.
var query_allow_anonymous = false;

const CliMode = enum {
    welcome,
    help,
    version,
    upgrade_help,
    upgrade,
    dev_help,
    dev,
    build_help,
    build,
    serve_help,
    serve,
    db_studio_help,
    db_studio,
    db_restore_help,
    db_restore,
    db_migrate_help,
    db_migrate,
    init_help,
    init,
    init_auth_help,
    init_auth,
};

pub fn cliMode(args: []const []const u8) CliMode {
    if (args.len <= 1) return .welcome;
    if (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) return .help;
    if (std.mem.eql(u8, args[1], "version")) return .version;
    if (std.mem.eql(u8, args[1], "upgrade")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .upgrade_help;
        return .upgrade;
    }

    if (std.mem.eql(u8, args[1], "dev")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .dev_help;
        return .dev;
    }
    if (std.mem.eql(u8, args[1], "build")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .build_help;
        return .build;
    }
    if (std.mem.eql(u8, args[1], "serve")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .serve_help;
        return .serve;
    }
    if (std.mem.eql(u8, args[1], "db:restore")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .db_restore_help;
        return .db_restore;
    }
    if (std.mem.eql(u8, args[1], "db:migrate")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .db_migrate_help;
        return .db_migrate;
    }
    if (std.mem.eql(u8, args[1], "db:studio")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .db_studio_help;
        return .db_studio;
    }
    if (std.mem.eql(u8, args[1], "init")) {
        if (args.len > 2 and (std.mem.eql(u8, args[2], "--help") or std.mem.eql(u8, args[2], "-h"))) return .init_help;
        if (args.len > 2 and std.mem.eql(u8, args[2], "auth")) {
            if (args.len > 3 and (std.mem.eql(u8, args[3], "--help") or std.mem.eql(u8, args[3], "-h"))) return .init_auth_help;
            return .init_auth;
        }
        return .init;
    }
    return .help;
}

fn parsePort(value: []const u8) !u16 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (trimmed.len == 0 or trimmed.len > 5) return error.InvalidPort;

    var port: u16 = 0;
    for (trimmed) |byte| {
        if (byte < '0' or byte > '9') return error.InvalidPort;
        const digit: u16 = @as(u16, byte - '0');
        const next = port * 10 + digit;
        if (next > 65535) return error.InvalidPort;
        port = next;
    }

    if (port == 0) return error.InvalidPort;
    return port;
}

fn parseDevPortArgs(args: []const []const u8) !?u16 {
    var selected_port: ?u16 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        var value: []const u8 = undefined;
        if (std.mem.eql(u8, argument, "--port") or std.mem.eql(u8, argument, "-p")) {
            index += 1;
            if (index >= args.len) return error.MissingPort;
            value = args[index];
        } else if (std.mem.startsWith(u8, argument, "--port=")) {
            value = argument["--port=".len..];
        } else {
            return error.UnknownDevOption;
        }

        if (selected_port != null) return error.DuplicatePortOption;
        selected_port = try parsePort(value);
    }
    return selected_port;
}

/// Options of `ns dev`: the port and the address to bind, so a phone on the
/// same network can reach the development server.
const DevArgs = struct {
    port: ?u16 = null,
    host: ?[]const u8 = null,
    /// `--open`: open the dev url in the browser once the server listens.
    open: bool = false,
};

fn parseDevArgs(args: []const []const u8) !DevArgs {
    var parsed = DevArgs{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (std.mem.eql(u8, argument, "--port") or std.mem.eql(u8, argument, "-p")) {
            index += 1;
            if (index >= args.len) return error.MissingPort;
            if (parsed.port != null) return error.DuplicatePortOption;
            parsed.port = try parsePort(args[index]);
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--port=")) {
            if (parsed.port != null) return error.DuplicatePortOption;
            parsed.port = try parsePort(argument["--port=".len..]);
            continue;
        }
        if (std.mem.eql(u8, argument, "--host")) {
            index += 1;
            if (index >= args.len) return error.MissingHost;
            if (parsed.host != null) return error.DuplicateHostOption;
            parsed.host = try hostArg(args[index]);
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--host=")) {
            if (parsed.host != null) return error.DuplicateHostOption;
            parsed.host = try hostArg(argument["--host=".len..]);
            continue;
        }
        if (std.mem.eql(u8, argument, "--open")) {
            parsed.open = true;
            continue;
        }
        return error.UnknownDevOption;
    }
    return parsed;
}

/// Options of `ns serve`. The production server can be told which address to
/// bind, so a container can listen on `0.0.0.0`.
const ServeArgs = struct {
    port: ?u16 = null,
    host: ?[]const u8 = null,
    /// `ns serve --static`: serve the self-contained `dist-static/` build.
    static_site: bool = false,
    /// `--base /norsa`: serve the bundle under a base path instead of the
    /// root. Without the flag a static build uses the base it was made
    /// with, from `dist-static/.norsa-base`.
    base: ?[]const u8 = null,
};

fn parseServeArgs(args: []const []const u8) !ServeArgs {
    var parsed = ServeArgs{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];

        if (std.mem.eql(u8, argument, "--port") or std.mem.eql(u8, argument, "-p")) {
            index += 1;
            if (index >= args.len) return error.MissingPort;
            if (parsed.port != null) return error.DuplicatePortOption;
            parsed.port = try parsePort(args[index]);
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--port=")) {
            if (parsed.port != null) return error.DuplicatePortOption;
            parsed.port = try parsePort(argument["--port=".len..]);
            continue;
        }

        if (std.mem.eql(u8, argument, "--host")) {
            index += 1;
            if (index >= args.len) return error.MissingHost;
            if (parsed.host != null) return error.DuplicateHostOption;
            parsed.host = try hostArg(args[index]);
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--host=")) {
            if (parsed.host != null) return error.DuplicateHostOption;
            parsed.host = try hostArg(argument["--host=".len..]);
            continue;
        }

        if (std.mem.eql(u8, argument, "--static")) {
            parsed.static_site = true;
            continue;
        }

        if (std.mem.eql(u8, argument, "--base")) {
            index += 1;
            if (index >= args.len) return error.MissingBase;
            if (parsed.base != null) return error.DuplicateBaseOption;
            parsed.base = try baseArg(args[index]);
            continue;
        }
        if (std.mem.startsWith(u8, argument, "--base=")) {
            if (parsed.base != null) return error.DuplicateBaseOption;
            parsed.base = try baseArg(argument[7..]);
            continue;
        }

        return error.UnknownServeOption;
    }
    return parsed;
}

/// Trims the quoting a shell or `.env` style value may carry; an empty base
/// is refused so `--base` can never stand for "somewhere" by accident.
fn baseArg(value: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (trimmed.len == 0) return error.MissingBase;
    return trimmed;
}

/// One base path (leading `/`, no trailing `/`), trimmed of shell or `.env`
/// style quoting. Null when the bytes do not form one.
fn trimmedPathSlice(raw: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\"'");
    var end = trimmed.len;
    while (end > 1 and trimmed[end - 1] == '/') end -= 1;
    if (trimmed.len == 0 or trimmed[0] != "/"[0] or end == 0) return null;
    return trimmed[0..end];
}

/// The base a static build was made for, from the `.norsa-base` line
/// `ns build --static --base <path>` wrote beside its output. Null when the
/// build carries no marker (older builds, root builds) or on a read error.
fn readStaticBaseMarkerAlloc(io: std.Io, allocator: std.mem.Allocator, dist_dir: []const u8) ?[]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, dist_dir, .{}) catch return null;
    defer dir.close(io);
    const bytes = dir.readFileAlloc(io, ".norsa-base", allocator, .limited(256)) catch return null;
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n\"'");
    if (trimmed.len == 0 or trimmed[0] != "/"[0]) return null;
    if (trimmed.len == bytes.len) return bytes;
    const out = allocator.dupe(u8, trimmed) catch {
        allocator.free(bytes);
        return null;
    };
    allocator.free(bytes);
    return out;
}

/// The ask `ns build --static` opens on a terminal: it explains why the
/// question exists and answers with the root when the line comes back empty.
fn askStaticBasePath(io: std.Io, buf: []u8) ?[]const u8 {
    while (true) {
        std.debug.print(
            "\x1b[2mGitHub Pages serves a repo under /repo-name, so a static site deployed there needs its urls restated.\x1b[0m\n",
            .{},
        );
        const answer = prompt.input(io, "Base path the site will be served from (e.g. /norsa)", "/", buf) catch return null;
        const raw = answer orelse return null;
        if (trimmedPathSlice(raw)) |chosen| return chosen;
        std.debug.print("\x1b[31mBase paths start with / and end without one. Try again, or press enter for /\x1b[0m\n", .{});
    }
}

/// Trims the quoting a shell or `.env` style value may carry and rejects an
/// empty address, so `--host` can never bind "somewhere" by accident.
fn hostArg(value: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (trimmed.len == 0) return error.MissingHost;
    return trimmed;
}

/// Value of `key` in the nearest `.env` (or `asset/.env`) walking up from the
/// working directory. The value is trimmed and unquoted; null when no file
/// defines it.
fn readEnvFileValue(io: std.Io, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);

    var directory: []const u8 = cwd;
    const env_paths = [_][]const u8{ "asset/.env", ".env" };
    while (true) {
        for (env_paths) |env_path| {
            if (try readEnvPathValue(io, allocator, directory, env_path, key)) |value| return value;
        }
        directory = std.fs.path.dirname(directory) orelse return null;
    }
}

fn readEnvPathValue(io: std.Io, allocator: std.mem.Allocator, directory: []const u8, path: []const u8, key: []const u8) !?[]u8 {
    var dir = try std.Io.Dir.openDirAbsolute(io, directory, .{});
    defer dir.close(io);
    const contents = dir.readFileAlloc(io, path, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, trimmed, '=');
        const name = std.mem.trim(u8, parts.next() orelse continue, " \t");
        if (!std.mem.eql(u8, name, key)) continue;
        const raw_value = parts.next() orelse return null;
        return try allocator.dupe(u8, std.mem.trim(u8, raw_value, " \t\r\"'"));
    }
    return null;
}

fn readEnvFilePort(io: std.Io, allocator: std.mem.Allocator) !?u16 {
    const value = (try readEnvFileValue(io, allocator, "PORT")) orelse return null;
    return @as(?u16, try parsePort(value));
}

/// The value of `key` in the process environment, or null when it is unset.
fn getEnv(init: std.process.Init, key: []const u8) ?[]const u8 {
    // The entry point already built this map, and unlike `Environ.getPosix` it
    // also exists on Windows, where the environment is WTF-16 encoded.
    return init.environ_map.get(key);
}

/// An exported variable wins over the project's `.env`, which wins over
/// `fallback` — the order the help text promises for `PORT`.
fn resolveEnv(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, key: []const u8, fallback: []const u8) ![]const u8 {
    if (getEnv(init, key)) |raw| return raw;
    return (try readEnvFileValue(io, allocator, key)) orelse fallback;
}

/// The Postgres connection the dev server uses for `query(sql, params)`.
const DbSettings = struct {
    engine: db.Engine = .postgres,
    host: []const u8,
    port: u16,
    database: []const u8,
    user: []const u8,
    password: []const u8,
    /// `DB_SSLMODE`: TLS with `require` (the default), verified TLS with
    /// `verify-full`, or plain TCP with `disable`.
    ssl_mode: db.SslMode = .require,
    /// `DB_SSLROOTCERT`: the CA file `verify-full` verifies the server
    /// against, instead of the system CA bundle.
    ssl_root: ?[]const u8 = null,
    /// `DB_POOL`: how many Postgres connections the pool may open
    /// (clamped 1..64, default 8). Ignored on SQLite.
    pool: usize = 8,
    /// `NORSA_SQLITE_TIMING`: per-write clone/encode timing report on
    /// SQLite (diagnostics for write latency). Off by default.
    sqlite_timing: bool = false,
};

fn defaultDbSettings() DbSettings {
    return .{
        .host = "127.0.0.1",
        .port = 5432,
        .database = "myapp",
        .user = "postgres",
        .password = "",
        .ssl_mode = .require,
    };
}

/// Whether automatic safe copies stay on: `DB_BACKUPS=off` (exported or in
/// `.env`) turns them off; anything else, unset included, keeps them on.
fn dbBackupsWantedFromEnv(io: std.Io) bool {
    // ponytail: read .env only; exported env is read in `run` and passed via
    // the cached value below. ponytail ceiling: exported DB_BACKUPS=off under
    // `ns serve`/standalone needs main.zig plumbing; .env covers the shop.
    var buf: [1024]u8 = undefined;
    _ = &buf;
    const value = readEnvFileValue(io, std.heap.page_allocator, "DB_BACKUPS") catch return true;
    if (value) |raw| {
        defer std.heap.page_allocator.free(raw);
        const trimmed = std.mem.trim(u8, raw, " \t\r\n\"'");
        return !std.ascii.eqlIgnoreCase(trimmed, "off") and !std.ascii.eqlIgnoreCase(trimmed, "false") and !std.mem.eql(u8, trimmed, "0");
    }
    return true;
}

/// Puts the newest automatic backup copy back over the live SQLite file.
///
/// Safe by construction: the copy must decode first, the current live file
/// (when it opens) is kept aside as `*.pre-restore`, stray `-wal`/`-journal`
/// sidecars are removed so they cannot overlay the restored image, and a
/// plain copy-back is used so a running server picks the file up on its next
/// query (its change-counter check reloads newer images).
fn runDbRestore(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const settings = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    if (settings.engine != .sqlite) {
        std.debug.print("db:restore only works with SQLite. `ns db:restore` does nothing for Postgres.\n", .{});
        std.process.exit(2);
    }
    const live_path = settings.database;
    const parent = std.fs.path.dirname(live_path) orelse "";
    const backup_dir = if (parent.len == 0) try allocator.dupe(u8, "backups") else try std.fmt.allocPrint(allocator, "{s}/backups", .{parent});
    defer allocator.free(backup_dir);

    var backup_files = std.ArrayList([]const u8).empty;
    defer {
        for (backup_files.items) |name| allocator.free(name);
        backup_files.deinit(allocator);
    }
    var bdir = std.Io.Dir.cwd().openDir(io, backup_dir, .{ .iterate = true }) catch {
        std.debug.print("No backup copies found in {s}.\n", .{backup_dir});
        std.process.exit(1);
    };
    defer bdir.close(io);
    var entries = bdir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "azmayn-") or !std.mem.endsWith(u8, entry.name, ".db")) continue;
        const stamp = entry.name[8 .. entry.name.len - 3];
        _ = std.fmt.parseInt(i64, stamp, 10) catch continue;
        try backup_files.append(allocator, try allocator.dupe(u8, entry.name));
    }
    if (backup_files.items.len == 0) {
        std.debug.print("No backup copies found in {s}.\n", .{backup_dir});
        std.process.exit(1);
    }
    std.mem.sort([]const u8, backup_files.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    const newest = backup_files.items[backup_files.items.len - 1];
    const newest_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ backup_dir, newest });
    defer allocator.free(newest_path);

    // The copy must decode, or it can never be a good state.
    const copy_bytes = std.Io.Dir.cwd().readFileAlloc(io, newest_path, allocator, .limited(256 * 1024 * 1024)) catch {
        std.debug.print("Cannot read the newest backup copy {s}.\n", .{newest_path});
        std.process.exit(1);
    };
    defer allocator.free(copy_bytes);
    const sqliteImage = @import("sqlite/storage/sqlite_image.zig");
    var decoded = sqliteImage.decode(allocator, copy_bytes) catch {
        std.debug.print("The newest backup copy {s} does not open. Nothing was changed.\n", .{newest_path});
        std.process.exit(1);
    };
    defer decoded.deinit();

    // Keep the current live file aside, so a restore can itself be undone.
    if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    if (std.Io.Dir.cwd().readFileAlloc(io, live_path, allocator, .limited(256 * 1024 * 1024))) |live_bytes| {
        defer allocator.free(live_bytes);
        const aside = try std.fmt.allocPrint(allocator, "{s}.pre-restore", .{live_path});
        defer allocator.free(aside);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = aside, .data = live_bytes }) catch {};
        std.debug.print("Current database kept aside as {s}.\n", .{aside});
    } else |_| {}

    var atomic = std.Io.Dir.cwd().createFileAtomic(io, live_path, .{ .replace = true }) catch {
        std.debug.print("Cannot write {s}. Is a server still running? Stop it first, then run `ns db:restore` again.\n", .{live_path});
        std.process.exit(1);
    };
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, copy_bytes) catch {
        std.debug.print("Cannot write {s}. Nothing was changed.\n", .{live_path});
        std.process.exit(1);
    };
    atomic.replace(io) catch {
        std.debug.print("Cannot replace {s}. Nothing was changed.\n", .{live_path});
        std.process.exit(1);
    };
    // Stray sidecars would overlay the restored image on the next open.
    const journal_path = try std.fmt.allocPrint(allocator, "{s}-journal", .{live_path});
    defer allocator.free(journal_path);
    const wal_path = try std.fmt.allocPrint(allocator, "{s}-wal", .{live_path});
    defer allocator.free(wal_path);
    std.Io.Dir.cwd().deleteFile(io, journal_path) catch {};
    std.Io.Dir.cwd().deleteFile(io, wal_path) catch {};
    std.debug.print("\x1b[32mRestored {s} from {s}.\x1b[0m\n", .{ live_path, newest_path });
}

/// Points the process at the configured database: a SQLite file when the
/// project asked for one, Postgres otherwise.
fn applyDbSettings(io: std.Io, settings: DbSettings) !void {
    if (settings.engine == .sqlite) {
        db.setSqliteTimingEnabled(settings.sqlite_timing);
        return db.initSqlite(io, settings.database, dbBackupsWantedFromEnv(io));
    }
    db.setPoolMax(io, settings.pool);
    return db.initAddress(
        settings.host,
        settings.port,
        settings.database,
        settings.user,
        settings.password,
        settings.ssl_mode,
        settings.ssl_root,
    );
}

/// A `DB_DATABASE` that names a SQLite file is a SQLite request even without
/// `DB_ENGINE`, so a project only has to set one variable.
fn looksLikeSqliteFile(value: []const u8) bool {
    const suffixes = [_][]const u8{ ".db", ".sqlite", ".sqlite3" };
    for (suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(value, suffix)) return true;
    }
    return false;
}

/// The value of `key` when the project actually sets it. Empty is treated as
/// unset, so `DB_PASSWORD=` on its own does not turn the database on.
fn envSetting(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    if (getEnv(init, key)) |raw| {
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len > 0) return value;
    }
    if (try readEnvFileValue(io, allocator, key)) |value| {
        if (value.len > 0) return value;
    }
    return null;
}

/// A value folded into a file name: letters, digits, `_` and `.` survive,
/// runs of anything else become one `-`, and the result never ends in `-`
/// or `.`. Empty input answers `norsa-server`.
fn fileSafeNameAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var dashed = false;
    for (std.mem.trim(u8, raw, " \t\r\n\"'")) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.') {
            try out.append(allocator, c);
            dashed = false;
        } else if (!dashed and out.items.len > 0) {
            try out.append(allocator, '-');
            dashed = true;
        }
    }
    while (out.items.len > 0 and (out.items[out.items.len - 1] == '-' or out.items[out.items.len - 1] == '.')) _ = out.pop();
    var lead: usize = 0;
    while (lead < out.items.len and (out.items[lead] == '-' or out.items[lead] == '.')) lead += 1;
    if (lead > 0) {
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - lead], out.items[lead..]);
        out.shrinkRetainingCapacity(out.items.len - lead);
    }
    if (out.items.len == 0) return allocator.dupe(u8, "norsa-server");
    return out.toOwnedSlice(allocator);
}

/// Changes the process working directory so the scaffold below writes into the
/// new project folder with all its existing cwd-relative code.
fn changeWorkingDir(allocator: std.mem.Allocator, path: []const u8) !void {
    if (build_target.os.tag == .windows) {
        const windows = std.os.windows;
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
        defer allocator.free(wide);
        const set_current_directory = struct {
            extern "kernel32" fn SetCurrentDirectoryW(path: [*:0]const u16) callconv(.winapi) windows.BOOL;
        }.SetCurrentDirectoryW;
        if (!set_current_directory(wide).toBool()) return error.CannotChangeDirectory;
        return;
    }
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    defer allocator.free(path_z);
    @memcpy(path_z, path);
    if (std.c.chdir(path_z) != 0) return error.CannotChangeDirectory;
}

/// The name of the project: `APP_NAME` from the environment or `.env`, folded
/// into a file name. `norsa-server` when the project sets none, so existing
/// projects keep the name their scripts expect.
fn standaloneNameAlloc(allocator: std.mem.Allocator, init: std.process.Init) ![]u8 {
    const raw = (envSetting(init, init.io, allocator, "APP_NAME") catch null) orelse "norsa-server";
    return fileSafeNameAlloc(allocator, raw);
}

/// The database settings, or null when neither the environment nor a `.env`
/// file sets any `DB_*` value: that is what tells `dev` the project did not
/// ask for a database, so it shows no notice and skips the connection probe.
fn resolveDbSettings(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) !?DbSettings {
    const engine_setting = try envSetting(init, io, allocator, "DB_ENGINE");
    const connection_setting = try envSetting(init, io, allocator, "DB_CONNECTION");
    const host = try envSetting(init, io, allocator, "DB_HOST");
    const port = try envSetting(init, io, allocator, "DB_PORT");
    const database = try envSetting(init, io, allocator, "DB_DATABASE");
    const user = try envSetting(init, io, allocator, "DB_USERNAME");
    const password = try envSetting(init, io, allocator, "DB_PASSWORD");
    const ssl_mode = try envSetting(init, io, allocator, "DB_SSLMODE");
    const ssl_root = try envSetting(init, io, allocator, "DB_SSLROOTCERT");
    if (engine_setting == null and connection_setting == null and host == null and port == null and database == null and user == null and password == null) return null;

    const defaults = defaultDbSettings();
    const engine_value = engine_setting orelse connection_setting;
    const sqlite = if (engine_value) |value|
        std.ascii.eqlIgnoreCase(value, "sqlite") or std.ascii.eqlIgnoreCase(value, "sqlite3")
    else if (database) |value|
        looksLikeSqliteFile(value)
    else
        false;
    return .{
        .engine = if (sqlite) .sqlite else .postgres,
        .host = host orelse defaults.host,
        .port = if (port) |value| (parsePort(value) catch defaults.port) else defaults.port,
        .database = database orelse defaults.database,
        .user = user orelse defaults.user,
        .password = password orelse defaults.password,
        .ssl_mode = if (ssl_mode) |value| parseSslMode(value) else defaults.ssl_mode,
        .ssl_root = ssl_root,
        .pool = if (try envSetting(init, io, allocator, "DB_POOL")) |value|
            std.math.clamp(std.fmt.parseInt(usize, value, 10) catch defaults.pool, 1, 64)
        else
            defaults.pool,
        .sqlite_timing = if (try envSetting(init, io, allocator, "NORSA_SQLITE_TIMING")) |value|
            !(value.len == 1 and value[0] == '0')
        else
            false,
    };
}

/// MAIL_* settings, or null when the project sets none: `mail(...)` from the
/// browser then answers `MailNotConfigured` instead of pretending to send.
fn resolveMailSettings(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) !?mail.Settings {
    const host = try envSetting(init, io, allocator, "MAIL_HOST");
    const port = try envSetting(init, io, allocator, "MAIL_PORT");
    const encryption_value = try envSetting(init, io, allocator, "MAIL_ENCRYPTION");
    const username = try envSetting(init, io, allocator, "MAIL_USERNAME");
    const password = try envSetting(init, io, allocator, "MAIL_PASSWORD");
    const from = try envSetting(init, io, allocator, "MAIL_FROM");
    const insecure_value = try envSetting(init, io, allocator, "MAIL_INSECURE");
    if (host == null and port == null and encryption_value == null and username == null and
        password == null and from == null and insecure_value == null) return null;
    const encryption = if (encryption_value) |text| mail.parseEncryption(text) else .none;
    return .{
        .host = host orelse "127.0.0.1",
        .port = if (port) |text| (parsePort(text) catch mail.defaultPort(encryption)) else mail.defaultPort(encryption),
        .encryption = encryption,
        .username = username,
        .password = password,
        .from = from orelse "Norsa <norsa@localhost>",
        .insecure = if (insecure_value) |text| std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true") else false,
    };
}

/// Hands the mail settings and the `mail(...)` allowlist to the mail module.
fn setupMail(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    if (resolveMailSettings(init, io, allocator) catch null) |settings| mail.configure(settings);
    auth.site_url = envSetting(init, io, allocator, "SITE_URL") catch null;
    loadMailAllowlist(io, allocator);
}

fn loadMailAllowlist(io: std.Io, allocator: std.mem.Allocator) void {
    mail.loadProjectStatements(io, allocator) catch |err| std.debug.print("mail allowlist: {}\n", .{err});
}

/// STORAGE_* (and S3_* when the driver is s3) for uploaded files.
fn setupStorage(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const get = struct {
        fn value(i: std.process.Init, io_: std.Io, a: std.mem.Allocator, key: []const u8) ?[]const u8 {
            return envSetting(i, io_, a, key) catch null;
        }
    }.value;
    const driver_value = get(init, io, allocator, "STORAGE_DRIVER") orelse "local";
    const limit = if (get(init, io, allocator, "STORAGE_MAX_BYTES")) |text|
        (std.fmt.parseInt(usize, text, 10) catch storage.default_max_bytes)
    else
        storage.default_max_bytes;
    storage.configure(.{
        .driver = if (std.ascii.eqlIgnoreCase(driver_value, "s3")) .s3 else .local,
        .path = get(init, io, allocator, "STORAGE_PATH") orelse storage.default_path,
        .max_bytes = std.math.clamp(limit, 1024, 512 * 1024 * 1024),
        .max_dimension = if (get(init, io, allocator, "STORAGE_MAX_DIMENSION")) |text|
            @intCast(std.math.clamp(std.fmt.parseInt(u32, text, 10) catch 8000, 64, 100000))
        else
            8000,
        .s3_endpoint = get(init, io, allocator, "S3_ENDPOINT") orelse "",
        .s3_bucket = get(init, io, allocator, "S3_BUCKET") orelse "",
        .s3_region = get(init, io, allocator, "S3_REGION") orelse "us-east-1",
        .s3_access_key = get(init, io, allocator, "S3_ACCESS_KEY") orelse "",
        .s3_secret_key = get(init, io, allocator, "S3_SECRET_KEY") orelse "",
    });
}

/// MIDDLEWARE_* settings for the native middleware chain.
fn setupMiddleware(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const truthy = struct {
        fn is(value: []const u8) bool {
            return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        }
    }.is;
    const maintenance = if (envSetting(init, io, allocator, "MIDDLEWARE_MAINTENANCE") catch null) |value| truthy(value) else false;
    var allow: std.ArrayListUnmanaged([]const u8) = .empty;
    if (envSetting(init, io, allocator, "MIDDLEWARE_MAINTENANCE_ALLOW") catch null) |text| {
        var items = std.mem.splitScalar(u8, text, ',');
        while (items.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t");
            if (trimmed.len > 0) allow.append(allocator, trimmed) catch {};
        }
    }
    middleware.configure(.{
        .maintenance = maintenance,
        .maintenance_allow = allow.items,
        .redirect_host = envSetting(init, io, allocator, "MIDDLEWARE_REDIRECT_HOST") catch null,
    });
}

/// METRICS / METRICS_TOKEN / LOG_FORMAT for the telemetry slice.
fn setupTelemetry(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const truthy = struct {
        fn is(value: []const u8) bool {
            return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        }
    }.is;
    const enabled = if (envSetting(init, io, allocator, "METRICS") catch null) |value| truthy(value) else false;
    const json_logs = if (envSetting(init, io, allocator, "LOG_FORMAT") catch null) |value|
        std.ascii.eqlIgnoreCase(value, "json")
    else
        false;
    telemetry.configure(.{
        .enabled = enabled,
        .token = envSetting(init, io, allocator, "METRICS_TOKEN") catch null,
        .json_logs = json_logs,
    }, io);
}

/// Appends `text` as a JSON string literal. `<`, `>` and `&` are escaped so a
/// database error containing markup (or `</script>`) can never end the script
/// tag the notice travels in.
fn appendJsonString(out: *std.ArrayList(u8), allocator: std.mem.Allocator, text: []const u8) !void {
    try out.append(allocator, '"');
    for (text) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n', '\r', '\t' => try out.append(allocator, ' '),
            '<', '>', '&' => {
                var escaped: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&escaped, "\\u{x:0>4}", .{c}) catch unreachable;
                try out.appendSlice(allocator, &escaped);
            },
            else => if (c < 0x20) try out.append(allocator, ' ') else try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

fn dbNoticeJsonAlloc(allocator: std.mem.Allocator, connected: bool, message: []const u8, size: ?u64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, if (connected) "{\"ok\":true,\"info\":" else "{\"ok\":false,\"error\":");
    try appendJsonString(&out, allocator, message);
    if (size) |bytes| {
        var num_buf: [24]u8 = undefined;
        const num = std.fmt.bufPrint(&num_buf, "{d}", .{bytes}) catch unreachable;
        try out.appendSlice(allocator, ",\"size\":");
        try out.appendSlice(allocator, num);
    }
    try out.append(allocator, '}');
    return try out.toOwnedSlice(allocator);
}

/// The size in bytes of the SQLite file, when it is on disk: null for a
/// missing file, so the toolbar can show the size without ever inventing one.
fn sqliteFileSize(io: std.Io, path: []const u8) ?u64 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return stat.size;
}

/// The address the database messages name: "user@host:port/database" for
/// Postgres, the file for SQLite, into `buf`.
fn dbWhere(settings: DbSettings, buf: []u8) []const u8 {
    if (settings.engine == .sqlite) return settings.database;
    return std.fmt.bufPrint(buf, "{s}@{s}:{d}/{s}", .{ settings.user, settings.host, settings.port, settings.database }) catch settings.database;
}

/// Probes the configured database once and returns the notice the development
/// client shows in the page corner: the address that answered, or the reason
/// it did not.
fn dbNoticeAlloc(io: std.Io, allocator: std.mem.Allocator, settings: DbSettings) ![]const u8 {
    var where_buf: [240]u8 = undefined;
    const where = dbWhere(settings, &where_buf);

    var detail_buf: [400]u8 = undefined;
    const failure: ?[]const u8 = blk: {
        if (settings.engine == .postgres) {
            if (std.Io.net.IpAddress.parse(settings.host, settings.port)) |_| {} else |err| {
                break :blk std.fmt.bufPrint(&detail_buf, "{s} is not a usable address ({s})", .{ where, @errorName(err) }) catch @errorName(err);
            }
        }
        db.probe(io) catch |err| {
            break :blk if (err == error.TlsUnsupported)
                db.tlsHint(where, &detail_buf)
            else if (db.last_error.len > 0)
                db.last_error
            else
                std.fmt.bufPrint(&detail_buf, "{s} — {s}", .{ where, @errorName(err) }) catch @errorName(err);
        };
        break :blk null;
    };

    return dbNoticeJsonAlloc(allocator, failure == null, failure orelse where, if (settings.engine == .sqlite) sqliteFileSize(io, settings.database) else null);
}

var db_probe_mutex: std.Io.Mutex = .init;
var db_probe_ready = false;
var db_probe_ok = false;
var db_probe_at_ms: i64 = 0;
const db_probe_ttl_ms: i64 = 2000;

/// Whether the database answers right now, for the reload poll's third
/// field. A probe is a full Postgres round trip (or a SQLite open), far too
/// dear every 300 ms, so the result is cached for two seconds: the toolbar
/// still flips within a couple of seconds of the database stopping or
/// returning, which is the freshness the Database tab promises. Callers
/// only ask when a database is configured (`db_notice_settings` non-null).
fn dbStatusOk(io: std.Io, allocator: std.mem.Allocator) bool {
    const settings = db_notice_settings orelse return true;
    db_probe_mutex.lockUncancelable(io);
    defer db_probe_mutex.unlock(io);
    const now_ms: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
    if (db_probe_ready and now_ms - db_probe_at_ms < db_probe_ttl_ms) return db_probe_ok;
    const notice = dbNoticeAlloc(io, allocator, settings) catch return db_probe_ready and db_probe_ok;
    defer allocator.free(notice);
    db_probe_ok = std.mem.startsWith(u8, notice, "{\"ok\":true");
    db_probe_ready = true;
    db_probe_at_ms = now_ms;
    return db_probe_ok;
}

/// `true` for the usual ways of writing "on" (`1`, `true`, `yes`, `on`,
/// case-insensitively); everything else, an unset variable included, is `false`.
fn truthySetting(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    const on = [_][]const u8{ "1", "true", "yes", "on" };
    for (on) |spelling| {
        if (std.ascii.eqlIgnoreCase(trimmed, spelling)) return true;
    }
    return false;
}

/// The TLS setting `DB_SSLMODE` asks for, spelled like psql's. An unknown
/// value keeps TLS on without certificate verification: the safe default.
fn parseSslMode(value: []const u8) db.SslMode {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "disable")) return .disable;
    if (std.ascii.eqlIgnoreCase(trimmed, "verify-full") or
        std.ascii.eqlIgnoreCase(trimmed, "verify_full")) return .verify_full;
    return .require;
}

/// Whether `x-forwarded-proto` may be trusted when deciding the session
/// cookie's `Secure` flag. Off unless the deployment opts in with
/// `TRUST_PROXY_PROTO=1`, because the header is written by the client: without
/// a TLS proxy in front, any caller could otherwise decide that its own cookie
/// is `Secure` and lose its session on the next plain-HTTP request.
fn resolveTrustProxyProto(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) !bool {
    const value = (try envSetting(init, io, allocator, "TRUST_PROXY_PROTO")) orelse return false;
    return truthySetting(value);
}

/// Whether `POST /_norsa/query` may run without a session. Off unless the
/// project opts out with `QUERY_ALLOW_ANONYMOUS=1`: the endpoint executes the
/// project's SQL with the server's database identity, so anyone who can reach
/// the port would otherwise be able to run every registered statement.
fn resolveQueryAllowAnonymous(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, default_value: bool) !bool {
    const value = (try envSetting(init, io, allocator, "QUERY_ALLOW_ANONYMOUS")) orelse return default_value;
    return truthySetting(value);
}

/// The port `dev` and `serve` bind: `--port`, then `PORT` in the environment,
/// then `PORT` in `.env`, then `default_port`.
///
/// A configured value that is not a port stops the command with the value and
/// where it came from named. Propagating the parse error instead would print
/// only `error: InvalidPort`, which says nothing about a value inherited from
/// the shell (an exported `PORT=0` is a common default) or found in `.env`.
fn resolvePort(init: std.process.Init, io: std.Io, cli_port: ?u16) !u16 {
    if (cli_port) |port| return port;

    if (getEnv(init, "PORT")) |raw| {
        return parsePort(raw) catch exitInvalidPort("the PORT environment variable", raw);
    }

    const from_env_file = readEnvFilePort(io, std.heap.page_allocator) catch |err| switch (err) {
        error.InvalidPort => exitInvalidPort("PORT in .env", ""),
        else => return err,
    };
    if (from_env_file) |value| return value;

    return default_port;
}

/// Reports an unusable configured port and stops. The message names the source
/// so the value can be found: an empty message body means the value is in a
/// file rather than in the environment.
fn exitInvalidPort(source: []const u8, value: []const u8) noreturn {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (trimmed.len == 0) {
        std.debug.print(
            "Empty port in {s}. Use a number from 1 to 65535, or remove it to use the default {d}.\n",
            .{ source, default_port },
        );
    } else {
        std.debug.print(
            "Invalid port \"{s}\" in {s}. Use a number from 1 to 65535.\n",
            .{ trimmed, source },
        );
    }
    std.process.exit(2);
}

/// The address `ns serve` binds to: `--host`, then `HOST` in the environment,
/// then `HOST` in `.env`, then loopback — the same order `PORT` uses. Only a
/// literal IP address is accepted: `IpAddress.parse` does not resolve
/// hostnames, so a name fails at startup with the value named instead of
/// silently binding somewhere unintended.
fn resolveHost(init: std.process.Init, io: std.Io, cli_host: ?[]const u8) ![]const u8 {
    if (cli_host) |host| return host;

    const configured = try resolveEnv(init, io, std.heap.page_allocator, "HOST", default_host);
    const trimmed = std.mem.trim(u8, configured, " \t\r\n\"'");
    return if (trimmed.len == 0) default_host else trimmed;
}

fn printWelcome() !void {
    std.debug.print("Welcome to \x1b[32mNorsa CLI\x1b[0m v{s}\nRun ns --help for help\n", .{build_options.version});
}

fn printHelp() !void {
    std.debug.print(
        "\x1b[32mNorsa\x1b[0m v{s} is a framework for building web applications.\n" ++
            "Usage: ns <command> [flags]\n" ++
            "\x1b[34mCommands:\x1b[0m\n" ++
            "  dev           Start the development server\n" ++
            "  build         Build a production bundle into dist/\n" ++
            "  serve         Serve the production bundle from dist/\n" ++
            "  db:studio     Browse and query the project database in the browser\n" ++
            "  db:restore    Put back the newest automatic backup copy (SQLite)\n" ++
            "  db:migrate    Apply pending migrations from migrations/\n" ++
            "  mail:test     Send a test email through the MAIL_* settings\n" ++
            "  mail:read     List or print mail from an IMAP folder\n" ++
            "  test          Run the project's HTTP tests (test/*.test)\n" ++
            "  jobs:work     Run pending background jobs (--once, --queue <name>)\n" ++
            "  jobs:list     Show the newest background jobs\n" ++
            "  jobs:schedule Manage recurring (cron) job entries\n" ++
            "  jobs:retry    Requeue a failed or finished job by id\n" ++
            "  create        Create a project in a new folder (ns create my-app)\n" ++
            "  role          Manage roles and permissions (ns role --help)\n" ++
            "  init          Create a project in place (ns init db, ns init auth, ns init data configure it)\n" ++
            "  upgrade       Download and install the newest Norsa release\n" ++
            "  version       Show the Norsa version\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for ns or a command\n",
        .{build_options.version},
    );
}

fn printUpgradeHelp() !void {
    std.debug.print(
        "\x1b[32mDownload and install the newest Norsa release.\x1b[0m\n" ++
            "Usage: ns upgrade\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Asks the Norsa site for the newest release version. When it is\n" ++
            "  newer than the installed v{s}, the install script for this\n" ++
            "  platform runs and replaces the CLI. When the installed version\n" ++
            "  is current, nothing changes.\n" ++
            "  Needs curl on Linux and macOS, or PowerShell on Windows.\n" ++
            "\x1b[34mServer:\x1b[0m\n" ++
            "  {s}/version and {s}/install.sh\n",
        .{ build_options.version, update_base_url, update_base_url },
    );
}

/// Reads one dotted version number, like the `5` in `0.0.5`. Anything else
/// counts as zero, so a suffix such as `0.0.6-beta` still compares by number.
fn versionPart(text: []const u8) u64 {
    var value: u64 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') break;
        value = value * 10 + (byte - '0');
    }
    return value;
}

/// Compares two dotted versions, like `0.0.5` and `0.0.6`.
/// Returns -1 when `a` is older, 0 when they match, and 1 when `a` is newer.
fn compareVersions(a: []const u8, b: []const u8) i8 {
    var a_parts = std.mem.splitScalar(u8, a, '.');
    var b_parts = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const a_next = a_parts.next();
        const b_next = b_parts.next();
        if (a_next == null and b_next == null) return 0;
        const a_value = if (a_next) |part| versionPart(part) else 0;
        const b_value = if (b_next) |part| versionPart(part) else 0;
        if (a_value < b_value) return -1;
        if (a_value > b_value) return 1;
    }
}

/// The published version with spaces and a leading `v` removed, so a
/// `v0.0.6` file and a `0.0.6` file both work.
fn trimVersion(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > 0 and (trimmed[0] == 'v' or trimmed[0] == 'V')) return trimmed[1..];
    return trimmed;
}

/// Whether `curl` is runnable. Stock FreeBSD ships `fetch(1)` instead, so
/// the Unix paths below fall back to it rather than failing outright.
fn haveCurl(init: std.process.Init, allocator: std.mem.Allocator) bool {
    const res = std.process.run(allocator, init.io, .{
        .argv = &[_][]const u8{ "curl", "--version" },
    }) catch return false;
    allocator.free(res.stdout);
    allocator.free(res.stderr);
    return switch (res.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

/// Fetches the newest published version. The caller frees the result.
fn fetchLatestVersion(init: std.process.Init, allocator: std.mem.Allocator) ![]u8 {
    const url = try std.fmt.allocPrint(allocator, "{s}/version", .{update_base_url});
    defer allocator.free(url);

    const result = if (build_target.os.tag == .windows) blk: {
        const script = try std.fmt.allocPrint(
            allocator,
            "$r = Invoke-WebRequest -UseBasicParsing -Uri '{s}'; $c = $r.Content; if ($c -is [byte[]]) {{ [System.Text.Encoding]::UTF8.GetString($c) }} else {{ $c }}",
            .{url},
        );
        defer allocator.free(script);
        break :blk try std.process.run(allocator, init.io, .{
            .argv = &[_][]const u8{ "powershell", "-NoProfile", "-Command", script },
        });
    } else if (haveCurl(init, allocator)) try std.process.run(allocator, init.io, .{
        .argv = &[_][]const u8{ "curl", "-fsSL", url },
    }) else try std.process.run(allocator, init.io, .{
        .argv = &[_][]const u8{ "fetch", "-o", "-", url },
    });

    allocator.free(result.stderr);
    const code = switch (result.term) {
        .exited => |exit_code| exit_code,
        else => 1,
    };
    if (code != 0) {
        allocator.free(result.stdout);
        return error.VersionFetchFailed;
    }
    return result.stdout;
}

/// `ns upgrade`: asks the site for the newest release and runs the install
/// script when it is newer than this binary.
fn upgrade(init: std.process.Init) !void {
    const allocator = init.gpa;
    const current = build_options.version;

    const latest_raw = fetchLatestVersion(init, allocator) catch {
        std.debug.print(
            "\x1b[31mCannot read {s}/version.\x1b[0m\n" ++
                "Check your network connection, then install again with:\n" ++
                "  curl -fsSL {s}/install.sh | bash\n",
            .{ update_base_url, update_base_url },
        );
        std.process.exit(1);
    };
    defer allocator.free(latest_raw);

    const latest = trimVersion(latest_raw);
    if (latest.len == 0) {
        std.debug.print("\x1b[31mThe update server sent an empty version.\x1b[0m\n", .{});
        std.process.exit(1);
    }

    if (compareVersions(latest, current) <= 0) {
        cli_style.ok("Norsa v{s} is already the latest version", .{current});
        return;
    }

    cli_style.info("Update available: {f} → {f}", .{ cli_style.dim(try std.fmt.allocPrint(allocator, "v{s}", .{current})), cli_style.green(try std.fmt.allocPrint(allocator, "v{s}", .{latest})) });

    const command = if (build_target.os.tag == .windows)
        try std.fmt.allocPrint(allocator, "irm {s}/install.ps1 | iex", .{update_base_url})
    else if (haveCurl(init, allocator))
        try std.fmt.allocPrint(allocator, "curl -fsSL {s}/install.sh | bash", .{update_base_url})
    else
        try std.fmt.allocPrint(allocator, "fetch -o - {s}/install.sh | sh", .{update_base_url});
    defer allocator.free(command);

    var child = if (build_target.os.tag == .windows)
        try std.process.spawn(init.io, .{
            .argv = &[_][]const u8{ "powershell", "-NoProfile", "-Command", command },
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        })
    else
        try std.process.spawn(init.io, .{
            .argv = &[_][]const u8{ "sh", "-c", command },
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });

    const term = try child.wait(init.io);
    switch (term) {
        .exited => |code| {
            if (code != 0) {
                std.debug.print("\x1b[31mThe installer stopped with code {d}. Norsa v{s} is still installed.\x1b[0m\n", .{ code, current });
                std.process.exit(1);
            }
        },
        else => {
            std.debug.print("\x1b[31mThe installer did not finish. Norsa v{s} is still installed.\x1b[0m\n", .{current});
            std.process.exit(1);
        },
    }

    cli_style.ok("Norsa v{s} is installed. Open a new terminal to use it", .{latest});
}

fn printDevHelp() !void {
    std.debug.print(
        "\x1b[32mStart the Norsa development server.\x1b[0m\n" ++
            "Usage: ns dev [--port <port>] [--host <host>]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  -p, --port    Port to listen on (overrides PORT in .env or the environment)\n" ++
            "  --host        Address to bind (default 127.0.0.1; 0.0.0.0 exposes it to the network)\n" ++
            "  --open        Open the dev url in the browser once the server listens\n" ++
            "  --help, -h    Show help for the dev command\n",
        .{},
    );
}

fn printBuildHelp() !void {
    std.debug.print(
        "\x1b[32mBuild the production bundle into dist/.\x1b[0m\n" ++
            "Usage: ns build [flags]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --no-minify   Keep rendered HTML/CSS unminified and class/id names unchanged\n" ++
            "  --binary      Also write a standalone production server (no Zig needed)\n" ++
            "  --static      Write a static site to dist-static/ (no server needed)\n" ++
            "  --vercel      Write dist-vercel/: the bundle, a linux-musl server and\n" ++
            "                the Vercel files. The same folder on every machine.\n" ++
            "  --base <p>    Base path the static site is served from, like /norsa for\n" ++
            "                github.io/user/repo. Asked for when building --static on\n" ++
            "                a terminal; / means the site root.\n" ++
            "  --help, -h    Show help for the build command\n",
        .{},
    );
}

fn printServeHelp() !void {
    std.debug.print(
        "\x1b[32mServe the production bundle from dist/.\x1b[0m\n" ++
            "Usage: ns serve [--port <port>] [--host <address>] [--static] [--base <path>]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  -p, --port    Port to listen on (overrides PORT in .env or the environment)\n" ++
            "      --host    IP address to listen on (overrides HOST in .env or the\n" ++
            "                environment). Defaults to 127.0.0.1; use 0.0.0.0 or :: to\n" ++
            "                accept connections from outside this host, e.g. in a container.\n" ++
            "      --static  Serve dist-static/ without dynamic rendering. If only a\n" ++
            "                static build exists, plain `ns serve` uses it automatically.\n" ++
            "      --base    Base path to mount a static build under, like /norsa. Refused\n" ++
            "                for a server bundle, whose dynamic routes resolve at their\n" ++
            "                own urls. A static build remembers the base it was made\n" ++
            "                with, so this flag only overrides it.\n" ++
            "  --help, -h    Show help for the serve command\n" ++
            "\x1b[34mEnvironment:\x1b[0m\n" ++
            "  HOST=0.0.0.0          Address to bind, as an IP literal. Default 127.0.0.1.\n" ++
            "  QUERY_ALLOW_ANONYMOUS=1  Let `POST /_norsa/query` run without a session. Off by\n" ++
            "                        default; set it only when every statement the project\n" ++
            "                        registers is safe to run for anyone.\n" ++
            "  TRUST_PROXY_PROTO=1   Trust `x-forwarded-proto: https`, so session cookies are\n" ++
            "                        marked Secure. Set it only when a TLS proxy sits in front\n" ++
            "                        of this server; it is off by default.\n",
        .{},
    );
}

fn printDbRestoreHelp() !void {
    std.debug.print(
        "\x1b[32mPut back the newest automatic backup copy of the SQLite database.\x1b[0m\n" ++
            "Usage: ns db:restore\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Copies beside the database live in `<db-dir>/backups/`, one per save,\n" ++
            "  keeping the last 10. This command puts the newest copy back over the\n" ++
            "  live file after checking that it opens. The file it replaces is kept\n" ++
            "  as `<db>.pre-restore` beside the database, so a restore can itself\n" ++
            "  be undone. Stop `ns dev` or `ns serve` first. SQLite only.\n" ++
            "  Set `DB_BACKUPS=off` in `.env` to stop making copies.\n",
        .{},
    );
}

fn printJobsWorkHelp() !void {
    std.debug.print(
        "\x1b[32mRun pending background jobs from the project database.\x1b[0m\n" ++
            "Usage: ns jobs:work [--once] [--queue <name>]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --once         Run the available jobs, then exit\n" ++
            "  --queue <name> Queue to drain (default `default`)\n" ++
            "  --help, -h     Show this help\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Jobs live in the `norsa_jobs` table (created on first use). A\n" ++
            "  claimed job is retried with backoff up to 5 attempts, then marked\n" ++
            "  `failed`; a crashed worker's job comes back after the lock expires.\n" ++
            "  Payloads are JSON objects with a type field (mail or sql).\n",
        .{},
    );
}

fn printJobsListHelp() !void {
    std.debug.print(
        "\x1b[32mShow the newest background jobs.\x1b[0m\n" ++
            "Usage: ns jobs:list\n",
        .{},
    );
}

fn runJobsWork(init: std.process.Init, job_args: []const []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    var once = false;
    var queue: []const u8 = jobs.default_queue;
    var i: usize = 0;
    while (i < job_args.len) : (i += 1) {
        const argument = job_args[i];
        if (std.mem.eql(u8, argument, "--once")) {
            once = true;
        } else if (std.mem.eql(u8, argument, "--queue")) {
            i += 1;
            if (i >= job_args.len) {
                std.debug.print("Missing value for --queue. Usage: ns jobs:work [--once] [--queue <name>]\n", .{});
                std.process.exit(2);
            }
            queue = job_args[i];
        } else {
            std.debug.print("Unknown jobs:work option {s}. Usage: ns jobs:work [--once] [--queue <name>]\n", .{argument});
            std.process.exit(2);
        }
    }

    const configured = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, configured);
    try jobs.ensureSchema(io, allocator);
    try jobs.ensureScheduleSchema(io, allocator);
    if (try resolveMailSettings(init, io, allocator)) |mail_settings| jobs.mail_settings = mail_settings;

    std.debug.print("Running jobs from queue \x1b[36m{s}\x1b[0m{s}.\n", .{ queue, if (once) " (once)" else " (Ctrl+C to stop)" });
    if (once) {
        // Recurring entries first: each due one becomes a normal job.
        const scheduled = jobs.runDueSchedules(io, allocator) catch 0;
        if (scheduled > 0) std.debug.print("Enqueued {d} scheduled job(s).\n", .{scheduled});
        const ran = jobs.drain(io, allocator, queue) catch |err| {
            std.debug.print("\x1b[31mjob runner: {}\x1b[0m\n", .{err});
            std.process.exit(1);
        };
        if (ran == 0) std.debug.print("No pending jobs.\n", .{});
        return;
    }
    while (true) {
        // Recurring entries first: each due one becomes a normal job.
        const scheduled = jobs.runDueSchedules(io, allocator) catch 0;
        if (scheduled > 0) std.debug.print("Enqueued {d} scheduled job(s).\n", .{scheduled});
        const ran = jobs.runOnce(io, allocator, queue) catch |err| {
            std.debug.print("\x1b[31mjob runner: {}\x1b[0m\n", .{err});
            std.process.exit(1);
        };
        if (!ran) std.Io.sleep(io, std.Io.Duration.fromMilliseconds(1000), .awake) catch {};
    }
}

fn runJobsList(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const configured = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, configured);
    try jobs.ensureSchema(io, allocator);

    var entries: std.ArrayListUnmanaged(jobs.Entry) = .empty;
    defer jobs.freeList(allocator, &entries);
    try jobs.list(io, allocator, &entries, 50);
    if (entries.items.len == 0) {
        std.debug.print("No jobs.\n", .{});
        return;
    }
    for (entries.items) |entry| {
        std.debug.print("{s}  {s}  {s}  attempts {d}  {s}\n", .{
            entry.id, entry.queue, entry.state, entry.attempts, entry.last_error orelse "",
        });
    }
}

fn printJobsScheduleHelp() !void {
    std.debug.print(
        "\x1b[32mManage recurring jobs (cron entries) for the project.\x1b[0m\n" ++
            "Usage: ns jobs:schedule [list | add | remove] [flags]\n" ++
            "\x1b[34mSubcommands:\x1b[0m\n" ++
            "  list                     Show every entry (the default)\n" ++
            "  add --name N --cron C --payload P [--queue Q]\n" ++
            "                           Add or replace an entry; C is a five-field\n" ++
            "                           cron expression and P a JSON payload.\n" ++
            "  remove --name N          Delete an entry\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  `ns jobs:work` enqueues due entries as ordinary jobs (same retries and\n" ++
            "  listing). A minute missed while no worker ran is skipped, like cron.\n" ++
            "  Example: ns jobs:schedule add --name daily-cleanup --cron \"0 3 * * *\"\n" ++
            "    --payload 'the JSON payload, as documented on the jobs page'\n",
        .{},
    );
}

fn runJobsSchedule(init: std.process.Init, schedule_args: []const []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const configured = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, configured);
    try jobs.ensureSchema(io, allocator);
    try jobs.ensureScheduleSchema(io, allocator);

    var subcommand: []const u8 = "list";
    var rest: []const []const u8 = schedule_args;
    if (schedule_args.len > 0 and schedule_args[0].len > 0 and schedule_args[0][0] != '-') {
        subcommand = schedule_args[0];
        rest = schedule_args[1..];
    }

    if (std.mem.eql(u8, subcommand, "list")) {
        var entries: std.ArrayListUnmanaged(jobs.Schedule) = .empty;
        defer jobs.freeSchedules(allocator, &entries);
        try jobs.scheduleList(io, allocator, &entries);
        if (entries.items.len == 0) {
            std.debug.print("No scheduled jobs.\n", .{});
            return;
        }
        for (entries.items) |entry| {
            std.debug.print("{s}  {s}  queue {s}  {s}  last run {d}\n", .{
                entry.name, entry.cron, entry.queue, if (entry.enabled) "enabled" else "disabled", entry.last_run orelse 0,
            });
        }
        return;
    }

    if (std.mem.eql(u8, subcommand, "add")) {
        var name: ?[]const u8 = null;
        var cron: ?[]const u8 = null;
        var payload: ?[]const u8 = null;
        var queue: []const u8 = jobs.default_queue;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const flag = rest[i];
            const value = if (i + 1 < rest.len) rest[i + 1] else {
                std.debug.print("Missing value for {s}.\n", .{flag});
                std.process.exit(2);
            };
            if (std.mem.eql(u8, flag, "--name")) {
                name = value;
                i += 1;
            } else if (std.mem.eql(u8, flag, "--cron")) {
                cron = value;
                i += 1;
            } else if (std.mem.eql(u8, flag, "--payload")) {
                payload = value;
                i += 1;
            } else if (std.mem.eql(u8, flag, "--queue")) {
                queue = value;
                i += 1;
            } else {
                std.debug.print("Unknown jobs:schedule add option {s}.\n", .{flag});
                std.process.exit(2);
            }
        }
        if (name == null or cron == null or payload == null) {
            std.debug.print("Usage: ns jobs:schedule add --name N --cron C --payload P [--queue Q]\n", .{});
            std.process.exit(2);
        }
        jobs.scheduleAdd(io, allocator, name.?, cron.?, queue, payload.?) catch |err| {
            std.debug.print("\x1b[31mCould not add the entry: {}\x1b[0m\n", .{err});
            std.process.exit(1);
        };
        std.debug.print("Scheduled \x1b[36m{s}\x1b[0m: {s}\n", .{ name.?, cron.? });
        return;
    }

    if (std.mem.eql(u8, subcommand, "remove")) {
        var name: ?[]const u8 = null;
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            if (std.mem.eql(u8, rest[i], "--name") and i + 1 < rest.len) {
                name = rest[i + 1];
                i += 1;
            } else {
                std.debug.print("Unknown jobs:schedule remove option {s}. Usage: ns jobs:schedule remove --name N\n", .{rest[i]});
                std.process.exit(2);
            }
        }
        if (name == null) {
            std.debug.print("Usage: ns jobs:schedule remove --name N\n", .{});
            std.process.exit(2);
        }
        try jobs.scheduleRemove(io, allocator, name.?);
        std.debug.print("Removed \x1b[36m{s}\x1b[0m.\n", .{name.?});
        return;
    }

    std.debug.print("Unknown jobs:schedule subcommand {s}. Try `ns jobs:schedule --help`.\n", .{subcommand});
    std.process.exit(2);
}

fn printMailTestHelp() !void {
    std.debug.print(
        "\x1b[32mSend a test email through the configured SMTP server.\x1b[0m\n" ++
            "Usage: ns mail:test [--to <address>] [--subject <text>] [--body <text>] [--attach <file>]\n" ++
            "\x1b[34mEnvironment (exported or in .env):\x1b[0m\n" ++
            "  MAIL_HOST            SMTP server (default 127.0.0.1)\n" ++
            "  MAIL_PORT            Port (default: 25 none, 587 starttls, 465 tls)\n" ++
            "  MAIL_ENCRYPTION      none | starttls | tls\n" ++
            "  MAIL_USERNAME, MAIL_PASSWORD\n" ++
            "                       AUTH PLAIN credentials, when the server needs them\n" ++
            "  MAIL_FROM            Sender (default Norsa <norsa@localhost>)\n" ++
            "  MAIL_INSECURE=1      Skip TLS certificate checks (local dev)\n",
        .{},
    );
}

fn runMailTest(init: std.process.Init, mail_args: []const []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    var to: ?[]const u8 = null;
    var subject: []const u8 = "Norsa test email";
    var body: ?[]const u8 = null;
    var attach_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < mail_args.len) : (i += 1) {
        const arg = mail_args[i];
        if (std.mem.eql(u8, arg, "--to") or std.mem.eql(u8, arg, "--subject") or std.mem.eql(u8, arg, "--body") or std.mem.eql(u8, arg, "--attach")) {
            i += 1;
            if (i >= mail_args.len) {
                std.debug.print("Missing value for {s}.\n", .{arg});
                std.process.exit(2);
            }
            if (std.mem.eql(u8, arg, "--to")) {
                to = mail_args[i];
            } else if (std.mem.eql(u8, arg, "--subject")) {
                subject = mail_args[i];
            } else if (std.mem.eql(u8, arg, "--body")) {
                body = mail_args[i];
            } else {
                attach_path = mail_args[i];
            }
        } else {
            std.debug.print("Unknown mail:test option {s}. Usage: ns mail:test [--to <address>] [--subject <text>] [--body <text>]\n", .{arg});
            std.process.exit(2);
        }
    }

    const encryption = if (try envSetting(init, io, allocator, "MAIL_ENCRYPTION")) |value| mail.parseEncryption(value) else .none;
    const insecure = if (try envSetting(init, io, allocator, "MAIL_INSECURE")) |value|
        std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")
    else
        false;
    const settings = mail.Settings{
        .host = (try envSetting(init, io, allocator, "MAIL_HOST")) orelse "127.0.0.1",
        .port = if (try envSetting(init, io, allocator, "MAIL_PORT")) |value| (parsePort(value) catch mail.defaultPort(encryption)) else mail.defaultPort(encryption),
        .encryption = encryption,
        .username = try envSetting(init, io, allocator, "MAIL_USERNAME"),
        .password = try envSetting(init, io, allocator, "MAIL_PASSWORD"),
        .from = (try envSetting(init, io, allocator, "MAIL_FROM")) orelse "Norsa <norsa@localhost>",
        .insecure = insecure,
    };
    const recipient = to orelse "admin@localhost";
    const text = body orelse "Hello from Norsa!\n\nIf you can read this, SMTP is configured correctly.";
    var attachment_data: ?[]u8 = null;
    defer if (attachment_data) |data| allocator.free(data);
    var attachments: [1]mail.Attachment = undefined;
    var attachment_count: usize = 0;
    if (attach_path) |path| {
        attachment_data = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(25 * 1024 * 1024)) catch |err| {
            std.debug.print("\x1b[31mCould not read {s}: {}\x1b[0m\n", .{ path, err });
            std.process.exit(1);
        };
        attachments[0] = .{
            .filename = std.fs.path.basename(path),
            .content_type = "application/octet-stream",
            .data = attachment_data.?,
        };
        attachment_count = 1;
    }

    std.debug.print("Sending to {s} via {s}:{d}...\n", .{ recipient, settings.host, settings.port });
    mail.send(io, allocator, settings, .{
        .to = &.{recipient},
        .subject = subject,
        .text = text,
        .attachments = attachments[0..attachment_count],
    }) catch |err| {
        std.debug.print("\x1b[31mCould not send: {}\x1b[0m\n", .{err});
        std.process.exit(1);
    };
    std.debug.print("\x1b[32mSent.\x1b[0m\n", .{});
}

fn printMailReadHelp() !void {
    std.debug.print(
        "\x1b[32mRead mail from the configured IMAP server.\x1b[0m\n" ++
            "Usage: ns mail:read [--folder <name>] [--limit <n>] [--show <seq>] [--folders]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --folder <name>  Folder to open (default INBOX)\n" ++
            "  --limit <n>      Show the newest n messages (default 10)\n" ++
            "  --show <seq>     Print the whole message with that sequence number\n" ++
            "  --folders        List the folders and exit\n" ++
            "\x1b[34mEnvironment:\x1b[0m\n" ++
            "  MAIL_HOST            IMAP server (default 127.0.0.1)\n" ++
            "  MAIL_IMAP_PORT       IMAP port (default: MAIL_PORT, then 143 none/starttls, 993 tls)\n" ++
            "  MAIL_PORT            Shared port fallback (default: 25 none, 587 starttls, 465 tls)\n" ++
            "  MAIL_ENCRYPTION      none | starttls | tls (implicit)\n" ++
            "  MAIL_USERNAME, MAIL_PASSWORD\n" ++
            "  MAIL_INSECURE=1      Skip TLS certificate checks (local dev)\n",
        .{},
    );
}

fn runMailRead(init: std.process.Init, read_args: []const []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    var folder: []const u8 = "INBOX";
    var limit: usize = 10;
    var show: ?u32 = null;
    var want_folders = false;
    var i: usize = 0;
    while (i < read_args.len) : (i += 1) {
        const arg = read_args[i];
        if (std.mem.eql(u8, arg, "--folders")) {
            want_folders = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--folder") or std.mem.eql(u8, arg, "--limit") or std.mem.eql(u8, arg, "--show")) {
            i += 1;
            if (i >= read_args.len) {
                std.debug.print("Missing value for {s}.\n", .{arg});
                std.process.exit(2);
            }
            if (std.mem.eql(u8, arg, "--folder")) {
                folder = read_args[i];
            } else if (std.mem.eql(u8, arg, "--limit")) {
                limit = std.fmt.parseInt(usize, read_args[i], 10) catch limit;
            } else {
                show = std.fmt.parseInt(u32, read_args[i], 10) catch null;
            }
            continue;
        }
        std.debug.print("Unknown mail:read option {s}. Usage: ns mail:read [--folder <name>] [--limit <n>] [--show <seq>] [--folders]\n", .{arg});
        std.process.exit(2);
    }

    const encryption = if (try envSetting(init, io, allocator, "MAIL_ENCRYPTION")) |value| mail.parseEncryption(value) else .none;
    const insecure = if (try envSetting(init, io, allocator, "MAIL_INSECURE")) |value|
        std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")
    else
        false;
    const username = (try envSetting(init, io, allocator, "MAIL_USERNAME")) orelse {
        std.debug.print("MAIL_USERNAME is not set. Add it to .env to read mail.\n", .{});
        std.process.exit(2);
    };
    const imap_encryption: imap.Encryption = switch (encryption) {
        .none => .none,
        .starttls => .starttls,
        .tls => .tls,
    };
    // MAIL_IMAP_PORT wins when set and valid; an invalid value falls through to
    // MAIL_PORT, then to the encryption default (143 none/starttls, 993 tls).
    var port: u16 = 0;
    if (try envSetting(init, io, allocator, "MAIL_IMAP_PORT")) |value| {
        port = parsePort(value) catch 0;
    }
    if (port == 0) {
        if (try envSetting(init, io, allocator, "MAIL_PORT")) |value| {
            port = parsePort(value) catch 0;
        }
    }
    if (port == 0) port = imap.defaultPort(imap_encryption);
    const settings = imap.Settings{
        .host = (try envSetting(init, io, allocator, "MAIL_HOST")) orelse "127.0.0.1",
        .port = port,
        .encryption = imap_encryption,
        .username = username,
        .password = (try envSetting(init, io, allocator, "MAIL_PASSWORD")) orelse "",
        .insecure = insecure,
    };

    const client = imap.Client.open(io, allocator, settings) catch |err| {
        std.debug.print("\x1b[31mCould not connect: {}\x1b[0m\n", .{err});
        std.process.exit(1);
    };
    defer client.close();

    if (want_folders) {
        const folders = client.listFolders(allocator) catch |err| {
            std.debug.print("Could not list folders: {}\n", .{err});
            std.process.exit(1);
        };
        defer imap.freeFolders(allocator, folders);
        for (folders) |name| std.debug.print("  {s}\n", .{name});
        return;
    }

    _ = client.select(folder) catch |err| {
        std.debug.print("Could not open {s}: {}\n", .{ folder, err });
        std.process.exit(1);
    };
    if (show) |sequence| {
        const raw = client.fetch(allocator, sequence, "RFC822") catch |err| {
            std.debug.print("Could not fetch {d}: {}\n", .{ sequence, err });
            std.process.exit(1);
        };
        defer allocator.free(raw);
        std.debug.print("{s}\n", .{raw});
        return;
    }
    const numbers = client.searchAll(allocator) catch |err| {
        std.debug.print("Could not search: {}\n", .{err});
        std.process.exit(1);
    };
    defer allocator.free(numbers);
    if (numbers.len == 0) {
        std.debug.print("{s}: empty.\n", .{folder});
        return;
    }
    std.debug.print("{s}: {d} message(s), newest {d}:\n", .{ folder, numbers.len, @min(limit, numbers.len) });
    const start = if (numbers.len > limit) numbers.len - limit else 0;
    var index = start;
    while (index < numbers.len) : (index += 1) {
        const sequence = numbers[index];
        const header = client.fetch(allocator, sequence, "RFC822.HEADER") catch |err| {
            std.debug.print("  {d:>4}  (header fetch failed: {})\n", .{ sequence, err });
            continue;
        };
        defer allocator.free(header);
        std.debug.print("  {d:>4}  {s}  {s}\n        {s}\n", .{
            sequence,
            imap.headerField(header, "Date"),
            imap.headerField(header, "From"),
            imap.headerField(header, "Subject"),
        });
    }
    std.debug.print("\nUse \x1b[36mns mail:read --folder \"{s}\" --show <seq>\x1b[0m for the whole message.\n", .{folder});
}

fn printDbMigrateHelp() !void {
    std.debug.print(
        "\x1b[32mApply pending schema migrations from `migrations/`.\x1b[0m\n" ++
            "Usage: ns db:migrate\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Every `*.sql` file in `migrations/` applies in filename order\n" ++
            "  (name them `0001_…`, `0002_…`). Each file runs in a transaction\n" ++
            "  and is recorded in `norsa_migrations` with a checksum; editing\n" ++
            "  an applied file is an error — add a new migration instead.\n" ++
            "  `ns dev` and `ns serve` apply pending migrations at startup,\n" ++
            "  so this command is for applying them by hand.\n",
        .{},
    );
}

fn runDbMigrate(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const settings = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, settings);
    const report = migrate.applyAll(io, allocator) catch |err| {
        std.debug.print("\x1b[31mMigration failed: {}\x1b[0m\n", .{err});
        std.process.exit(1);
    };
    std.debug.print("Migrations: {d} applied, {d} already applied.\n", .{ report.applied, report.already });
}

fn printDbStudioHelp() !void {
    std.debug.print(
        "\x1b[32mBrowse and query the project database in the browser.\x1b[0m\n" ++
            "Usage: ns db:studio [--port <port>]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  -p, --port    Port to listen on (default 4983, or STUDIO_PORT)\n" ++
            "  --help, -h    Show help for the db:studio command\n" ++
            "\x1b[34mEnvironment:\x1b[0m\n" ++
            "  STUDIO_PORT          Port for the studio when --port is not given.\n" ++
            "  DB_ENGINE            `sqlite` for a SQLite file, `postgres` (default) otherwise.\n" ++
            "                       `DB_CONNECTION` is accepted as an alias.\n" ++
            "  DB_HOST, DB_PORT, DB_DATABASE, DB_USERNAME, DB_PASSWORD\n" ++
            "  DB_SSLMODE, DB_SSLROOTCERT\n" ++
            "                       TLS is on by default (`require`). `verify-full` checks\n" ++
            "                       the server certificate; `disable` is plain TCP.\n" ++
            "                       The same settings `query(sql, params)` uses in the app.\n" ++
            "                       For SQLite, DB_DATABASE is the database file path.\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  The studio binds 127.0.0.1 only and runs with the configured role's\n" ++
            "  permissions, including writes. It is a development tool: do not expose\n" ++
            "  the port.\n",
        .{},
    );
}

fn printInitMailHelp() !void {
    std.debug.print(
        "\x1b[32mConfigure outgoing email in .env.\x1b[0m\n" ++
            "Usage: ns init mail\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Writes MAIL_HOST, MAIL_PORT, MAIL_ENCRYPTION and MAIL_FROM with\n" ++
            "  local-development defaults (a local SMTP server on port 25).\n" ++
            "  Existing values are updated in place; other lines stay as they are.\n" ++
            "  Send a test with `ns mail:test`.\n",
        .{},
    );
}

const init_gitignore = "dist/\ndist-static/\n.env\ndb/\nbackups/\nstorage/\nnorsa-server\n";

const init_help_subcommands =
    "  db            Configure a database in .env. Asks which engine to use\n" ++
    "                (SQLite or PostgreSQL) when it is run on a terminal.\n" ++
    "  auth          Add the /auth and /protected demo pages. Needs a\n" ++
    "                configured, reachable database first.\n" ++
    "  data          Add the sample todo page at /data. Needs a configured\n" ++
    "                database first.\n" ++
    "  admin         Generate CRUD admin pages from the project database.\n" ++
    "  mail          Write the MAIL_* settings into .env with local\n" ++
    "                development defaults.\n";

fn printInitHelp() !void {
    std.debug.print(
        "\x1b[32mCreate a Norsa project. A terminal is asked for the app name and the project is created in a folder of that name; a piped run scaffolds the current directory.\x1b[0m\n" ++
            "Usage: ns init [db|auth|data|admin|mail] [flags]\n" ++
            "\x1b[34mSubcommands:\x1b[0m\n" ++
            init_help_subcommands ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for ns or a command\n",
        .{},
    );
}

fn printInitDbHelp() !void {
    std.debug.print(
        "\x1b[32mConfigure the project database in .env.\x1b[0m\n" ++
            "Usage: ns init db [flags]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --engine <e>    sqlite or postgres. Asked for when the flag is missing.\n" ++
            "  --database <d>  The database name, or the SQLite file path. Asked for\n" ++
            "                  when the flag is missing; defaults to db/app.db or myapp.\n" ++
            "  --force         Replace a database that is already configured.\n" ++
            "  --help, -h      Show help for the init db command.\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  On a terminal the two questions are asked interactively; elsewhere\n" ++
            "  the defaults above are used, so scripts pass --engine/--database\n" ++
            "  instead of piping answers.\n" ++
            "  Only the engine and DB_DATABASE lines of .env are written; every\n" ++
            "  other setting is preserved.\n",
        .{},
    );
}

fn printInitAuthHelp() !void {
    std.debug.print(
        "\x1b[32mAdd the /auth and /protected demo pages to the project.\x1b[0m\n" ++
            "Usage: ns init auth [flags]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for the init auth command.\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  The command refuses to run without a configured, reachable database:\n" ++
            "  the pages store accounts and sessions, so run `ns init db` first.\n",
        .{},
    );
}

fn printInitDataHelp() !void {
    std.debug.print(
        "\x1b[32mAdd a small todo CRUD data page to the project.\x1b[0m\n" ++
            "Usage: ns init data [flags]\n" ++
            "\x1b[34mFlags:\x1b[0m\n" ++
            "  --help, -h    Show help for the init data command.\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  The page reads through a <norsa:data> block seeded by the server,\n" ++
            "  and `ns init data` creates its `todos` table when the configured\n" ++
            "  database answers; run `ns init db` first.\n",
        .{},
    );
}

pub fn run(init: std.process.Init) !void {
    // Windows consoles render the colors used below only after the process
    // opts into virtual terminal processing; cmd.exe and PowerShell do not do
    // it for a child. Ask once here. A redirected stream, or a console too old
    // to support it, simply keeps its default output.
    std.Io.File.stderr().enableAnsiEscapeCodes(init.io) catch {};
    const log_time_utc = if (envSetting(init, init.io, std.heap.page_allocator, "LOG_TIME_UTC") catch null) |v|
        std.mem.eql(u8, v, "1") or std.ascii.eqlIgnoreCase(v, "true")
    else
        false;
    cli_style.init(init.io, getEnv(init, "NO_COLOR") != null, log_time_utc);

    // `initAllocator` works on every target; the plain `init` refuses to
    // compile for Windows, where the command line is WTF-16 encoded.
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args_it.deinit();

    const argv0 = args_it.next() orelse "ns";
    const first_arg = args_it.next() orelse return printWelcome();

    if (std.mem.eql(u8, first_arg, "--help") or std.mem.eql(u8, first_arg, "-h")) return printHelp();
    if (std.mem.eql(u8, first_arg, "version")) {
        std.debug.print("Norsa v{s}\n", .{build_options.version});
        return;
    }
    if (std.mem.eql(u8, first_arg, "upgrade")) {
        if (args_it.next()) |next_arg| {
            if (std.mem.eql(u8, next_arg, "--help") or std.mem.eql(u8, next_arg, "-h")) return printUpgradeHelp();
            std.debug.print("`ns upgrade` takes no options.\n", .{});
            std.process.exit(2);
        }
        return upgrade(init);
    }
    if (std.mem.eql(u8, first_arg, "test")) {
        var test_args: std.ArrayList([]const u8) = .empty;
        defer test_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
                std.debug.print("Run the project's HTTP tests from test/ or tests/ (*.test).\nUsage: ns test [paths...]\n", .{});
                return;
            }
            try test_args.append(std.heap.page_allocator, argument);
        }
        return test_runner.run(init, .{ .argv0 = argv0, .paths = test_args.items });
    }
    if (std.mem.eql(u8, first_arg, "dev")) {
        var dev_args: std.ArrayList([]const u8) = .empty;
        defer dev_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try dev_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printDevHelp();
        }
        const dev_options = parseDevArgs(dev_args.items) catch |err| {
            switch (err) {
                error.MissingPort => std.debug.print("Missing port value. Usage: ns dev [--port <port>] [--host <host>]\n", .{}),
                error.InvalidPort => std.debug.print("Invalid port. Use a number from 1 to 65535.\n", .{}),
                error.DuplicatePortOption => std.debug.print("Specify the port only once.\n", .{}),
                error.MissingHost => std.debug.print("Missing host value. Usage: ns dev [--port <port>] [--host <host>]\n", .{}),
                error.DuplicateHostOption => std.debug.print("Specify the host only once.\n", .{}),
                else => std.debug.print("Unknown dev option. Usage: ns dev [--port <port>] [--host <host>]\n", .{}),
            }
            std.process.exit(2);
        };
        return dev(init, dev_options.port, dev_options.host, dev_options.open);
    }
    if (std.mem.eql(u8, first_arg, "build")) {
        var minify_output = true;
        var standalone_binary = false;
        var static_site = false;
        var vercel_bundle = false;
        var base_arg: ?[]const u8 = null;
        while (args_it.next()) |argument| {
            if (std.mem.eql(u8, argument, "--no-minify")) {
                minify_output = false;
                continue;
            }
            if (std.mem.eql(u8, argument, "--binary")) {
                standalone_binary = true;
                continue;
            }
            if (std.mem.eql(u8, argument, "--static")) {
                static_site = true;
                continue;
            }
            if (std.mem.eql(u8, argument, "--vercel")) {
                vercel_bundle = true;
                continue;
            }
            if (std.mem.eql(u8, argument, "--base")) {
                if (base_arg != null) {
                    std.debug.print("\x1b[31mSpecify the base path only once.\x1b[0m\n", .{});
                    std.process.exit(2);
                }
                const value = args_it.next() orelse {
                    std.debug.print("\x1b[31mMissing base path value. Usage: ns build --static --base /sub-path\x1b[0m\n", .{});
                    std.process.exit(2);
                };
                base_arg = value;
                continue;
            }
            if (std.mem.startsWith(u8, argument, "--base=")) {
                if (base_arg != null) {
                    std.debug.print("\x1b[31mSpecify the base path only once.\x1b[0m\n", .{});
                    std.process.exit(2);
                }
                base_arg = argument[7..];
                continue;
            }
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printBuildHelp();
            std.debug.print("Unknown build option {s}. Usage: ns build [--no-minify] [--binary] [--static] [--vercel] [--base /sub-path]\n", .{argument});
            std.process.exit(2);
        }
        if (standalone_binary and static_site) {
            std.debug.print("\x1b[31m--binary cannot be combined with --static: a static site needs no server.\x1b[0m\n", .{});
            std.process.exit(2);
        }
        if (vercel_bundle and (standalone_binary or static_site)) {
            std.debug.print("\x1b[31m--vercel writes its own folder: it cannot be combined with --binary or --static.\x1b[0m\n", .{});
            std.process.exit(2);
        }

        // The base a static build serves from: the flag wins, a terminal
        // gets asked (GitHub Pages hosts repos under /repo-name), and a
        // piped build keeps the root so scripts stay reload-free.
        var static_path: []const u8 = "/";
        if (static_site) {
            if (base_arg) |raw| {
                if (trimmedPathSlice(raw)) |chosen| {
                    static_path = chosen;
                } else {
                    std.debug.print("\x1b[31mInvalid --base value '{s}': base paths start with /, like /norsa, or are exactly /\x1b[0m\n", .{raw});
                    std.process.exit(2);
                }
            } else if (prompt.isInteractive(init.io)) {
                var base_buf: [512]u8 = undefined;
                if (askStaticBasePath(init.io, &base_buf)) |chosen| static_path = chosen;
            }
        } else if (base_arg != null) {
            std.debug.print("\x1b[31m--base only applies to --static: a server bundle is served at its own urls.\x1b[0m\n", .{});
            std.process.exit(2);
        }
        if (vercel_bundle) {
            try buildVercel(init, minify_output);
            return;
        }
        try buildBundle(init, minify_output, static_site, static_path);
        if (standalone_binary) try writeStandaloneBinary(init);
        return;
    }
    if (std.mem.eql(u8, first_arg, "serve")) {
        var serve_args: std.ArrayList([]const u8) = .empty;
        defer serve_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try serve_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printServeHelp();
        }
        const serve_options = parseServeArgs(serve_args.items) catch |err| {
            switch (err) {
                error.MissingPort => std.debug.print("Missing port value. Usage: ns serve [--port <port>] [--host <address>]\n", .{}),
                error.InvalidPort => std.debug.print("Invalid port. Use a number from 1 to 65535.\n", .{}),
                error.DuplicatePortOption => std.debug.print("Specify the port only once.\n", .{}),
                error.MissingHost => std.debug.print("Missing host value. Usage: ns serve [--host <address>]\n", .{}),
                error.DuplicateHostOption => std.debug.print("Specify the host only once.\n", .{}),
                else => std.debug.print("Unknown serve option. Usage: ns serve [--port <port>] [--host <address>]\n", .{}),
            }
            std.process.exit(2);
        };
        return serveBundle(init, serve_options.port, serve_options.host, serve_options.static_site, serve_options.base);
    }
    if (std.mem.eql(u8, first_arg, "mail:read")) {
        var read_args: std.ArrayList([]const u8) = .empty;
        defer read_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try read_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printMailReadHelp();
        }
        return runMailRead(init, read_args.items);
    }
    if (std.mem.eql(u8, first_arg, "jobs:retry")) {
        var retry_args: std.ArrayList([]const u8) = .empty;
        defer retry_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try retry_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
                std.debug.print("Usage: ns jobs:retry <id>\nRequeues a failed or finished job with fresh attempts.\n", .{});
                return;
            }
        }
        var retry_id: ?[]const u8 = null;
        for (retry_args.items) |argument| {
            if (argument.len > 0 and argument[0] != '-') retry_id = argument;
        }
        const id = retry_id orelse {
            std.debug.print("Usage: ns jobs:retry <id>\n", .{});
            std.process.exit(2);
        };
        const retry_db = (try resolveDbSettings(init, init.io, std.heap.page_allocator)) orelse {
            std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
            std.process.exit(2);
        };
        try applyDbSettings(init.io, retry_db);
        try jobs.ensureSchema(init.io, std.heap.page_allocator);
        if (try jobs.retry(init.io, std.heap.page_allocator, id)) {
            std.debug.print("Requeued \x1b[36m{s}\x1b[0m.\n", .{id});
        } else {
            std.debug.print("No job with id \x1b[36m{s}\x1b[0m.\n", .{id});
            std.process.exit(1);
        }
        return;
    }
    if (std.mem.eql(u8, first_arg, "jobs:work") or std.mem.eql(u8, first_arg, "jobs:list") or std.mem.eql(u8, first_arg, "jobs:schedule")) {
        const is_work = std.mem.eql(u8, first_arg, "jobs:work");
        const is_schedule = std.mem.eql(u8, first_arg, "jobs:schedule");
        var job_args: std.ArrayList([]const u8) = .empty;
        defer job_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try job_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
                if (is_work) return printJobsWorkHelp();
                return if (is_schedule) printJobsScheduleHelp() else printJobsListHelp();
            }
        }
        if (is_work) return runJobsWork(init, job_args.items);
        return if (is_schedule) runJobsSchedule(init, job_args.items) else runJobsList(init);
    }
    if (std.mem.eql(u8, first_arg, "mail:test")) {
        var mail_args: std.ArrayList([]const u8) = .empty;
        defer mail_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try mail_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printMailTestHelp();
        }
        return runMailTest(init, mail_args.items);
    }
    if (std.mem.eql(u8, first_arg, "db:studio")) {
        var studio_args: std.ArrayList([]const u8) = .empty;
        defer studio_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try studio_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printDbStudioHelp();
        }
        const studio_port = parseDevPortArgs(studio_args.items) catch |err| {
            switch (err) {
                error.MissingPort => std.debug.print("Missing port value. Usage: ns db:studio [--port <port>]\n", .{}),
                error.InvalidPort => std.debug.print("Invalid port. Use a number from 1 to 65535.\n", .{}),
                error.DuplicatePortOption => std.debug.print("Specify the port only once.\n", .{}),
                else => std.debug.print("Unknown db:studio option. Usage: ns db:studio [--port <port>]\n", .{}),
            }
            std.process.exit(2);
        };
        return runDbStudio(init, studio_port);
    }
    if (std.mem.eql(u8, first_arg, "db:migrate")) {
        while (args_it.next()) |argument| {
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printDbMigrateHelp();
            std.debug.print("Unknown db:migrate option {s}. Usage: ns db:migrate\n", .{argument});
            std.process.exit(2);
        }
        return runDbMigrate(init);
    }
    if (std.mem.eql(u8, first_arg, "db:restore")) {
        while (args_it.next()) |argument| {
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printDbRestoreHelp();
            std.debug.print("Unknown db:restore option {s}. Usage: ns db:restore\n", .{argument});
            std.process.exit(2);
        }
        return runDbRestore(init);
    }
    if (std.mem.eql(u8, first_arg, "create")) {
        var create_name_buf: [128]u8 = undefined;
        const raw = blk: {
            if (args_it.next()) |argument| break :blk argument;
            // No name given: a terminal is asked, a script gets the usage.
            if (!prompt.isInteractive(init.io)) {
                std.debug.print("Missing the app name. Usage: ns create <name>\n", .{});
                std.process.exit(2);
            }
            const answer = prompt.input(init.io, "App name", "my-app", &create_name_buf) catch null;
            break :blk answer orelse "my-app";
        };
        if (std.mem.eql(u8, raw, "--help") or std.mem.eql(u8, raw, "-h")) return printCreateHelp();
        while (args_it.next()) |argument| {
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printCreateHelp();
            std.debug.print("Unknown option for `ns create`: {s}. Usage: ns create <name>\n", .{argument});
            std.process.exit(2);
        }
        return createProject(init, raw);
    }
    if (std.mem.eql(u8, first_arg, "role")) {
        var role_args: std.ArrayList([]const u8) = .empty;
        defer role_args.deinit(std.heap.page_allocator);
        while (args_it.next()) |argument| {
            try role_args.append(std.heap.page_allocator, argument);
            if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printRoleHelp();
        }
        return runRole(init, role_args.items);
    }
    if (std.mem.eql(u8, first_arg, "init")) {
        const next_arg = args_it.next() orelse return initializeProject(init, null, null);
        if (std.mem.eql(u8, next_arg, "--help") or std.mem.eql(u8, next_arg, "-h")) return printInitHelp();
        if (std.mem.eql(u8, next_arg, "db")) {
            var init_db_args: std.ArrayList([]const u8) = .empty;
            defer init_db_args.deinit(std.heap.page_allocator);
            while (args_it.next()) |argument| try init_db_args.append(std.heap.page_allocator, argument);
            const options = parseInitDbArgs(init_db_args.items) catch |err| {
                switch (err) {
                    error.MissingEngine => std.debug.print("Missing value for --engine. Usage: ns init db --engine <sqlite|postgres>\n", .{}),
                    error.MissingDatabase => std.debug.print("Missing value for --database. Usage: ns init db --database <name>\n", .{}),
                    error.UnknownEngine => std.debug.print("Unknown engine. Use `sqlite` or `postgres`.\n", .{}),
                    error.UnknownOption => std.debug.print("Unknown option for `ns init db`. Usage: ns init db [--engine <engine>] [--database <name>] [--force]\n", .{}),
                }
                std.process.exit(2);
            };
            if (options.help) return printInitDbHelp();
            return initializeDatabase(init, options);
        }
        if (std.mem.eql(u8, next_arg, "auth")) {
            while (args_it.next()) |argument| {
                if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printInitAuthHelp();
                std.debug.print("Unknown option for `ns init auth`: {s}. Usage: ns init auth [--help]\n", .{argument});
                std.process.exit(2);
            }
            return initializeAuth(init);
        }
        if (std.mem.eql(u8, next_arg, "admin")) {
            while (args_it.next()) |argument| {
                if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printInitAdminHelp();
                std.debug.print("Unknown option for `ns init admin`: {s}. Usage: ns init admin [--help]\n", .{argument});
                std.process.exit(2);
            }
            return initializeAdmin(init);
        }
        if (std.mem.eql(u8, next_arg, "mail")) {
            while (args_it.next()) |argument| {
                if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printInitMailHelp();
                std.debug.print("Unknown option for `ns init mail`: {s}. Usage: ns init mail [--help]\n", .{argument});
                std.process.exit(2);
            }
            return initializeMail(init);
        }
        if (std.mem.eql(u8, next_arg, "data")) {
            while (args_it.next()) |argument| {
                if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return printInitDataHelp();
                std.debug.print("Unknown option for `ns init data`: {s}. Usage: ns init data [--help]\n", .{argument});
                std.process.exit(2);
            }
            return initializeData(init);
        }
        std.debug.print("Unknown option for `ns init`: {s}. Usage: ns init [db|auth|data|admin|mail] [--help]\n", .{next_arg});
        std.process.exit(2);
    }
    return printHelp();
}

/// `ns db:studio`: the project's own database, opened in a browser panel on a
/// port of its own. The panel runs whatever the configured role may run,
/// writes included, so the server binds loopback and says so in its help.
/// Without a configured database it serves a setup guide instead of silently
/// trying the default Postgres connection.
fn runDbStudio(init: std.process.Init, cli_port: ?u16) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;

    const configured = try resolveDbSettings(init, io, allocator);

    var port = cli_port orelse studio.default_port;
    if (cli_port == null) {
        if (try envSetting(init, io, allocator, "STUDIO_PORT")) |value| {
            port = parsePort(value) catch blk: {
                std.debug.print("\x1b[31mInvalid STUDIO_PORT value {s}. Use a number from 1 to 65535.\x1b[0m\n", .{value});
                break :blk studio.default_port;
            };
        }
    }

    if (configured) |settings| {
        applyDbSettings(io, settings) catch |err| {
            std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ settings.database, err });
            return err;
        };
        if (settings.engine == .sqlite) {
            std.debug.print("Database: \x1b[36msqlite {s}\x1b[0m\n", .{settings.database});
        } else {
            std.debug.print("Database: \x1b[36m{s}@{s}:{d}/{s}\x1b[0m\n", .{ settings.user, settings.host, settings.port, settings.database });
        }
        db.probe(io) catch |err| {
            var where_buf: [240]u8 = undefined;
            var detail_buf: [400]u8 = undefined;
            const reason = if (err == error.TlsUnsupported)
                db.tlsHint(dbWhere(settings, &where_buf), &detail_buf)
            else if (db.last_error.len > 0)
                db.last_error
            else
                @errorName(err);
            std.debug.print("\x1b[33mwarning: {s}\x1b[0m\nThe studio still starts so the connection can be fixed.\n", .{reason});
        };
    } else {
        std.debug.print("\x1b[33mNo database configured. The studio will show setup instructions.\x1b[0m\n", .{});
    }

    studio.serve(io, port, configured != null) catch |err| switch (err) {
        // The studio prints the port-conflict explanation itself; ending
        // here keeps a duplicate launch to that one clean message instead
        // of an error trace through main.
        error.AddressInUse => std.process.exit(1),
        else => return err,
    };
}

/// The stylesheet `ns init` writes. Thin, theme-aware scrollbars match the
/// components without hard-coding a colour scheme into every component.
const default_layout_css =
    \\@import "norsa-tw";
    \\
    \\/* Thin, theme-aware scrollbars for every scroll container. */
    \\* {
    \\  scrollbar-width: thin;
    \\  scrollbar-color: #cbd5e1 transparent;
    \\}
    \\
    \\.dark,
    \\.dark * {
    \\  scrollbar-color: #475569 transparent;
    \\}
    \\
    \\*::-webkit-scrollbar {
    \\  width: 8px;
    \\  height: 8px;
    \\}
    \\
    \\*::-webkit-scrollbar-track {
    \\  background: transparent;
    \\}
    \\
    \\*::-webkit-scrollbar-thumb {
    \\  border: 2px solid transparent;
    \\  border-radius: 9999px;
    \\  background-color: #cbd5e1;
    \\  background-clip: content-box;
    \\}
    \\
    \\*::-webkit-scrollbar-thumb:hover {
    \\  background-color: #94a3b8;
    \\}
    \\
    \\.dark::-webkit-scrollbar-thumb,
    \\.dark *::-webkit-scrollbar-thumb {
    \\  background-color: #475569;
    \\}
    \\
    \\.dark::-webkit-scrollbar-thumb:hover,
    \\.dark *::-webkit-scrollbar-thumb:hover {
    \\  background-color: #64748b;
    \\}
    \\
    \\*::-webkit-scrollbar-corner {
    \\  background: transparent;
    \\}
    \\
;

/// The error page `ns init` writes: the status, its message and a way home.
/// `ns init auth` adds the signed-out redirect to it.
/// The layout `ns init` writes. It follows the saved (or system) colour
/// scheme so a theme chosen on the welcome page carries to every other route,
/// and it owns the single `<main>` landmark: pages are content inside it.
const default_layout_page =
    \\<norsa:head>
    \\    <title>Norsa</title>
    \\    <link rel="icon" type="image/svg+xml" href="/favicon.svg">
    \\</norsa:head>
    \\
    \\<norsa:script>
    \\    let theme = "light";
    \\
    \\    fn setTheme(next) {
    \\        theme = next;
    \\        const dark = next === "dark";
    \\        document.documentElement.classList.toggle("dark", dark);
    \\        document.documentElement.style.colorScheme = next;
    \\        try {
    \\            localStorage.setItem("norsa-theme", next);
    \\        } catch (error) {}
    \\        const button = document.getElementById("theme-toggle");
    \\        if (button) {
    \\            button.textContent = dark ? "☀ Light" : "☾ Dark";
    \\            button.setAttribute("aria-label", dark ? "Switch to light mode" : "Switch to dark mode");
    \\        }
    \\    }
    \\
    \\    fn toggleTheme() {
    \\        setTheme(theme === "dark" ? "light" : "dark");
    \\    }
    \\
    \\    onMount(() => {
    \\        let saved = null;
    \\        try {
    \\            saved = localStorage.getItem("norsa-theme");
    \\        } catch (error) {}
    \\        const systemDark = window.matchMedia("(prefers-color-scheme: dark)").matches;
    \\        setTheme(saved === "dark" || saved === "light" ? saved : systemDark ? "dark" : "light");
    \\    });
    \\</norsa:script>
    \\
    \\<main class="min-h-screen bg-white text-slate-900 dark:bg-slate-950 dark:text-slate-100">
    \\    <button id="theme-toggle" type="button" onclick="{toggleTheme}" aria-label="Switch to dark mode"
    \\        class="fixed right-4 top-4 z-50 rounded-lg border border-slate-300 bg-white/80 px-3 py-1.5 text-xs font-medium text-slate-700 transition-colors hover:bg-slate-100 dark:border-slate-700 dark:bg-slate-900/80 dark:text-slate-300 dark:hover:bg-slate-800">
    \\        ☾ Dark
    \\    </button>
    \\    <slot />
    \\</main>
    \\
;

const default_error_page =
    \\<norsa:head>
    \\    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    \\    <meta name="description" content="The page you were looking for is not here." />
    \\    <title>{page.status} · Norsa</title>
    \\</norsa:head>
    \\
    \\<norsa:script>
    \\    onMount(() => {
    \\        let saved = null;
    \\        try {
    \\            saved = localStorage.getItem("norsa-theme");
    \\        } catch (error) {}
    \\        const dark = saved === "dark" || (saved !== "light" && window.matchMedia("(prefers-color-scheme: dark)").matches);
    \\        document.documentElement.classList.toggle("dark", dark);
    \\        document.documentElement.style.colorScheme = dark ? "dark" : "light";
    \\        const toggle = document.getElementById("theme-toggle");
    \\        if (toggle) toggle.remove();
    \\    });
    \\</norsa:script>
    \\
    \\<div class="min-h-screen bg-white text-slate-900 dark:bg-slate-950 dark:text-slate-100">
    \\    <div class="mx-auto flex min-h-screen max-w-2xl flex-col items-center justify-center px-6 py-16 text-center">
    \\        <a href="/" aria-label="Norsa home" class="group inline-flex items-center gap-3">
    \\            <img src="/favicon.svg" alt="Norsa" class="h-10 w-10 transition-transform group-hover:-rotate-6" />
    \\            <span class="text-sm font-semibold uppercase tracking-[0.2em] text-slate-500 dark:text-slate-400">Norsa</span>
    \\        </a>
    \\
    \\        <div class="relative mt-10">
    \\            <div class="absolute inset-0 -z-10 rounded-full bg-gradient-to-br from-emerald-300 to-sky-400 opacity-30 blur-3xl"></div>
    \\            <div class="rounded-3xl border border-slate-200 bg-white/80 px-10 py-12 shadow-xl shadow-slate-200/50 backdrop-blur dark:border-slate-800 dark:bg-slate-900/80 dark:shadow-slate-950/50">
    \\                <p class="text-xs font-semibold uppercase tracking-[0.3em] text-emerald-600 dark:text-emerald-400">Something went wrong</p>
    \\                <p class="mt-5 text-7xl font-bold tracking-tight md:text-8xl">{page.status}</p>
    \\                <h1 class="mt-3 text-2xl font-semibold tracking-tight md:text-3xl">{page.error.message}</h1>
    \\                <p class="mx-auto mt-4 max-w-md text-sm leading-6 text-slate-600 dark:text-slate-400">
    \\                    This route could not be resolved for the current request. The rest of your
    \\                    project is still running — head home or check the URL and try again.
    \\                </p>
    \\
    \\                <div class="mt-8 flex flex-wrap items-center justify-center gap-3">
    \\                    <a href="/" class="rounded-lg bg-slate-900 px-5 py-2.5 text-sm font-medium text-white transition-colors hover:bg-slate-700 dark:bg-slate-100 dark:text-slate-900 dark:hover:bg-slate-300">Back to home</a>
    \\                    <a href="javascript:history.back()" class="rounded-lg border border-slate-300 bg-white px-5 py-2.5 text-sm font-medium text-slate-700 transition-colors hover:bg-slate-100 dark:border-slate-700 dark:bg-slate-950 dark:text-slate-300 dark:hover:bg-slate-800">Go back</a>
    \\                </div>
    \\            </div>
    \\        </div>
    \\
    \\        <p class="mt-10 text-xs text-slate-500 dark:text-slate-400">
    \\            Customize this page in <code class="rounded bg-slate-100 px-1.5 py-0.5 font-mono text-slate-700 dark:bg-slate-800 dark:text-slate-300">src/pages/error.nsn</code>
    \\        </p>
    \\    </div>
    \\</div>
    \\
;

fn printCreateHelp() !void {
    std.debug.print(
        "\x1b[32mCreate a Norsa project in a new folder.\x1b[0m\n" ++
            "Usage: ns create <name>\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  The folder is named after <name> (characters a file name cannot\n" ++
            "  hold become '-'), and the name is written as APP_NAME, which also\n" ++
            "  names the standalone server `ns build --binary` writes.\n" ++
            "  The folder must not exist yet, or be empty; existing files are\n" ++
            "  never overwritten.\n",
        .{},
    );
}

/// `ns create <name>`: make a folder and scaffold a project inside it, with
/// the app name set to the folder name.
fn createProject(init: std.process.Init, raw_name: []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const slug = try fileSafeNameAlloc(allocator, raw_name);
    const cwd = std.Io.Dir.cwd();

    if (cwd.openDir(io, slug, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var walker = try dir.walk(allocator);
        defer walker.deinit();
        if (try walker.next(io)) |_| {
            std.debug.print("\x1b[31m{s}/ already exists and is not empty.\x1b[0m Pick another name.\n", .{slug});
            std.process.exit(1);
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    try cwd.createDirPath(io, slug);
    try changeWorkingDir(allocator, slug);
    try initializeProject(init, slug, slug);
}

fn roleCellText(cell: db.PgCell) ?[]const u8 {
    return switch (cell) {
        .text => |value| value,
        else => null,
    };
}

fn roleCellInteger(cell: db.PgCell) ?i64 {
    return switch (cell) {
        .integer => |value| value,
        else => null,
    };
}

fn printRoleHelp() !void {
    std.debug.print(
        "\x1b[32mManage roles and their permissions.\x1b[0m\n" ++
            "Usage: ns role <list|add|grant|revoke> [...]\n" ++
            "\x1b[34mCommands:\x1b[0m\n" ++
            "  list                          show every role and its permissions\n" ++
            "  add <name> [permission ...]   create a role (or add permissions to it)\n" ++
            "  grant <username> <role>       give a user a role\n" ++
            "  revoke <username> <role>      take a role away\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  A permission is a plain string (invoices.read, admin.*, *). Pages read\n" ++
            "  them as norsa.user.permissions and check them with can(\"invoices.read\").\n",
        .{},
    );
}

/// `ns role …`: read and edit the role tables of the project database.
fn runRole(init: std.process.Init, args: []const []const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    if (args.len == 0) return printRoleHelp();

    const settings = (try resolveDbSettings(init, io, allocator)) orelse {
        cli_style.fail("No database is configured. Run `ns init db` first.", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, settings);
    db.configured = true;
    try auth.ensureSchema(io, allocator);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sub = args[0];
    if (std.mem.eql(u8, sub, "list")) {
        const result = try db.pgQuery(io, arena,
            "SELECT r.name, rp.permission FROM norsa_roles r " ++
                "LEFT JOIN norsa_role_permissions rp ON rp.role_id = r.id " ++
                "ORDER BY r.name, rp.permission",
            &.{});
        if (result.rows.len == 0) {
            std.debug.print("No roles yet. Create one with `ns role add <name> [permission ...]`.\n", .{});
            return;
        }
        var current: []const u8 = "";
        for (result.rows) |row| {
            const name = roleCellText(row[0]) orelse continue;
            if (!std.mem.eql(u8, name, current)) {
                if (current.len > 0) std.debug.print("\n", .{});
                current = name;
                std.debug.print("{f}\n", .{cli_style.bold(name)});
            }
            if (row.len > 1) {
                if (roleCellText(row[1])) |permission| std.debug.print("  {s}\n", .{permission});
            }
        }
        return;
    }

    if (std.mem.eql(u8, sub, "add")) {
        if (args.len < 2) return printRoleHelp();
        const name = args[1];
        const find_params = [_]std.json.Value{.{ .string = name }};
        const existing = try db.pgQuery(io, arena, "SELECT id FROM norsa_roles WHERE name = $1", &find_params);
        var role_id: i64 = 0;
        if (existing.rows.len > 0) {
            role_id = roleCellInteger(existing.rows[0][0]) orelse 0;
            cli_style.warn("Role {s} already exists; adding to it", .{name});
        } else {
            const insert_params = [_]std.json.Value{.{ .string = name }};
            const inserted = try db.pgQuery(io, arena, "INSERT INTO norsa_roles (name) VALUES ($1) RETURNING id", &insert_params);
            role_id = roleCellInteger(inserted.rows[0][0]) orelse return error.NoRoleId;
            cli_style.ok("Created role {s}", .{name});
        }
        for (args[2..]) |permission| {
            const params = [_]std.json.Value{ .{ .integer = role_id }, .{ .string = permission } };
            _ = db.pgQuery(io, arena, "INSERT INTO norsa_role_permissions (role_id, permission) VALUES ($1, $2) ON CONFLICT DO NOTHING", &params) catch |err| {
                cli_style.fail("Could not add {s}: {}", .{ permission, err });
                continue;
            };
            cli_style.ok("Permission {s}", .{permission});
        }
        return;
    }

    if (std.mem.eql(u8, sub, "grant") or std.mem.eql(u8, sub, "revoke")) {
        if (args.len < 3) return printRoleHelp();
        const username = args[1];
        const role = args[2];
        const user_params = [_]std.json.Value{.{ .string = username }};
        const users = try db.pgQuery(io, arena, "SELECT id FROM norsa_users WHERE username = $1", &user_params);
        if (users.rows.len == 0) {
            cli_style.fail("No user named {s}", .{username});
            std.process.exit(1);
        }
        const user_id = roleCellInteger(users.rows[0][0]) orelse return error.NoUserId;
        const role_params = [_]std.json.Value{.{ .string = role }};
        const roles = try db.pgQuery(io, arena, "SELECT id FROM norsa_roles WHERE name = $1", &role_params);
        if (roles.rows.len == 0) {
            cli_style.fail("No role named {s}. Create it with `ns role add {s}` first.", .{ role, role });
            std.process.exit(1);
        }
        const role_id = roleCellInteger(roles.rows[0][0]) orelse return error.NoRoleId;
        const params = [_]std.json.Value{ .{ .integer = user_id }, .{ .integer = role_id } };
        if (std.mem.eql(u8, sub, "grant")) {
            _ = try db.pgQuery(io, arena, "INSERT INTO norsa_user_roles (user_id, role_id) VALUES ($1, $2) ON CONFLICT DO NOTHING", &params);
            cli_style.ok("Granted {s} to {s}", .{ role, username });
        } else {
            _ = try db.pgQuery(io, arena, "DELETE FROM norsa_user_roles WHERE user_id = $1 AND role_id = $2", &params);
            cli_style.ok("Revoked {s} from {s}", .{ role, username });
        }
        return;
    }

    return printRoleHelp();
}

fn initializeProject(init: std.process.Init, app_name_override: ?[]const u8, folder: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, "src/pages");
    try cwd.createDirPath(init.io, "public");

    // Every variable the CLI and server read, with a short example for each.
    // Database lines are commented out on purpose: a project that leaves them
    // commented runs without a database, `ns dev` then shows no database notice
    // at all, and `ns db:studio` shows setup instructions. Uncommenting them
    // makes the server probe that database at startup and report it in the page
    // corner.
    const env_template =
        \\# Norsa environment. Every variable below is optional; the commented
        \\# values are the defaults. Uncomment only what the project needs.
        \\
        \\# Port and address for `ns dev` and `ns serve`.
        \\PORT=6677
        \\# HOST=127.0.0.1
        \\
        \\# Port for the database studio (`ns db:studio`). Defaults to 4983.
        \\# STUDIO_PORT=4983
        \\
        \\# Database — used by query(sql, params) inside <norsa:script>.
        \\# Uncomment one engine; commented out, the project runs without one.
        \\#
        \\# SQLite: a file created on first use, kept out of the project root.
        \\# A DB_DATABASE ending in .db, .sqlite or .sqlite3 selects SQLite even
        \\# without DB_ENGINE.
        \\# DB_ENGINE=sqlite
        \\# DB_DATABASE=db/app.db
        \\#
        \\# PostgreSQL (the default engine). DB_CONNECTION is accepted as an
        \\# alias for DB_ENGINE.
        \\# DB_ENGINE=postgres
        \\# DB_CONNECTION=postgres
        \\# DB_HOST=127.0.0.1
        \\# DB_PORT=5432
        \\# DB_DATABASE=myapp
        \\# DB_USERNAME=postgres
        \\# DB_PASSWORD=
        \\# TLS to PostgreSQL is on by default: `require` encrypts without
        \\# verifying the server certificate, `verify-full` verifies it
        \\# against the system CA bundle (or DB_SSLROOTCERT), and `disable`
        \\# is plain TCP for a trusted local socket — a local server with
        \\# ssl = off needs it.
        \\# DB_SSLMODE=require
        \\# DB_SSLROOTCERT=
        \\
        \\# Postgres connections kept open in the pool (1..64, default 8).
        \\# DB_POOL=8
        \\
        \\# `query(sql, params)` runs project SQL with the server's database
        \\# identity, so /_norsa/query requires a signed-in session. Only
        \\# statements written in the project's own sources can run. The sample
        \\# /data page reads via <norsa:data> on the server, but its form actions
        \\# write through the browser, so `ns init data` sets this on.
        \\# QUERY_ALLOW_ANONYMOUS=1
        \\
        \\# Set this to 1 only when a TLS proxy terminates HTTPS in front of
        \\# `ns serve`, so session cookies are marked Secure from
        \\# x-forwarded-proto. Leave it unset otherwise.
        \\# TRUST_PROXY_PROTO=1
        \\
        \\# Outgoing email (`ns mail:test`). A local SMTP server such as
        \\# Stalwart on 127.0.0.1:25 needs no credentials.
        \\# MAIL_HOST=127.0.0.1
        \\# MAIL_PORT=25
        \\# MAIL_ENCRYPTION=none
        \\# MAIL_USERNAME=
        \\# MAIL_PASSWORD=
        \\# MAIL_FROM=Norsa <norsa@localhost>
        \\# MAIL_INSECURE=1
        \\
        \\# Uploaded files (`upload(file)` in scripts). Local disk storage;
        \\# files are served at /uploads/<name>.
        \\# STORAGE_PATH=storage/uploads
        \\# STORAGE_MAX_BYTES=8388608
        \\
    ;
    // The app name labels the project and names the standalone server that
    // `ns build --binary` writes. `ns create` passes it in; `ns init` asks on
    // a terminal and otherwise labels the project after its folder.
    const has_env = if (cwd.access(init.io, ".env", .{})) |_| true else |_| false;
    const has_pages = if (cwd.access(init.io, "src/pages", .{})) |_| true else |_| false;
    var app_name_buf: [128]u8 = undefined;
    var app_name: []const u8 = "my-app";
    if (std.process.currentPathAlloc(init.io, std.heap.page_allocator)) |cwd_path| {
        defer std.heap.page_allocator.free(cwd_path);
        const base = std.fs.path.basename(cwd_path);
        if (base.len > 0 and base.len <= app_name_buf.len) {
            @memcpy(app_name_buf[0..base.len], base);
            app_name = app_name_buf[0..base.len];
        }
    } else |_| {}
    if (app_name_override) |forced| {
        app_name = forced;
    } else if (!has_env and !has_pages and prompt.isInteractive(init.io)) {
        if (prompt.input(init.io, "App name", app_name, &app_name_buf) catch null) |answer| {
            const trimmed = std.mem.trim(u8, answer, " \t\r\n");
            if (trimmed.len > 0) app_name = trimmed;
        }
    }
    const app_slug = try fileSafeNameAlloc(std.heap.page_allocator, app_name);

    const env_contents = try std.fmt.allocPrint(std.heap.page_allocator, "APP_NAME={s}\n{s}", .{ app_slug, env_template });
    defer std.heap.page_allocator.free(env_contents);
    const library_created = extractStarterLibrary(init) catch |err| return err;
    const env_created = createTemplateFile(init.io, ".env", env_contents) catch |err| return err;
    const gitignore_contents = if (std.mem.eql(u8, app_slug, "norsa-server"))
        init_gitignore
    else
        try std.fmt.allocPrint(std.heap.page_allocator, "{s}{s}\n", .{ init_gitignore, app_slug });
    const gitignore_created = createTemplateFile(init.io, ".gitignore", gitignore_contents) catch |err| return err;
    const favicon_created = createTemplateFile(init.io, "public/favicon.svg", build_options.favicon) catch |err| return err;
    const index_created = createTemplateFile(init.io, "src/index.html", "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n</head>\n<body>\n    <Norsa />\n</body>\n</html>\n") catch |err| return err;
    const stylesheet_created = createTemplateFile(init.io, "src/layout.css", default_layout_css) catch |err| return err;
    const tw_editor_created = createTemplateFile(init.io, "src/norsa-tw.css", "/* Editor-only helper: lets Tailwind CSS IntelliSense resolve the\n   `@import \"norsa-tw\";` directive in src/layout.css, so utility completions\n   and hovers work in .nsn files. Not built and not served: Norsa's build\n   reads src/layout.css alone, and the server serves public/ and /_norsa.css. */\n@import \"tailwindcss\";\n") catch |err| return err;
    const layout_created = createTemplateFile(init.io, "src/pages/layout.nsn", default_layout_page) catch |err| return err;
    const page_created = createTemplateFile(init.io, "src/pages/page.nsn", build_options.welcome_page) catch |err| return err;
    const error_created = createTemplateFile(init.io, "src/pages/error.nsn", default_error_page) catch |err| return err;

    // Uncomment the SQLite block the framework picks when a project asks for a
    // single-file database, so the defaults are working out of the box. This
    // block is one choice that the project can uncomment the other one
    // uncommented and switch engines.
    const sqlite_env =
        \\# Norsa environment. Every variable below is optional; the commented
        \\# values are the defaults. Uncomment only what the project needs.
        \\
        \\# Port and address for `ns dev` and `ns serve`.
        \\PORT=6677
        \\# HOST=127.0.0.1
        \\
        \\# Port for the database studio (`ns db:studio`). Defaults to 4983.
        \\# STUDIO_PORT=4983
        \\
        \\# Database — used by query(sql, params) inside <norsa:script>.
        \\# Uncomment one engine; commented out, the project runs without one.
        \\#
        \\# SQLite: a file created on first use, kept out of the project root.
        \\# A DB_DATABASE ending in .db, .sqlite or .sqlite3 selects SQLite even
        \\# without DB_ENGINE.
        \\# DB_ENGINE=sqlite
        \\# DB_DATABASE=db/app.db
        \\#
        \\# PostgreSQL (the default engine). DB_CONNECTION is accepted as an
        \\# alias for DB_ENGINE.
        \\# DB_ENGINE=postgres
        \\# DB_CONNECTION=postgres
        \\# DB_HOST=127.0.0.1
        \\# DB_PORT=5432
        \\# DB_DATABASE=myapp
        \\# DB_USERNAME=postgres
        \\# DB_PASSWORD=
        \\# TLS to PostgreSQL is on by default: `require` encrypts without
        \\# verifying the server certificate, `verify-full` verifies it
        \\# against the system CA bundle (or DB_SSLROOTCERT), and `disable`
        \\# is plain TCP for a trusted local socket — a local server with
        \\# ssl = off needs it.
        \\# DB_SSLMODE=require
        \\# DB_SSLROOTCERT=
        \\
        \\# Postgres connections kept open in the pool (1..64, default 8).
        \\# DB_POOL=8
        \\
        \\# `query(sql, params)` runs project SQL with the server's database
        \\# identity, so /_norsa/query requires a signed-in session. Only
        \\# statements written in the project's own sources can run. The sample
        \\# /data page reads via <norsa:data> on the server, but its form actions
        \\# write through the browser, so `ns init data` sets this on.
        \\# QUERY_ALLOW_ANONYMOUS=1
        \\
        \\# Set this to 1 only when a TLS proxy terminates HTTPS in front of
        \\# `ns serve`, so session cookies are marked Secure from
        \\# x-forwarded-proto. Leave it unset otherwise.
        \\# TRUST_PROXY_PROTO=1
        \\
    ;

    // Uncomment the SQLite block the framework picks on a fresh project, so
    // the defaults are working out of the box. This block is one choice; the
    // project can uncomment the Postgres block instead and switch engines.
    _ = sqlite_env;

    std.debug.print("\n{f} v{s} project initialized\n\n", .{ cli_style.bold("Norsa"), build_options.version });
    const entry = struct {
        fn f(created: bool, path: []const u8) void {
            if (created) cli_style.ok("{s}", .{path}) else std.debug.print("{f} {f}\n", .{ cli_style.dim("-"), cli_style.dim(path) });
        }
    }.f;
    entry(env_created, ".env");
    entry(gitignore_created, ".gitignore");
    entry(favicon_created, "public/favicon.svg");
    entry(index_created, "src/index.html");
    entry(stylesheet_created, "src/layout.css");
    entry(tw_editor_created, "src/norsa-tw.css");
    entry(layout_created, "src/pages/layout.nsn");
    entry(page_created, "src/pages/page.nsn");
    entry(error_created, "src/pages/error.nsn");

    // Create the `db/` directory so a SQLite scaffold does not fail the first
    // time it writes its database file.
    createDbDir(init);
    if (library_created) {
        cli_style.ok("src/lib/ (norsa-components and tabler icons)", .{});
    } else {
        std.debug.print("{f} {f}\n", .{ cli_style.dim("-"), cli_style.dim("src/lib/") });
    }

    // Scaffolding done: the one question a new project has to answer before
    // `query(sql, params)` can do anything is which database it talks to. A
    // terminal is asked; a piped `ns init` (a script, CI) is never left waiting
    // for an answer it cannot give, and gets the next-steps list instead.
    const configured = try resolveDbSettings(init, init.io, std.heap.page_allocator);
    if (configured) |settings| {
        // Run again in a project that already chose: report the choice instead
        // of asking to replace it.
        printCurrentDatabase(settings);
        // A project with a configured database gets the same sample /data page
        // that `ns init db` writes.
        try scaffoldDataPage(init);
    } else if (prompt.isInteractive(init.io)) {
        var name_buf: [512]u8 = undefined;
        if (try askDatabase(init.io, &name_buf)) |chosen| {
            try writeDbEnv(init.io, std.heap.page_allocator, chosen.engine, chosen.name);
            warnEnvOverride(init);
            printDatabaseConfigured(chosen.engine, chosen.name);
            // The first run that configures a database also gets the sample
            // /data page, so `ns init` leaves a usable CRUD example behind
            // just like `ns init db` does.
            try scaffoldDataPage(init);
        } else {
            std.debug.print("No database written. `ns init db` asks the same questions whenever you're ready.\n", .{});
        }
    }
    // The API example ships with every new project, so the welcome page's
    // live demo and src/api/notes/page.nsn agree from the first run.
    try scaffoldApiPage(init);
    printNextSteps(folder);
}

/// The commands worth knowing about once a project exists. `ns init` prints
/// this last, so it stays on screen after the file list scrolls away.
fn printNextSteps(folder: ?[]const u8) void {
    std.debug.print("\n{f}\n\n", .{cli_style.bold("What's next?")});
    var step: usize = 1;
    if (folder) |name| {
        var cd_buf: [256]u8 = undefined;
        std.debug.print("  {d}  {f}\n", .{ step, cli_style.cyan(std.fmt.bufPrint(&cd_buf, "cd {s}", .{name}) catch "cd") });
        step += 1;
    }
    std.debug.print("  {d}  {f}\n", .{ step, cli_style.cyan("ns dev --open") });
    step += 1;
    std.debug.print("  {d}  {f}\n", .{ step, cli_style.cyan("ns init db") });
    std.debug.print("{f}\n", .{cli_style.dim("     configure SQLite or PostgreSQL in .env")});
    step += 1;
    std.debug.print("  {d}  {f}\n", .{ step, cli_style.cyan("ns init auth") });
    std.debug.print("{f}\n", .{cli_style.dim("     add the /auth and /protected demo pages (needs a database)")});
    step += 1;
    std.debug.print("  {d}  {f}\n", .{ step, cli_style.cyan("ns build --binary") });
    std.debug.print("{f}\n", .{cli_style.dim("     dist/ + standalone production server")});
    std.debug.print("\n{f} {f}\n", .{ cli_style.dim("Docs:"), cli_style.cyan("https://sadikahasan6.github.io/norsa/") });
}

/// The answer to the database question: an engine, plus what the engine is
/// pointed at — a file path for SQLite, a database name for PostgreSQL.
const ChosenDatabase = struct {
    engine: db.Engine,
    name: []const u8,
};

/// The engine question, shared by `ns init` and `ns init db`. Null means the
/// question was skipped, which the caller reports rather than treats as a
/// failure.
fn askEngine(io: std.Io) !?db.Engine {
    const options = [_]prompt.Option{
        .{ .value = "sqlite", .label = "SQLite", .description = "a local file — no server to install or run" },
        .{ .value = "postgres", .label = "PostgreSQL", .description = "a server you run locally or in the cloud" },
        .{ .value = "none", .label = "None", .description = "leave the project database-free for now" },
    };
    const answer = (try prompt.select(io, "Which database do you want to use?", &options, 0)) orelse return null;
    if (answer == 0) return db.Engine.sqlite;
    if (answer == 1) return db.Engine.postgres;
    return null;
}

/// The question that follows the engine: the file SQLite creates, or the
/// database PostgreSQL should be pointed at.
fn askName(io: std.Io, engine: db.Engine, buf: []u8) !?[]const u8 {
    if (engine == .sqlite) return try prompt.input(io, "SQLite database file path", default_sqlite_path, buf);
    return try prompt.input(io, "PostgreSQL database name", "myapp", buf);
}

/// Both questions as one answer, for `ns init`. Null means the user skipped
/// one of them; `name_buf` is the storage a typed name is copied into.
fn askDatabase(io: std.Io, name_buf: []u8) !?ChosenDatabase {
    const engine = (try askEngine(io)) orelse return null;
    const name = (try askName(io, engine, name_buf)) orelse return null;
    return .{ .engine = engine, .name = name };
}

fn printSkipped() void {
    std.debug.print("Skipped — nothing was written. `ns init db` asks again whenever you're ready.\n", .{});
}

/// Stops `ns init db` and `ns init auth` when the working directory is not a
/// project: writing `.env` files into unrelated directories is worse than a
/// message saying where the command belongs.
fn requireProject(io: std.Io, command: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const has_pages = if (cwd.access(io, "src/pages", .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    const has_env = if (cwd.access(io, ".env", .{})) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (has_pages or has_env) return;

    std.debug.print(
        "\x1b[31m`{s}` has to run inside a Norsa project.\x1b[0m\n" ++
            "This directory has neither src/pages nor .env. Create a project first:\n" ++
            "  ns init\n  {s}\n",
        .{ command, command },
    );
    std.process.exit(1);
}

/// Flags of `ns init db`. Anything left unset is either asked for (a terminal)
/// or defaulted, never guessed from the current environment.
const InitDbOptions = struct {
    engine: ?db.Engine = null,
    database: ?[]const u8 = null,
    force: bool = false,
    help: bool = false,
};

const InitDbArgsError = error{ MissingEngine, MissingDatabase, UnknownEngine, UnknownOption };

fn parseInitDbArgs(args: []const []const u8) InitDbArgsError!InitDbOptions {
    var options: InitDbOptions = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const argument = args[index];
        if (std.mem.eql(u8, argument, "--force")) {
            options.force = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) {
            options.help = true;
            continue;
        }
        if (std.mem.eql(u8, argument, "--engine") or std.mem.startsWith(u8, argument, "--engine=")) {
            const value: []const u8 = if (std.mem.eql(u8, argument, "--engine")) blk: {
                index += 1;
                if (index >= args.len) return error.MissingEngine;
                break :blk args[index];
            } else argument["--engine=".len..];
            options.engine = parseEngine(value) orelse return error.UnknownEngine;
            continue;
        }
        if (std.mem.eql(u8, argument, "--database") or std.mem.startsWith(u8, argument, "--database=")) {
            options.database = if (std.mem.eql(u8, argument, "--database")) blk: {
                index += 1;
                if (index >= args.len) return error.MissingDatabase;
                break :blk args[index];
            } else argument["--database=".len..];
            continue;
        }
        return error.UnknownOption;
    }
    return options;
}

/// The engine a value names, accepting the spellings people reach for. Null
/// means the value names nothing the project can run.
fn parseEngine(value: []const u8) ?db.Engine {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    if (std.ascii.eqlIgnoreCase(trimmed, "sqlite") or std.ascii.eqlIgnoreCase(trimmed, "sqlite3")) return db.Engine.sqlite;
    if (std.ascii.eqlIgnoreCase(trimmed, "postgres") or std.ascii.eqlIgnoreCase(trimmed, "postgresql")) return db.Engine.postgres;
    return null;
}

fn createDbDir(init: std.process.Init) void {
    const cwd = std.Io.Dir.cwd();
    // Create the directory so the scaffold does not fail when `db/` did not
    // exist yet.
    cwd.createDirPath(init.io, "db") catch {};
}

/// `ns init db`: point the project at a database by writing the engine and
/// the database name into `.env`.
///
/// On a terminal both questions are asked the way a project initializer asks
/// them; a script passes `--engine`/`--database` instead and gets the
/// documented defaults when it passes neither.
const migrations_readme =
    \\# Migrations
    \\
    \\Every `*.sql` file in this folder is a schema migration. Add files
    \\named in order (`0001_create_invoices.sql`, `0002_add_totals.sql`, …);
    \\`ns dev` and `ns serve` apply the pending ones at startup, each in
    \\its own transaction, and record them in the `norsa_migrations` table
    \\with a checksum of the file. Run `ns db:migrate` to apply by hand.
    \\
    \\Never edit a migration that has been applied — the checksum check
    \\refuses to start. Add a new file instead.
    \\
;

fn initializeDatabase(init: std.process.Init, options: InitDbOptions) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    try requireProject(io, "ns init db");

    // Scaffold the sample todo data page regardless of whether the database
    // is being configured for the first time or already exists, so `ns init db`
    // always leaves a usable /data page behind.
    try scaffoldDataPage(init);

    const existing = try resolveDbSettings(init, io, allocator);
    if (existing) |settings| {
        if (!options.force and options.engine == null and options.database == null) {
            printCurrentDatabase(settings);
            std.debug.print("Use `ns init db --force` to replace it.\n", .{});
            return;
        }
    }

    const interactive = prompt.isInteractive(io);

    // Engine: an explicit flag wins; a database name that looks like a file
    // decides it by the same rule `resolveDbSettings` applies at runtime;
    // otherwise the question is asked, or its default taken.
    var engine: db.Engine = undefined;
    if (options.engine) |value| {
        engine = value;
    } else if (options.database) |name| {
        engine = if (looksLikeSqliteFile(name)) db.Engine.sqlite else db.Engine.postgres;
    } else if (interactive) {
        engine = (try askEngine(io)) orelse return printSkipped();
    } else {
        engine = .sqlite;
    }

    var name_buf: [512]u8 = undefined;
    var database: []const u8 = undefined;
    if (options.database) |value| {
        database = value;
    } else if (interactive) {
        database = (try askName(io, engine, &name_buf)) orelse return printSkipped();
    } else {
        database = if (engine == .sqlite) default_sqlite_path else "myapp";
    }
    if (database.len == 0) database = if (engine == .sqlite) default_sqlite_path else "myapp";

    try writeDbEnv(io, allocator, engine, database);
    warnEnvOverride(init);
    printDatabaseConfigured(engine, database);
    // The sample page scaffolded above reads `todos` through a server-seeded
    // data block, so create its table now while the choice is fresh.
    ensureDataTable(init);
    // The migrations folder the servers apply at startup (see migrate.zig):
    // created once, with a README explaining the convention.
    {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, "migrations");
        _ = createTemplateFile(io, "migrations/README.md", migrations_readme) catch {};
    }
    std.debug.print("Next: `ns init auth`, then `ns dev`.\n", .{});
}

fn printCurrentDatabase(settings: DbSettings) void {
    if (settings.engine == .sqlite) {
        std.debug.print("Database already configured: \x1b[36msqlite {s}\x1b[0m\n", .{settings.database});
    } else {
        std.debug.print("Database already configured: \x1b[36m{s}@{s}:{d}/{s}\x1b[0m\n", .{ settings.user, settings.host, settings.port, settings.database });
    }
}

fn printDatabaseConfigured(engine: db.Engine, database: []const u8) void {
    if (engine == .sqlite) {
        std.debug.print(
            "Database configured: \x1b[36msqlite {s}\x1b[0m\n" ++
                "The file is created on first use.\n",
            .{database},
        );
    } else {
        std.debug.print(
            "Database configured: \x1b[36mpostgres {s}\x1b[0m\n" ++
                "Set DB_HOST, DB_PORT, DB_USERNAME, DB_PASSWORD and DB_SSLMODE in .env if they differ from the defaults.\n",
            .{database},
        );
    }
}

/// An exported `DB_*` wins over `.env`, so a value in the environment would
/// quietly ignore what was just written. Say so instead of letting the user
/// find out when the studio connects somewhere else.
fn warnEnvOverride(init: std.process.Init) void {
    for ([_][]const u8{ "DB_ENGINE", "DB_CONNECTION", "DB_DATABASE" }) |key| {
        if (getEnv(init, key)) |value| {
            std.debug.print(
                "\x1b[33mnote:\x1b[0m {s}={s} is set in the environment, which wins over .env.\n",
                .{ key, value },
            );
            return;
        }
    }
}

/// Source files live in `src/` and the archive is handed out from `public/`,
/// so a SQLite database is written into `db/` and never needs to share the
/// root with those directories. Nothing inside `db/` is part of the site's
/// public assets.
fn isProjectSourceRoot(directory: []const u8) bool {
    return std.mem.eql(u8, directory, "src") or std.mem.eql(u8, directory, "public") or std.mem.eql(u8, directory, "asset");
}

/// `.env` files are small settings lists; 64 KiB is far past any real one, so
/// a file that grows past it is not a settings list.
const env_file_limit = 64 * 1024;

/// What `.env` looks like when `ns init db` meets a project that never had one.
const fresh_env_header =
    \\# Norsa environment. Created by `ns init db`; every setting is optional.
    \\
;

/// Writes the engine and the database name into `.env`, creating the file when
/// the project does not have one. Nothing else is touched: a project that set
/// DB_HOST or a port keeps those settings exactly as they are.
fn writeDbEnv(io: std.Io, allocator: std.mem.Allocator, engine: db.Engine, database: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const contents = cwd.readFileAlloc(io, ".env", allocator, .limited(env_file_limit)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, fresh_env_header),
        else => return err,
    };
    defer allocator.free(contents);

    // Keep the key the project already uses: DB_ENGINE when it has one, the
    // DB_CONNECTION alias when that is what is set. Adding an active line for
    // the other key would leave two engines in one file, and the one the
    // project did not write would never be read.
    const engine_key: []const u8 = if (activeEnvLine(contents, "DB_ENGINE"))
        "DB_ENGINE"
    else if (activeEnvLine(contents, "DB_CONNECTION"))
        "DB_CONNECTION"
    else
        "DB_ENGINE";

    const engine_value: []const u8 = if (engine == .sqlite) "sqlite" else "postgres";
    const with_engine = try setEnvValue(allocator, contents, engine_key, engine_value);
    defer allocator.free(with_engine);
    const updated = try setEnvValue(allocator, with_engine, "DB_DATABASE", database);
    defer allocator.free(updated);

    try cwd.writeFile(io, .{ .sub_path = ".env", .data = updated });
}

/// The one note both notices print.
const anonymous_query_warning =
    "\x1b[33mnote:\x1b[0m the /data page runs its query(...) calls in the browser, but QUERY_ALLOW_ANONYMOUS is off: `ns dev` and `ns serve` answer them with 401 sign in required. Set QUERY_ALLOW_ANONYMOUS=1 to use the page.";

/// Whether startup says the sample page's queries are refused.
fn dataPageNeedsWarning(has_page: bool, allow_anonymous: bool) bool {
    return has_page and !allow_anonymous;
}

/// Warns at startup when the project ships `/data` but its queries are
/// refused. The note at scaffold time cannot help a project that changed the
/// setting later, so both servers say it again before the first request.
fn warnDataPageNeedsAnonymousQueries(init: std.process.Init, allow_anonymous: bool) void {
    if (allow_anonymous) return;
    const has_page = if (std.Io.Dir.cwd().access(init.io, "src/pages/data/page.nsn", .{})) |_| true else |_| false;
    if (!dataPageNeedsWarning(has_page, allow_anonymous)) return;
    std.debug.print("{s}\n", .{anonymous_query_warning});
}

/// What `ns init data` does about the setting for a newly written page.
const AnonymousQueryAction = enum { none, warn, enable };

/// `allowed` is the answer the servers give; `exported` and `in_env` say where
/// an off answer comes from.
fn anonymousQueryAction(allowed: bool, exported: bool, in_env: bool) AnonymousQueryAction {
    if (allowed) return .none;
    if (exported or in_env) return .warn;
    return .enable;
}

/// Turns `QUERY_ALLOW_ANONYMOUS=1` on for a newly written `/data` page.
///
/// The page calls `query(...)` from the browser, and the endpoint refuses that
/// without a session. The decision comes from `resolveQueryAllowAnonymous`
/// with the default `ns serve` uses, so the line written here and the server
/// that reads it agree. An answer the project already gave is kept: the note
/// says what it costs instead of changing a security setting behind the
/// operator's back.
fn enableAnonymousQueries(init: std.process.Init) void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const allowed = resolveQueryAllowAnonymous(init, io, allocator, false) catch return;

    const contents = std.Io.Dir.cwd().readFileAlloc(io, ".env", allocator, .limited(env_file_limit)) catch |err| switch (err) {
        error.FileNotFound => allocator.dupe(u8, fresh_env_header) catch return,
        else => return,
    };
    defer allocator.free(contents);

    const exported = getEnv(init, "QUERY_ALLOW_ANONYMOUS") != null;
    switch (anonymousQueryAction(allowed, exported, activeEnvLine(contents, "QUERY_ALLOW_ANONYMOUS"))) {
        .none => return,
        .warn => {
            std.debug.print("{s}\n", .{anonymous_query_warning});
            return;
        },
        .enable => {},
    }

    const updated = setEnvValue(allocator, contents, "QUERY_ALLOW_ANONYMOUS", "1") catch return;
    defer allocator.free(updated);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ".env", .data = updated }) catch return;
    std.debug.print("Anonymous queries: \x1b[32menabled\x1b[0m QUERY_ALLOW_ANONYMOUS=1 in .env for the /data page\n", .{});
}

/// The `KEY` of a `KEY=value` line, with whitespace and an optional leading
/// `#` removed, so commented examples are found by the same rule as live
/// settings. Null when the line assigns nothing.
fn envLineName(line: []const u8) ?[]const u8 {
    var rest = std.mem.trim(u8, line, " \t\r");
    if (rest.len == 0) return null;
    if (rest[0] == '#') rest = std.mem.trimStart(u8, rest[1..], " \t");
    const equals = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
    const name = std.mem.trim(u8, rest[0..equals], " \t");
    if (name.len == 0) return null;
    return name;
}

/// The right-hand side of a `KEY=value` line, unquoted. Null when the line has
/// no `=`.
fn envLineValue(line: []const u8) ?[]const u8 {
    const equals = std.mem.indexOfScalar(u8, line, '=') orelse return null;
    const value = std.mem.trim(u8, line[equals + 1 ..], " \t\r\"'");
    if (value.len == 0) return null;
    return value;
}

/// True when `.env` carries an uncommented line for `key`: the setting is on,
/// whatever its value is.
fn activeEnvLine(contents: []const u8, key: []const u8) bool {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const name = envLineName(trimmed) orelse continue;
        if (std.mem.eql(u8, name, key)) return true;
    }
    return false;
}

/// The heading a key belongs to: `DB_DATABASE` and `DB_ENGINE` are both `DB`,
/// `PORT` is `PORT`. Settings of one heading describe one thing, so they should
/// end up next to each other in the file.
fn keyGroup(key: []const u8) []const u8 {
    const underscore = std.mem.indexOfScalar(u8, key, '_') orelse return key;
    return key[0..underscore];
}

fn printInitAdminHelp() !void {
    std.debug.print(
        "\x1b[32mGenerate an admin panel from the project database.\x1b[0m\n" ++
            "Usage: ns init admin\n" ++
            "\x1b[34mNotes:\x1b[0m\n" ++
            "  Writes CRUD pages under src/pages/+admin/ (protected by the +folder\n" ++
            "  convention) for every user table: an overview, a searchable list\n" ++
            "  and an edit/create page. Pages are ordinary .nsn files built with\n" ++
            "  norsa-components - edit or delete them freely. Needs a configured\n" ++
            "  database (`ns init db`).\n",
        .{},
    );
}

fn initializeAdmin(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    try requireProject(io, "ns init admin");
    const configured = (try resolveDbSettings(init, io, allocator)) orelse {
        std.debug.print("No database is configured. Run `ns init db` first.\n", .{});
        std.process.exit(2);
    };
    try applyDbSettings(io, configured);
    const tables = admin.readSchema(io, allocator) catch |err| {
        std.debug.print("\x1b[31mCould not read the schema: {}\x1b[0m\n", .{err});
        std.process.exit(1);
    };
    defer admin.freeSchema(allocator, tables);
    if (tables.len == 0) {
        std.debug.print("No tables found in the database. Create some first.\n", .{});
        return;
    }
    try admin.generate(init, tables);
    std.debug.print("Admin pages: \x1b[32mcreated src/pages/+admin/\x1b[0m for {d} table(s).\n", .{tables.len});
}

/// `ns init mail`: writes the MAIL_* block into `.env` with local defaults.
fn initializeMail(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    try requireProject(io, "ns init mail");

    const cwd = std.Io.Dir.cwd();
    var contents = cwd.readFileAlloc(io, ".env", allocator, .limited(env_file_limit)) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, fresh_env_header),
        else => return err,
    };
    const settings = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "MAIL_HOST", .value = "127.0.0.1" },
        .{ .key = "MAIL_PORT", .value = "25" },
        .{ .key = "MAIL_ENCRYPTION", .value = "none" },
        .{ .key = "MAIL_FROM", .value = "Norsa <norsa@localhost>" },
    };
    for (settings) |setting| {
        const next = try setEnvValue(allocator, contents, setting.key, setting.value);
        allocator.free(contents);
        contents = next;
    }
    try cwd.writeFile(io, .{ .sub_path = ".env", .data = contents });
    allocator.free(contents);

    std.debug.print("Mail configured: SMTP \x1b[36m{s}:{s}\x1b[0m. Edit MAIL_* in .env for another server.\n", .{ "127.0.0.1", "25" });
    std.debug.print("Send a test with \x1b[36mns mail:test --to you@example.com\x1b[0m.\n", .{});
}

/// Rewrites the lines for `key` so `key=value` is what the `.env` reader finds
/// next, and leaves every other line alone.
///
/// The line that already carries the setting keeps its place: a live line is
/// updated where it stands. When nothing is live, the commented example whose
/// value *is* the new value is switched on — that example belongs to the block
/// that describes this very choice, so the setting never ends up sitting under a
/// heading that contradicts it. Any other value has no example to belong to and
/// is written beside the live settings of its own group, so `DB_ENGINE` and
/// `DB_DATABASE` stay together instead of one landing at the top of the file
/// and the other at the bottom.
fn setEnvValue(allocator: std.mem.Allocator, contents: []const u8, key: []const u8, value: []const u8) ![]u8 {
    const replacement = try std.fmt.allocPrint(allocator, "{s}={s}", .{ key, value });
    defer allocator.free(replacement);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var split = std.mem.splitScalar(u8, contents, '\n');
    while (split.next()) |line| try lines.append(allocator, line);
    // A file ending in a newline splits into a trailing empty piece: that
    // piece *is* the newline, so the rebuild drops it and terminates every
    // line itself.
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) lines.items.len -= 1;

    var live: ?usize = null;
    var commented_exact: ?usize = null;
    var group_neighbour: ?usize = null;
    const group = keyGroup(key);
    for (lines.items, 0..) |line, index| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const is_comment = trimmed.len > 0 and trimmed[0] == '#';
        const name = envLineName(trimmed) orelse continue;
        if (!std.mem.eql(u8, name, key)) {
            // The last live setting of the same group: the spot a brand new
            // setting of this group belongs in.
            if (!is_comment and std.mem.eql(u8, keyGroup(name), group)) group_neighbour = index;
            continue;
        }
        if (!is_comment) {
            if (live == null) live = index;
            continue;
        }
        const line_value = envLineValue(trimmed) orelse continue;
        if (commented_exact == null and std.mem.eql(u8, line_value, value)) commented_exact = index;
    }

    const target = live orelse commented_exact;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines.items, 0..) |line, index| {
        if (target == index) {
            try out.appendSlice(allocator, replacement);
        } else {
            try out.appendSlice(allocator, line);
        }
        try out.append(allocator, '\n');
        if (target == null and group_neighbour != null and index == group_neighbour.?) {
            try out.appendSlice(allocator, replacement);
            try out.append(allocator, '\n');
        }
    }
    if (target == null and group_neighbour == null) {
        try out.appendSlice(allocator, replacement);
        try out.append(allocator, '\n');
    }
    return try out.toOwnedSlice(allocator);
}

/// `ns init auth`: the two demo pages from `asset/`, written only when the
/// project has a database that actually answers.
///
/// The command refuses to run without one: accounts and sessions live in the
/// database, so a project that cannot reach it would get auth pages that only
/// ever fail. The refusal prints the step that fixes it instead.
fn initializeAuth(init: std.process.Init) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    try requireProject(io, "ns init auth");

    const configured = try resolveDbSettings(init, io, allocator);
    if (configured) |settings| {
        applyDbSettings(io, settings) catch |err| {
            std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ settings.database, err });
            std.process.exit(1);
        };
        db.probe(io) catch |err| {
            var where_buf: [240]u8 = undefined;
            var detail_buf: [400]u8 = undefined;
            const reason = if (err == error.TlsUnsupported)
                db.tlsHint(dbWhere(settings, &where_buf), &detail_buf)
            else if (db.last_error.len > 0)
                db.last_error
            else
                @errorName(err);
            std.debug.print(
                "\x1b[31mThe database did not answer: {s}\x1b[0m\n" ++
                    "Start it (or fix DB_HOST, DB_PORT, DB_USERNAME, DB_PASSWORD, DB_SSLMODE in .env) and run `ns init auth` again.\n",
                .{reason},
            );
            std.process.exit(1);
        };
    } else {
        std.debug.print(
            "\x1b[31mNo database is configured, so the auth pages would have nowhere to store\n" ++
                "accounts and sessions.\x1b[0m Configure one first, then run `ns init auth` again:\n  ns init db\n  ns init db --engine postgres\n  ns init db --engine sqlite\n",
            .{},
        );
        std.process.exit(1);
    }

    // The tables are created here rather than by the first signup so the demo
    // works the moment `ns dev` starts.
    auth.ensureSchema(io, allocator) catch |err| {
        std.debug.print("\x1b[31mCould not create the auth tables: {}\x1b[0m\n", .{err});
        std.process.exit(1);
    };

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "src/pages/auth");
    try cwd.createDirPath(io, "src/pages/+protected");
    const auth_created = createTemplateFile(io, "src/pages/auth/page.nsn", build_options.auth_page) catch |err| return err;
    const protected_created = createTemplateFile(io, "src/pages/+protected/page.nsn", build_options.protected_page) catch |err| return err;
    const error_updated = addAuthRedirectToErrorPage(io) catch |err| return err;

    std.debug.print(
        "Auth pages: \x1b[32m{s}src/pages/auth/page.nsn\x1b[0m\n{s}src/pages/+protected/page.nsn\nAuth tables created.\nNext: `ns dev`, then open http://127.0.0.1:6677/auth\n",
        .{
            if (auth_created) "created " else "kept existing ",
            if (protected_created) "created " else "kept existing ",
        },
    );
    if (error_updated) {
        std.debug.print("Updated \x1b[32msrc/pages/error.nsn\x1b[0m: 401 pages go to /auth\n", .{});
    }
}

/// The `ns init auth` block for the error page: a 401 is the server refusing a
/// page for the current session, so the visitor is sent to sign in instead of
/// being shown an error they cannot act on. A 404 keeps the error page: the
/// url simply does not exist, signed in or not.
const auth_error_redirect =
    \\<norsa:script>
    \\    // 401 means the server refused this page for the current session:
    \\    // send the visitor to sign in instead of showing an error page.
    \\    if (page.status === 401) goto("/auth");
    \\</norsa:script>
    \\
    \\
;

/// Puts the 401 redirect in front of `src/pages/error.nsn`, creating a plain
/// error page when the project has none (a project scaffolded before the error
/// page existed). An error page that already reads `page.status` is left alone,
/// so running `ns init auth` twice changes nothing.
fn addAuthRedirectToErrorPage(io: Io) !bool {
    const allocator = std.heap.page_allocator;
    const path = "src/pages/error.nsn";

    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = auth_error_redirect ++ default_error_page });
            return true;
        },
        else => return err,
    };
    defer allocator.free(existing);

    // The default page already renders `{page.status}`, so the marker is the
    // redirect statement itself rather than the name it reads.
    if (std.mem.indexOf(u8, existing, "page.status === 401") != null) return false;

    const updated = try std.fmt.allocPrint(allocator, "{s}{s}", .{ auth_error_redirect, existing });
    defer allocator.free(updated);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = updated });
    return true;
}

/// Unpacks the starter components that ship inside the binary into `src/lib`.
/// The archive is a snapshot of the example's `src/lib`. Extraction is skipped
/// when the directory already exists, so running `ns init` again never
/// overwrites components the project has edited.
fn extractStarterLibrary(init: std.process.Init) !bool {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    if (cwd.openDir(io, "src/lib", .{})) |dir_value| {
        var dir = dir_value;
        dir.close(io);
        return false;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    var source = std.Io.Reader.fixed(build_options.lib_archive);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var decompress = std.compress.flate.Decompress.init(&source, .gzip, &window);

    var src_dir = try cwd.openDir(io, "src", .{});
    defer src_dir.close(io);
    try std.tar.extract(io, src_dir, &decompress.reader, .{ .exclude_empty_directories = true });
    return true;
}

fn initializeAuthProject(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, "src/pages");
    try cwd.createDirPath(init.io, "src/pages/+protected");

    const auth_created = createTemplateFile(init.io, "src/pages/auth.nsn", build_options.auth_nsn) catch |err| return err;
    const protected_created = createTemplateFile(init.io, "src/pages/+protected/page.nsn", build_options.protected_nsn) catch |err| return err;

    std.debug.print("Norsa v{s} Auth project initialized: \n{s}src/pages/auth.nsn\n{s}src/pages/+protected/page.nsn\n", .{
        build_options.version,
        if (auth_created) "created " else "kept existing ",
        if (protected_created) "created " else "kept existing ",
    });
}

fn initializeData(init: std.process.Init) !void {
    try requireProject(init.io, "ns init data");
    try scaffoldDataPage(init);
}

/// Writes the sample API route into an initialized project; an existing file
/// is kept. It answers /api/notes over the same `todos` table as /data.
fn scaffoldApiPage(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, "src/api/notes") catch {};
    const created = createTemplateFile(io, "src/api/notes/page.nsn", build_options.api_nsn) catch |err| {
        std.debug.print("\x1b[33mCould not scaffold the API example: {}\x1b[0m\n", .{err});
        return err;
    };
    if (created) cli_style.ok("src/api/notes/page.nsn", .{}) else std.debug.print("{f} {f}\n", .{ cli_style.dim("-"), cli_style.dim("src/api/notes/page.nsn") });
    ensureDataTable(init);
}

/// Creates the sample page's `todos` table when the configured database
/// answers. The page reads through a server-seeded `<norsa:data>` block,
/// which runs before any browser script could create the table, so init
/// creates it instead. Best-effort by design: `ns init db` also works when
/// the database server is not started yet, so a failed connection warns
/// rather than failing the command that just wrote a valid `.env`.
fn ensureDataTable(init: std.process.Init) void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const settings = (resolveDbSettings(init, io, allocator) catch return) orelse return;
    applyDbSettings(io, settings) catch |err| {
        std.debug.print("\x1b[33mCould not create the sample `todos` table ({s}): start the database and run `ns init data` again, or /data will fail to render.\x1b[0m\n", .{@errorName(err)});
        return;
    };
    db.configured = true;
    const ddl = if (settings.engine == .sqlite)
        "CREATE TABLE IF NOT EXISTS todos (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, completed INTEGER NOT NULL DEFAULT 0)"
    else
        "CREATE TABLE IF NOT EXISTS todos (id INTEGER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, title TEXT NOT NULL, completed INTEGER NOT NULL DEFAULT 0)";
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = db.pgQuery(io, arena_state.allocator(), ddl, &.{}) catch |err| {
        std.debug.print("\x1b[33mCould not create the sample `todos` table ({s}): run `ns init data` again once the database answers, or /data will fail to render.\x1b[0m\n", .{@errorName(err)});
    };
}

/// Writes the sample todo page into an initialized project; an existing page
/// is kept. `ns init` (once it configures a database), `ns init db` and
/// `ns init data` all leave the same /data page behind.
fn scaffoldDataPage(init: std.process.Init) !void {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, "src/pages/data") catch {};
    const created = createTemplateFile(io, "src/pages/data/page.nsn", build_options.data_nsn) catch |err| {
        std.debug.print("\x1b[33mCould not scaffold the data page: {}\x1b[0m\n", .{err});
        return err;
    };
    std.debug.print("Data page: \x1b[32m{s}src/pages/data/page.nsn\x1b[0m\n", .{
        if (created) "created " else "kept existing ",
    });
    // Only the run that writes the page touches `.env`: a page the project
    // already had keeps the answer it was written with.
    if (created) enableAnonymousQueries(init);
    ensureDataTable(init);
}

fn createTemplateFile(io: Io, path: []const u8, contents: []const u8) !bool {
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        if (err == error.PathAlreadyExists) return false;
        return err;
    };
    defer file.close(io);
    try file.writeStreamingAll(io, contents);
    return true;
}

/// `ns build`: render the project into `dist/` and report what was written.
/// `--static` writes the same documents, all public files and no server-only
/// routes into `dist-static/`; `static_path` is the base URL that build
/// serves from and is recorded beside the output.
fn buildBundle(init: std.process.Init, minify_output: bool, static_site: bool, static_path: []const u8) !void {
    const output_dir = if (static_site) "dist-static" else "dist";
    // Server data blocks bake their rows at build time, so a configured
    // database must be applied before any route renders; a project with no
    // `DB_*` settings builds with empty seeds, like `query()` on a static host.
    if (try resolveDbSettings(init, init.io, std.heap.page_allocator)) |settings| {
        applyDbSettings(init.io, settings) catch |err| {
            std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ settings.database, err });
            return err;
        };
    }
    const report = production.build(init.io, std.heap.page_allocator, .{
        .minify_output = minify_output,
        .static_site = static_site,
        .output_dir = output_dir,
        .base = static_path,
    }) catch |err| switch (err) {
        error.NoPages => {
            std.debug.print("\x1b[31mNo src/pages directory to build. Run ns build from a project root.\x1b[0m\n", .{});
            std.process.exit(1);
        },
        else => {
            std.debug.print("\x1b[31mBuild failed: {}\x1b[0m\n", .{err});
            std.process.exit(1);
        },
    };

    // `.env` is not served: production reads the environment, which is what a
    // process manager sets. The file still configures the port for this CLI,
    // exactly as it does for `ns dev`.
    std.debug.print(
        "Built \x1b[32m{d}\x1b[0m route(s) and \x1b[32m{d}\x1b[0m asset(s) into \x1b[34m{s}/\x1b[0m — {d} B html, {d} B css{s}{s}\n",
        .{ report.routes, report.assets, output_dir, report.html_bytes, report.css_bytes, if (minify_output) " (minified)" else "", if (static_site) " (static site)" else "" },
    );
    if (static_site and !std.mem.eql(u8, static_path, "/")) {
        std.debug.print(
            "\x1b[36mBase path\x1b[0m {s}\x1b[36m — upload the dist-static contents there; \x1b[34mns serve --static\x1b[0m\x1b[36m preview serves the same way\n",
            .{static_path},
        );
    }
    if (static_site and report.dynamic_routes > 0) {
        std.debug.print(
            "\x1b[33m{d}\x1b[0m dynamic/protected route(s) skipped: a static site has no server to resolve them\n",
            .{report.dynamic_routes},
        );
    }
    if (report.redirects > 0) {
        if (static_site) {
            std.debug.print(
                "\x1b[33m{d}\x1b[0m redirecting route(s) left out of the static build: a redirect needs a server\n",
                .{report.redirects},
            );
        } else {
            std.debug.print(
                "\x1b[32m{d}\x1b[0m redirecting route(s) left to \x1b[34mns serve\x1b[0m: they answer a 302 instead of a document\n",
                .{report.redirects},
            );
        }
    }
}

/// `ns build --binary`: write the precompiled production server beside the
/// project. The bytes come from the framework binary itself, so a project does
/// not need `zig` (or any build step) to get a runnable, standalone server.
fn writeStandaloneBinary(init: std.process.Init) !void {
    const io = init.io;
    const builtin = @import("builtin");
    const base = try standaloneNameAlloc(std.heap.page_allocator, init);
    const name = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(std.heap.page_allocator, "{s}.exe", .{base})
    else
        base;
    // The generated module embeds the compiled server inside its own package,
    // so `ns` can write it out without a Zig installation in the project.
    const bytes = @import("standalone_bytes").bytes;
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = name, .data = bytes });
    if (builtin.os.tag != .windows) {
        cwd.setFilePermissions(io, name, std.Io.File.Permissions.executable_file, .{}) catch {};
    }
    std.debug.print(
        "Standalone production server: \x1b[32m{s}\x1b[0m ({d} B) — run \x1b[36m./{s} --port 6677\x1b[0m from the project root\n",
        .{ name, bytes.len, name },
    );
}

/// `ns build --vercel`: write `dist-vercel/` ready to deploy. `bin/` holds the
/// server and nothing else: the bundle in `bin/dist/` next to it, because the
/// server reads `dist/` from its working directory. The binary is the x86_64
/// Linux server embedded in `ns`, so the folder is the same whatever machine
/// ran the build, and it is stripped to the smallest form.
/// Copies every file under `src_dir` into `dst_dir`, keeping the relative
/// paths. A missing source directory is reported as `error.FileNotFound` so
/// the caller can treat it as optional.
fn copyTree(io: std.Io, allocator: std.mem.Allocator, src_dir: []const u8, dst_dir: []const u8) !void {
    var source = try std.Io.Dir.cwd().openDir(io, src_dir, .{ .iterate = true });
    defer source.close(io);

    var walker = try source.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const from = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ src_dir, entry.path });
        defer allocator.free(from);
        const to = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dst_dir, entry.path });
        defer allocator.free(to);
        if (std.fs.path.dirname(to)) |directory| try std.Io.Dir.cwd().createDirPath(io, directory);
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, from, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(contents);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = to, .data = contents });
    }
}

/// Copy only the `src/` files the bundle actually needs: every page and
/// layout, plus the components (and their transitive dependencies) that those
/// pages reference. Unreferenced files — most of a vendored icon set, the
/// editor-only `norsa-tw.css`, notes — stay out of `dist-vercel/`.
fn copyUsedSrcTree(io: std.Io, allocator: std.mem.Allocator) !void {
    var src_dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer src_dir.close(io);

    // Gather every file under src/ (relative paths).
    var all_paths: std.ArrayList([]const u8) = .empty;
    {
        var walker = try src_dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            try all_paths.append(allocator, try allocator.dupe(u8, entry.path));
        }
    }

    // Index component files by their lowercased stem, so a referenced name
    // resolves to its candidate files in O(1). Pages are excluded: they are
    // entry points, not components.
    var comp_index: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    for (all_paths.items) |p| {
        if (std.mem.startsWith(u8, p, "pages/")) continue;
        const base = std.fs.path.basename(p);
        const stem = std.fs.path.stem(base);
        const lower = try allocator.alloc(u8, stem.len);
        for (stem, 0..) |c, idx| lower[idx] = std.ascii.toLower(c);
        const gop = try comp_index.getOrPut(allocator, lower);
        if (gop.found_existing) {
            allocator.free(lower);
        } else {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(allocator, p);
    }

    var used: std.StringHashMapUnmanaged(void) = .empty;
    var worklist: std.ArrayList([]const u8) = .empty;

    const markFn = struct {
        fn call(alloc: std.mem.Allocator, used_map: *std.StringHashMapUnmanaged(void), wl: *std.ArrayList([]const u8), rel: []const u8) !void {
            if (used_map.contains(rel)) return;
            const key = try alloc.dupe(u8, rel);
            try used_map.put(alloc, key, {});
            try wl.append(alloc, key);
        }
    }.call;

    // Seed entry points: index.html, layout.css and the entire pages/ tree.
    for (all_paths.items) |p| {
        if (std.mem.eql(u8, p, "index.html") or std.mem.eql(u8, p, "layout.css")) {
            try markFn(allocator, &used, &worklist, p);
        }
        if (std.mem.startsWith(u8, p, "pages/")) {
            try markFn(allocator, &used, &worklist, p);
        }
    }

    // Follow references to a fixpoint.
    var i: usize = 0;
    while (i < worklist.items.len) : (i += 1) {
        const path = worklist.items[i];
        const ext = std.fs.path.extension(path);
        const is_markup = std.mem.eql(u8, ext, ".nsn") or std.mem.eql(u8, ext, ".html") or std.mem.eql(u8, ext, ".htm");
        if (!is_markup) continue;

        const full = try std.fmt.allocPrint(allocator, "src/{s}", .{path});
        defer allocator.free(full);
        const content = std.Io.Dir.cwd().readFileAlloc(io, full, allocator, .limited(10 * 1024 * 1024)) catch continue;
        defer allocator.free(content);

        // nsnsrc="..." / nsnsrc='...'
        {
            var search_pos: usize = 0;
            while (true) {
                const idx = std.mem.indexOfPos(u8, content, search_pos, "nsnsrc") orelse break;
                var j = idx + "nsnsrc".len;
                while (j < content.len and (content[j] == ' ' or content[j] == '\t' or content[j] == '\n' or content[j] == '\r')) j += 1;
                if (j >= content.len or content[j] != '=') {
                    search_pos = idx + 1;
                    continue;
                }
                j += 1;
                while (j < content.len and (content[j] == ' ' or content[j] == '\t')) j += 1;
                if (j >= content.len) break;
                var quote: u8 = 0;
                if (content[j] == '"' or content[j] == '\'') {
                    quote = content[j];
                    j += 1;
                }
                const start = j;
                if (quote != 0) {
                    while (j < content.len and content[j] != quote) j += 1;
                } else {
                    while (j < content.len and content[j] != ' ' and content[j] != '>' and content[j] != '\n') j += 1;
                }
                const val = std.mem.trim(u8, content[start..j], " \t\r\n");
                // normalize to src-relative
                var rel = val;
                if (std.mem.startsWith(u8, rel, "src/")) rel = rel[4..];
                if (std.mem.startsWith(u8, rel, "src\\")) rel = rel[4..];
                while (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) rel = rel[1..];
                while (std.mem.startsWith(u8, rel, "./")) rel = rel[2..];
                if (rel.len > 0) {
                    const extv = std.fs.path.extension(rel);
                    if (extv.len > 0) {
                        try markFn(allocator, &used, &worklist, rel);
                    } else {
                        const prefix = try std.fmt.allocPrint(allocator, "{s}/", .{rel});
                        defer allocator.free(prefix);
                        for (all_paths.items) |p| {
                            if (std.mem.startsWith(u8, p, prefix)) {
                                try markFn(allocator, &used, &worklist, p);
                            }
                        }
                    }
                }
                search_pos = if (j < content.len) j + 1 else content.len;
            }
        }

        // Component tags: <PascalCaseName
        {
            var k: usize = 0;
            while (k < content.len) : (k += 1) {
                if (content[k] != '<') continue;
                if (k + 1 >= content.len) continue;
                if (content[k + 1] == '/' or content[k + 1] == '!' or content[k + 1] == '?') continue;
                var m = k + 1;
                if (m >= content.len) continue;
                if (!std.ascii.isAlphabetic(content[m]) or !std.ascii.isUpper(content[m])) continue;
                const name_start = m;
                while (m < content.len and (std.ascii.isAlphanumeric(content[m]) or content[m] == '_' or content[m] == '-')) m += 1;
                const name = content[name_start..m];
                // lowercase
                const lower_buf = try allocator.alloc(u8, name.len);
                defer allocator.free(lower_buf);
                for (name, 0..) |c, idx| lower_buf[idx] = std.ascii.toLower(c);
                if (comp_index.get(lower_buf)) |candidates| {
                    for (candidates.items) |cp| {
                        try markFn(allocator, &used, &worklist, cp);
                    }
                }
            }
        }
    }

    // Prepare destination.
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, "dist-vercel/src");
    var it = used.keyIterator();
    while (it.next()) |key| {
        const rel = key.*;
        const from = try std.fmt.allocPrint(allocator, "src/{s}", .{rel});
        defer allocator.free(from);
        const to = try std.fmt.allocPrint(allocator, "dist-vercel/src/{s}", .{rel});
        defer allocator.free(to);
        if (std.fs.path.dirname(to)) |directory| try cwd.createDirPath(io, directory);
        const contents = cwd.readFileAlloc(io, from, allocator, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(contents);
        try cwd.writeFile(io, .{ .sub_path = to, .data = contents });
    }
}

fn buildVercel(init: std.process.Init, minify_output: bool) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const cwd = std.Io.Dir.cwd();

    // As in `ns build`: configured databases seed data blocks at build time.
    if (try resolveDbSettings(init, io, allocator)) |settings| {
        applyDbSettings(io, settings) catch |err| {
            std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ settings.database, err });
            return err;
        };
    }

    const report = production.build(io, allocator, .{
        .minify_output = minify_output,
        .static_site = false,
        .output_dir = "dist-vercel/dist",
        .base = "/",
    }) catch |err| switch (err) {
        error.NoPages => {
            std.debug.print("\x1b[31mNo src/pages directory to build. Run ns build from a project root.\x1b[0m\n", .{});
            std.process.exit(1);
        },
        else => {
            std.debug.print("\x1b[31mBuild failed: {}\x1b[0m\n", .{err});
            std.process.exit(1);
        },
    };

    const binary = @import("vercel_bytes").bytes;
    const binary_name = try standaloneNameAlloc(allocator, init);
    defer allocator.free(binary_name);
    const binary_path = try std.fmt.allocPrint(allocator, "dist-vercel/{s}", .{binary_name});
    defer allocator.free(binary_path);
    try cwd.writeFile(io, .{ .sub_path = binary_path, .data = binary });
    cwd.setFilePermissions(io, binary_path, std.Io.File.Permissions.executable_file, .{}) catch {};

    // The adapter templates name the server binary; keep them in step with
    // APP_NAME so `vercel.json` includes the file that was actually written.
    const server_ts = try std.mem.replaceOwned(u8, allocator, build_options.vercel_server_ts, "norsa-server", binary_name);
    defer allocator.free(server_ts);
    const vercel_json = try std.mem.replaceOwned(u8, allocator, build_options.vercel_json, "norsa-server", binary_name);
    defer allocator.free(vercel_json);
    try cwd.writeFile(io, .{ .sub_path = "dist-vercel/server.ts", .data = server_ts });
    try cwd.writeFile(io, .{ .sub_path = "dist-vercel/vercel.json", .data = vercel_json });
    try cwd.writeFile(io, .{ .sub_path = "dist-vercel/.gitignore", .data = build_options.vercel_gitignore });

    // Carry only the src/ files the runtime actually needs (pages plus the
    // components they reference). Unreferenced files stay out of the bundle.
    copyUsedSrcTree(io, allocator) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    copyTree(io, allocator, "public", "dist-vercel/public") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    // Carry the project's SQLite database (when present) so the bundle
    // resolves `DB_DATABASE` the same way `ns dev` does. Postgres projects
    // have no `db/` folder and skip this. A missing file is fine.
    copyTree(io, allocator, "db", "dist-vercel/db") catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };

    // Carry the project's .env into the bundle when it exists, so the
    // standalone server and Vercel pick up its settings without a manual
    // copy. A missing .env is fine: Vercel environment variables or the
    // server defaults take over. Secrets remain gitignored by .gitignore.
    if (cwd.readFileAlloc(io, ".env", allocator, .limited(64 * 1024))) |env_contents| {
        defer allocator.free(env_contents);
        try cwd.writeFile(io, .{ .sub_path = "dist-vercel/.env", .data = env_contents });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    // No dependencies: the function only uses `Bun`, and `vercel.json` asks
    // for the Bun runtime, so an install step has nothing to fetch.
    const package_json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "name": "norsa-server",
        \\  "version": "{s}",
        \\  "private": true,
        \\  "author": "norsa",
        \\  "license": "ISC",
        \\  "type": "commonjs"
        \\}}
        \\
    , .{build_options.version});
    defer allocator.free(package_json);
    try cwd.writeFile(io, .{ .sub_path = "dist-vercel/package.json", .data = package_json });

    std.debug.print(
        "Vercel bundle: \x1b[34mdist-vercel/\x1b[0m — {d} route(s), {d} asset(s), {d} B server\n",
        .{ report.routes, report.assets, binary.len },
    );
    std.debug.print("  \x1b[36mdist-vercel/\x1b[0m holds {s} (linux-musl x86_64), dist/, .env and the Vercel files\n", .{binary_name});
    std.debug.print("  Deploy it with \x1b[36mvercel\x1b[0m from inside the folder, or run the binary there to test\n", .{});
}

/// `ns serve`: answer static requests from `dist/` and dynamic ones from the
/// project sources, with the database the same `.env` configures for `ns dev`.
fn serveBundle(init: std.process.Init, cli_port: ?u16, cli_host: ?[]const u8, static_site: bool, cli_base: ?[]const u8) !void {
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const port = try resolvePort(init, io, cli_port);
    const host = try resolveHost(init, io, cli_host);

    // `--static` is explicit; without it, a project that has only a static
    // build is served statically. This keeps `ns build --static && ns serve`
    // working while leaving the normal `dist/` behaviour unchanged.
    var dist_dir: []const u8 = if (static_site) "dist-static" else "dist";
    var dynamic = !static_site;
    if (!static_site and !bundleExists(io, "dist") and bundleExists(io, "dist-static")) {
        dist_dir = "dist-static";
        dynamic = false;
        std.debug.print("Serving the static build in \x1b[34mdist-static/\x1b[0m.\n", .{});
    }

    // The base the preview is mounted under: `--base` wins, a static build
    // keeps the one it was made with (written beside its output), and a
    // server bundle is served at the root. This is what makes `ns serve
    // --static` reproduce the host: same urls, same stylesheet, same pages.
    var base: []const u8 = "/";
    if (cli_base) |raw| {
        base = trimmedPathSlice(raw) orelse "/";
    } else if (!dynamic) {
        if (readStaticBaseMarkerAlloc(io, allocator, dist_dir)) |recorded| base = recorded;
    }
    // A dynamic bundle resolves routes, form actions and `/_norsa/query` from
    // the request target itself, so only its pre-built files could answer
    // under a base. Rather than serve half a site, say so and let the caller
    // build the static site instead.
    if (dynamic and !std.mem.eql(u8, base, "/")) {
        std.debug.print(
            "\x1b[31m--base only applies to a static build\x1b[0m: {s}/ renders dynamic routes, form actions and /_norsa/query at its own urls.\n" ++
                "Build the site with \x1b[34mns build --static --base {s}\x1b[0m and serve it with \x1b[34mns serve --static\x1b[0m.\n",
            .{ dist_dir, base },
        );
        std.process.exit(1);
    }
    const configured_db = try resolveDbSettings(init, io, allocator);
    const settings = configured_db orelse defaultDbSettings();
    applyDbSettings(io, settings) catch |err| {
        std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ settings.database, err });
        return err;
    };
    // The defaults above keep `query()` working, but data blocks only seed
    // rows when the project actually configured a database.
    db.configured = configured_db != null;
    // Only a project that configured a database gets its auth tables ensured,
    // so serving a static site never requires a running Postgres.
    if (configured_db != null) {
        auth.ensureSchema(io, allocator) catch |err| {
            std.debug.print("\x1b[31mauth schema: {}\x1b[0m\n", .{err});
        };
    }

    // Only an explicit opt-in lets a client's `x-forwarded-proto` mark the
    // session cookie Secure; see `resolveTrustProxyProto`.
    const trust_proxy_proto = try resolveTrustProxyProto(init, io, allocator);
    const allow_anonymous_queries = try resolveQueryAllowAnonymous(init, io, allocator, false);
    api.setSigningSecret(try envSetting(init, io, allocator, "NORSA_SIGNING_SECRET"));
    setupMail(init, io, allocator);
    setupStorage(init, io, allocator);
    setupMiddleware(init, io, allocator);
    setupTelemetry(init, io, allocator);

    {
        std.debug.print("\n  {f} v{s}  {f}\n\n", .{ cli_style.bold("Norsa"), build_options.version, cli_style.green("production server") });
        var time_buf: [32]u8 = undefined;
        cli_style.info("{f}  {f}", .{ cli_style.bold("Started:"), cli_style.dim(cli_style.dateTimeLocal(&time_buf, io)) });
        std.debug.print("\n", .{});
    }
    if (trust_proxy_proto) {
        std.debug.print("Trusting \x1b[33mx-forwarded-proto\x1b[0m for cookie security (TRUST_PROXY_PROTO is set).\n", .{});
    }
    if (allow_anonymous_queries) {
        std.debug.print("\x1b[33m/_norsa/query\x1b[0m accepts requests without a session (QUERY_ALLOW_ANONYMOUS is set).\n", .{});
    }
    warnDataPageNeedsAnonymousQueries(init, allow_anonymous_queries);

    production.serve(io, allocator, host, port, .{
        .dist_dir = dist_dir,
        .dynamic = dynamic,
        .base = base,
        .trust_proxy_proto = trust_proxy_proto,
        .allow_anonymous_queries = allow_anonymous_queries,
    }) catch |err| switch (err) {
        error.NoDistBundle => {
            std.debug.print("\x1b[31mNo {s}/ bundle found. Run ns build{s} first.\x1b[0m\n", .{ dist_dir, if (static_site) " --static" else "" });
            std.process.exit(1);
        },
        error.AddressInUse => reportPortInUse(port, port_owner.find(io, std.heap.page_allocator, port) catch null),
        else => return err,
    };
}

fn bundleExists(io: std.Io, path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

/// Names the process holding `port` (when it can be read) and stops the CLI.
/// `struct ifaddrs` prefix as Linux lays it out (the fields the Network line
/// reads). Declared here, not inside the function, so the list can point at
/// itself.
const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: ?[*:0]const u8,
    flags: c_uint,
    addr: ?*const RawSockaddr,
    netmask: ?*const RawSockaddr,
    ifu: ?*const RawSockaddr,
    data: ?*anyopaque,
};

const RawSockaddr = extern struct {
    family: u16,
    data: [14]u8,
};

const RawSockaddrIn = extern struct {
    family: u16,
    port: u16,
    address: u32,
    zero: [8]u8,
};

extern "c" fn getifaddrs(ifap: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*IfAddrs) void;

/// One addressable interface: its IPv4 address and name, for the `Network:`
/// line of the dev banner.
const NetworkAddress = struct {
    address: []const u8,
    interface: []const u8,
};

/// The first non-loopback IPv4 interface (like Vite's Network line). Linux
/// only: other platforms keep the generic "--host" hint. The returned slices
/// are allocated with `allocator`.
fn localNetworkAddressAlloc(allocator: std.mem.Allocator) ?NetworkAddress {
    if (build_target.os.tag != .linux) return null;
    const IFF_UP: c_uint = 0x1;
    const IFF_LOOPBACK: c_uint = 0x8;

    var list: ?*IfAddrs = null;
    if (getifaddrs(&list) != 0) return null;
    defer freeifaddrs(list);

    var cursor = list;
    while (cursor) |entry| : (cursor = entry.next) {
        if (entry.name == null or entry.addr == null) continue;
        if (entry.flags & IFF_UP == 0 or entry.flags & IFF_LOOPBACK != 0) continue;
        const addr: *const RawSockaddrIn = @ptrCast(@alignCast(entry.addr.?));
        if (addr.family != 2) continue; // AF_INET
        const bytes: [4]u8 = @bitCast(addr.address);
        if (bytes[0] == 127) continue;
        const text = std.fmt.allocPrint(allocator, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] }) catch return null;
        const iface = allocator.dupe(u8, std.mem.span(entry.name.?)) catch {
            allocator.free(text);
            return null;
        };
        return .{ .address = text, .interface = iface };
    }
    return null;
}

/// Opens the dev url with the platform's opener (used by `--open` and the
/// `o` shortcut). The opener is fire-and-forget: its exit status is ignored.
fn openInBrowser(io: std.Io, port: u16) void {
    var url_buf: [64]u8 = undefined;
    const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{port}) catch return;
    const argv: []const []const u8 = switch (build_target.os.tag) {
        .windows => &.{ "cmd", "/c", "start", url },
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    var child = std.process.spawn(io, .{ .argv = argv }) catch {
        std.debug.print("could not open a browser\n", .{});
        return;
    };
    _ = child.wait(io) catch {};
}

/// Reads shortcut lines on the dev terminal: h help, u url, c clear, o open
/// the browser, q quit. A piped stdin simply ends at EOF.
fn devShortcuts(io: std.Io, port: u16) void {
    var buf: [256]u8 = undefined;
    var reader = std.Io.File.stdin().reader(io, &buf);
    while (true) {
        const line = (reader.interface.takeDelimiter('\n') catch return) orelse return;
        const key = std.mem.trim(u8, line, " \t\r");
        if (key.len == 0) continue;
        switch (key[0]) {
            'h' => std.debug.print(
                "\n  {f}\n" ++
                    "  {f}  show this help\n" ++
                    "  {f}  show the server url\n" ++
                    "  {f}  clear this console\n" ++
                    "  {f}  open the url in the browser\n" ++
                    "  {f}  quit the dev server\n\n",
                .{
                    cli_style.bold("Shortcuts"),
                    cli_style.cyan("h + enter"),
                    cli_style.cyan("u + enter"),
                    cli_style.cyan("c + enter"),
                    cli_style.cyan("o + enter"),
                    cli_style.cyan("q + enter"),
                },
            ),
            'u' => std.debug.print("http://127.0.0.1:{d}/\n", .{port}),
            'c' => std.debug.print("\x1b[2J\x1b[H", .{}),
            'o' => {
                openInBrowser(io, port);
            },
            'q' => {
                std.posix.raise(std.posix.SIG.INT) catch {};
                return;
            },
            else => std.debug.print("unknown shortcut '{c}' (press h for help)\n", .{key[0]}),
        }
    }
}

fn reportPortInUse(port: u16, conflict: ?port_owner.Conflict) noreturn {
    if (conflict) |found| {
        cli_style.warn("Port {d} is already in use by {f}", .{ port, cli_style.bold(found.owner) });
        found.deinit();
    } else {
        cli_style.warn("Port {d} is already in use", .{port});
    }
    std.debug.print("{f}\n", .{cli_style.dim("Stop that process, or change PORT in .env / export PORT=<another-port> to continue.")});
    std.process.exit(1);
}

fn ensureDevAuthSchema(io: std.Io, allocator: std.mem.Allocator, configured: bool) void {
    if (!configured) return;
    auth.ensureSchema(io, allocator) catch |err| std.debug.print("auth schema: {}\n", .{err});
}

fn dev(init: std.process.Init, cli_port: ?u16, cli_host: ?[]const u8, open_browser: bool) !void {
    const started = std.Io.Clock.awake.now(init.io);
    const io = init.io;
    const allocator = std.heap.page_allocator;
    const port = try resolvePort(init, io, cli_port);
    query_allow_anonymous = try resolveQueryAllowAnonymous(init, io, allocator, true);
    api.setSigningSecret(try envSetting(init, io, allocator, "NORSA_SIGNING_SECRET"));

    const host = cli_host orelse "127.0.0.1";
    const address = std.Io.net.IpAddress.parse(host, port) catch |err| {
        cli_style.fail("Invalid host or port: {}. Use a literal IP (127.0.0.1, 0.0.0.0 or ::) and a port between 1 and 65535.", .{err});
        return err;
    };

    // The browser's `query(sql, params)` talks to Postgres through this dev
    // server. Each setting comes from an exported variable, else from the
    // project's `.env`, else from the local defaults.
    //
    // The corner notice is a separate decision: it is shown only when the
    // project sets at least one `DB_*` value. A project that never mentions a
    // database still gets the local defaults, so `query()` works, but it hears
    // nothing about a database it did not ask for.
    const configured = try resolveDbSettings(init, io, allocator);
    const db_settings = configured orelse defaultDbSettings();
    applyDbSettings(io, db_settings) catch |err| {
        std.debug.print("\x1b[31mCould not use database {s}: {}\x1b[0m\n", .{ db_settings.database, err });
        return err;
    };
    // As in `ns serve`: defaults keep `query()` working, but data blocks
    // only seed rows when the project actually configured a database.
    db.configured = configured != null;
    if (configured != null) {
        db_notice = try dbNoticeAlloc(io, allocator, db_settings);
        db_notice_settings = db_settings;
        if (db_settings.engine == .sqlite) db_notice_path = db_settings.database;
    }
    // Only a project that configured a database gets its auth tables
    // ensured, so a site without a database never needs a running Postgres.
    ensureDevAuthSchema(io, allocator, configured != null);
    if (migrate.applyAll(io, allocator)) |report| {
        _ = report;
    } else |err| std.debug.print("\x1b[31mmigrations: {}\x1b[0m\n", .{err});
    // Only the `query()` statements written in the project sources may run.
    db.loadProjectStatements(io, allocator) catch |err| std.debug.print("query allowlist: {}\n", .{err});
    // Same for `mail(...)`: the endpoint only sends calls the project wrote.
    setupMail(init, io, allocator);
    setupStorage(init, io, allocator);
    setupMiddleware(init, io, allocator);
    setupTelemetry(init, io, allocator);

    // Refuse to share a port with a server that is already running. This check
    // is what identifies a duplicate: `reuse_address` also sets SO_REUSEPORT,
    // so without it a second `ns dev` would bind successfully and both servers
    // would silently split the traffic.
    if (try port_owner.find(io, allocator, port)) |conflict| {
        reportPortInUse(port, conflict);
    }

    // reuse_address lets the socket bind while the connections of a server that
    // was just stopped with Ctrl+C are still in TIME_WAIT, so restarting right
    // away works instead of failing for half a minute.
    var server = address.listen(io, .{ .reuse_address = true }) catch |err| {
        if (err == error.AddressInUse) {
            // A listener appeared between the check above and the bind (or /proc
            // could not be read): look once more to name the process.
            reportPortInUse(port, port_owner.find(io, allocator, port) catch null);
        }
        return err;
    };
    defer server.deinit(io);

    {
        const wildcard = std.mem.eql(u8, host, "0.0.0.0") or std.mem.eql(u8, host, "::");
        const shown = if (wildcard) "127.0.0.1" else host;
        var url_buf: [96]u8 = undefined;
        const url = if (std.mem.indexOfScalar(u8, shown, ':') != null)
            std.fmt.bufPrint(&url_buf, "http://[{s}]:{d}/", .{ shown, port }) catch ""
        else
            std.fmt.bufPrint(&url_buf, "http://{s}:{d}/", .{ shown, port }) catch "";
        const elapsed = std.Io.Clock.awake.now(io).nanoseconds - started.nanoseconds;
        var ready_buf: [16]u8 = undefined;
        const ready = std.fmt.bufPrint(&ready_buf, "{d} ms", .{@divFloor(@max(elapsed, 0), std.time.ns_per_ms)}) catch "";
        var version_buf: [16]u8 = undefined;
        const version_text = std.fmt.bufPrint(&version_buf, "v{s}", .{build_options.version}) catch build_options.version;
        std.debug.print("\n  {f} {f}  {f} {f}\n\n", .{ cli_style.boldGreen("Norsa"), cli_style.green(version_text), cli_style.dim("ready in"), cli_style.magenta(ready) });
        cli_style.info("{f}  {f}", .{ cli_style.bold("Local:  "), cli_style.cyan(url) });
        if (wildcard) {
            if (localNetworkAddressAlloc(std.heap.page_allocator)) |local| {
                defer {
                    std.heap.page_allocator.free(local.address);
                    std.heap.page_allocator.free(local.interface);
                }
                var net_buf: [96]u8 = undefined;
                const net_url = std.fmt.bufPrint(&net_buf, "http://{s}:{d}/", .{ local.address, port }) catch "";
                cli_style.info("{f}  {f} {f}", .{ cli_style.bold("Network:"), cli_style.cyan(net_url), cli_style.dim(local.interface) });
            } else {
                cli_style.info("{f}  {f}", .{ cli_style.bold("Network:"), cli_style.dim("listening on all interfaces") });
            }
        } else {
            cli_style.info("{f}  {f}", .{ cli_style.bold("Network:"), cli_style.dim("use --host 0.0.0.0 to expose") });
        }
        var time_buf: [32]u8 = undefined;
        cli_style.info("{f}  {f}", .{ cli_style.bold("Started:"), cli_style.dim(cli_style.dateTimeLocal(&time_buf, io)) });
        std.debug.print("{f}  {f} {f} {f}\n", .{ cli_style.green("➜"), cli_style.dim("press"), cli_style.cyan("h + enter"), cli_style.dim("for shortcuts, Ctrl+C to stop") });
        std.debug.print("\n", .{});
    }

    if (open_browser) openInBrowser(io, port);

    // Shortcut keys on the dev terminal (detached: it ends with the process).
    if (std.Thread.spawn(.{}, devShortcuts, .{ io, port })) |thread| {
        thread.detach();
    } else |_| {}
    warnDataPageNeedsAnonymousQueries(init, query_allow_anonymous);

    // Bounded worker pool: a browser opens speculative connections and
    // then sits on them while it waits for the requests already in flight,
    // so serving one connection at a time would queue everything behind an
    // idle socket. Workers overlap a page's parallel asset fetches without
    // the unbounded thread-per-connection cost; thread-per-connection
    // stays as the fallback when no worker could start.
    var dev_ctx = DevServeCtx{ .io = io };
    const worker_count = worker_pool_mod.defaultWorkerCount();
    const worker_pool = worker_pool_mod.Pool(DevServeCtx, DevConnJob, serveDevStep).init(
        io,
        &dev_ctx,
        worker_count,
        worker_pool_mod.defaultQueueCapacity(worker_count),
    ) catch null;

    while (true) {
        const stream = try server.accept(io);
        const job = std.heap.page_allocator.create(DevConnJob) catch {
            stream.close(io);
            continue;
        };
        job.* = .{ .stream = stream };
        if (worker_pool) |pool| {
            pool.submit(job) catch {
                stream.close(io);
                std.heap.page_allocator.destroy(job);
            };
            continue;
        }
        // No worker could start: serve this connection inline, one
        // request at a time, until it ends (the pool is the norm).
        while (serveDevStep(&dev_ctx, job) == .again) {}
    }
}

const DevServeCtx = struct {
    io: std.Io,
};

/// One accepted dev connection's state, heap-held so any worker thread
/// can serve its next request (see worker_pool.zig). The reader buffer
/// is also the largest WebSocket message a client may send (std's
/// WebSocket reads into it), so it matches production's 8 KiB.
const DevConnJob = struct {
    stream: std.Io.net.Stream,
    reader_buf: [8192]u8 = undefined,
    writer_buf: [4096]u8 = undefined,
    reader_impl: std.Io.net.Stream.Reader = undefined,
    writer_impl: std.Io.net.Stream.Writer = undefined,
    http_server: std.http.Server = undefined,
    guard: DevIdleGuard = undefined,
    started: bool = false,
};

fn devConnFinish(ctx: *DevServeCtx, job: *DevConnJob) void {
    job.guard.stop();
    job.stream.close(ctx.io);
    std.heap.page_allocator.destroy(job);
}

fn devConnFail(ctx: *DevServeCtx, job: *DevConnJob, err: anyerror) worker_pool_mod.Step {
    std.debug.print("\x1b[31mconnection error: {}\x1b[0m\n", .{err});
    devConnFinish(ctx, job);
    return .done;
}

/// Serves one request from `job`'s connection (see `serveConnStep` in
/// production.zig for the shape). One connection can carry many
/// requests: the responses advertise keep-alive, so a persistent head
/// requeues the job for its next request instead of parking a worker.
fn serveDevStep(ctx: *DevServeCtx, job: *DevConnJob) worker_pool_mod.Step {
    const io = ctx.io;
    if (!job.started) {
        job.started = true;
        job.guard.start(io, job.stream);
        job.reader_impl = job.stream.reader(io, &job.reader_buf);
        job.writer_impl = job.stream.writer(io, &job.writer_buf);
        job.http_server = std.http.Server.init(&job.reader_impl.interface, &job.writer_impl.interface);
    }

    var request = job.http_server.receiveHead() catch |err| {
        if (err == error.HttpConnectionClosing) {
            devConnFinish(ctx, job);
            return .done;
        }
        return devConnFail(ctx, job, err);
    };
    {
        var time_buf: [32]u8 = undefined;
        // The hot reload poll fires every few hundred milliseconds; logging it
        // would bury every real request.
        if (std.mem.indexOf(u8, request.head.target, "__norsa_reload") == null) {
            std.debug.print("{f} {s} {s}\n", .{ cli_style.dim(cli_style.stamp(&time_buf, io)), @tagName(request.head.method), request.head.target });
        }
    }
    job.guard.touch();

    const persistent = request.head.keep_alive;
    // A WebSocket upgrade owns the connection for its whole life: the
    // idle watchdog stops (it would shut the socket mid-conversation)
    // and the job ends with the conversation.
    if (ws.isWsTarget(request.head.target)) {
        job.guard.stop();
        respondToRequest(io, &request) catch |err| return devConnFail(ctx, job, err);
        devConnFinish(ctx, job);
        return .done;
    }
    respondToRequest(io, &request) catch |err| return devConnFail(ctx, job, err);
    if (!persistent) {
        devConnFinish(ctx, job);
        return .done;
    }
    return .again;
}

/// Shuts a dev connection socket down after 30 s without a new request,
/// so a browser's speculative idle sockets don't park worker threads
/// forever (production's ConnectionGuard covers the same ground there).
/// Stopped before a WebSocket upgrade, which owns the connection for its
/// whole life.
const DevIdleGuard = struct {
    io: std.Io = undefined,
    stream: std.Io.net.Stream = undefined,
    last_activity_ns: std.atomic.Value(i64) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn nowNs(io: std.Io) i64 {
        return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
    }

    fn start(self: *DevIdleGuard, io: std.Io, stream: std.Io.net.Stream) void {
        self.* = .{ .io = io, .stream = stream };
        self.last_activity_ns.store(nowNs(io), .release);
        self.thread = std.Thread.spawn(.{}, watch, .{self}) catch null;
    }

    fn touch(self: *DevIdleGuard) void {
        if (self.thread == null) return;
        self.last_activity_ns.store(nowNs(self.io), .release);
    }

    fn stop(self: *DevIdleGuard) void {
        if (self.thread) |thread| {
            self.done.store(true, .release);
            thread.join();
            self.thread = null;
        }
    }

    fn watch(self: *DevIdleGuard) void {
        while (!self.done.load(.acquire)) {
            std.Io.sleep(self.io, .{ .nanoseconds = 250 * std.time.ns_per_ms }, .awake) catch return;
            if (self.done.load(.acquire)) return;
            const idle = nowNs(self.io) - self.last_activity_ns.load(.acquire);
            if (idle > 30 * std.time.ns_per_s) {
                self.stream.shutdown(self.io, .both) catch {};
                return;
            }
        }
    }
};

/// Queue counts, recent jobs and schedule entries for the Jobs tab.
fn devJobsJson(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"configured\":");
    try out.appendSlice(allocator, if (db.configured) "true" else "false");
    try out.appendSlice(allocator, ",\"counts\":{");
    if (db.configured) {
        if (db.pgQuery(io, arena, "SELECT state, COUNT(*) AS n FROM norsa_jobs GROUP BY state", &.{})) |counts| {
            for (counts.rows, 0..) |row, index| {
                if (index > 0) try out.append(allocator, ',');
                const state_text = switch (row[0]) {
                    .text => |value| value,
                    else => "?",
                };
                try db.appendJsonString(allocator, &out, state_text);
                const count = switch (row[1]) {
                    .integer => |value| value,
                    else => 0,
                };
                try out.print(allocator, ":{d}", .{count});
            }
        } else |_| {}
    }
    try out.appendSlice(allocator, "},\"jobs\":[");
    if (db.configured) {
        if (db.pgQuery(io, arena, "SELECT id, queue, state, attempts, coalesce(last_error, '') FROM norsa_jobs ORDER BY created_at DESC LIMIT 10", &.{})) |recent| {
            for (recent.rows, 0..) |row, index| {
                if (index > 0) try out.append(allocator, ',');
                const id = switch (row[0]) {
                    .text => |value| value,
                    else => "",
                };
                const queue = switch (row[1]) {
                    .text => |value| value,
                    else => "",
                };
                const state_text = switch (row[2]) {
                    .text => |value| value,
                    else => "",
                };
                const attempts = switch (row[3]) {
                    .integer => |value| value,
                    else => 0,
                };
                const last_error = switch (row[4]) {
                    .text => |value| value,
                    else => "",
                };
                try out.appendSlice(allocator, "{\"id\":");
                try db.appendJsonString(allocator, &out, id);
                try out.appendSlice(allocator, ",\"queue\":");
                try db.appendJsonString(allocator, &out, queue);
                try out.appendSlice(allocator, ",\"state\":");
                try db.appendJsonString(allocator, &out, state_text);
                try out.print(allocator, ",\"attempts\":{d},\"last_error\":", .{attempts});
                try db.appendJsonString(allocator, &out, last_error);
                try out.append(allocator, '}');
            }
        } else |_| {}
    }
    try out.appendSlice(allocator, "],\"schedule\":[");
    if (db.configured) {
        if (db.pgQuery(io, arena, "SELECT name, cron, coalesce(last_run, 0) FROM norsa_jobs_schedule ORDER BY name", &.{})) |entries| {
            for (entries.rows, 0..) |row, index| {
                if (index > 0) try out.append(allocator, ',');
                const name = switch (row[0]) {
                    .text => |value| value,
                    else => "",
                };
                const cron = switch (row[1]) {
                    .text => |value| value,
                    else => "",
                };
                const last_run = switch (row[2]) {
                    .integer => |value| value,
                    else => 0,
                };
                try out.appendSlice(allocator, "{\"name\":");
                try db.appendJsonString(allocator, &out, name);
                try out.appendSlice(allocator, ",\"cron\":");
                try db.appendJsonString(allocator, &out, cron);
                try out.print(allocator, ",\"last_run\":{d}}}", .{last_run});
            }
        } else |_| {}
    }
    try out.appendSlice(allocator, "]}");
    return out.toOwnedSlice(allocator);
}

fn respondToRequest(io: std.Io, request: *std.http.Server.Request) !void {
    const allocator = std.heap.page_allocator;
    // Each request reads context recorded for it alone; a failure from the
    // previous one on this thread must not leak into this report.
    diagnostic.reset();

    // Request metrics: /metrics answers here when enabled, and every
    // request's latency is recorded for the histogram.
    {
        const started = std.Io.Clock.awake.now(io);
        const method = request.head.method;
        const target = request.head.target;
        defer {
            const elapsed_ns: u64 = blk: {
                const delta = std.Io.Clock.awake.now(io).nanoseconds - started.nanoseconds;
                break :blk @intCast(@max(delta, 0));
            };
            telemetry.recordRequest(elapsed_ns, false);
            telemetry.logRequest(@tagName(method), target, elapsed_ns, false);
        }
        if (try telemetry.respondMetrics(io, allocator, request, target, auth.headerValue(request, "authorization") orelse "")) return;
    }

    // Native middleware (maintenance, canonical host) may answer instead.
    {
        const host = auth.headerValue(request, "host") orelse "";
        if (try middleware.check(allocator, request.head.target, host)) |blocked| {
            defer if (blocked.location) |location| allocator.free(location);
            var headers: [1]std.http.Header = undefined;
            var count: usize = 0;
            if (blocked.location) |location| {
                headers[0] = .{ .name = "location", .value = location };
                count = 1;
            }
            try request.respond(blocked.body, .{ .status = blocked.status, .extra_headers = headers[0..count] });
            return;
        }
    }

    // WebSocket rooms (`/_norsa/ws/<room>`, the browser's `ws()` helper) are
    // answered before every file route: the upgrade takes the connection
    // over for its whole life. Development serves plain HTTP on loopback, so
    // no transport header is trusted — the same posture as the auth routes.
    if (ws.isWsTarget(request.head.target)) {
        _ = try ws.handleWebSocket(io, request, .{});
        return;
    }

    // JSON API routes (`src/api/**`): answered before any page routing.
    if (api.isApiPath(pollPathname(request.head.target))) {
        _ = try api.handle(io, allocator, request, db.default_max_request_bytes, false);
        return;
    }

    // The shared runtime assets the pages reference by hashed name.
    if (std.mem.eql(u8, pollPathname(request.head.target), runtimeAssetPath(io))) {
        try request.respond(runtimeAssetJsCached(io), .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/javascript; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
        return;
    }

    if (std.mem.eql(u8, pollPathname(request.head.target), navRuntimeAssetPath(io))) {
        try request.respond(navRuntimeAssetJsCached(io), .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/javascript; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
        return;
    }

    // The dev toolbar's Jobs tab reads the queue and schedule from here.
    if (std.mem.eql(u8, pollPathname(request.head.target), "/__norsa_jobs")) {
        if (devJobsJson(io, allocator)) |json| {
            defer allocator.free(json);
            try request.respond(json, .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
        } else |_| {
            try request.respond("{\"configured\":false}", .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
        }
        return;
    }

    if (router.isReloadRequest(request.head.target)) {
        // Cheap path: when this path was rendered before, its dependency
        // files' identity answers the poll without rendering again — the
        // client compares it against the identity embedded in the document
        // head, so a change still triggers the same refresh (through a
        // document load, which re-records dependencies). Unknown paths
        // (error pages) fall through to the full fingerprint below.
        if (currentDepIdentity(io, pollPathname(request.head.target))) |dep_ids| {
            const hash_text = if (db_notice_settings != null)
                try std.fmt.allocPrint(allocator, "{x}:{x}:{d}", .{ dep_ids.page, dep_ids.css, @intFromBool(dbStatusOk(io, allocator)) })
            else
                try std.fmt.allocPrint(allocator, "{x}:{x}", .{ dep_ids.page, dep_ids.css });
            defer allocator.free(hash_text);
            try request.respond(hash_text, .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
            return;
        }
        // Render the polled page as the tab did: a protected (`+folder`) page
        // only exists for its session, so the cookie has to come along or the
        // poll would fingerprint the 401 view and never see the page change.
        var token_buf: [128]u8 = undefined;
        const reload_token = auth.readCookie(request, auth.cookie_name, &token_buf);
        if (try router.fingerprint(io, allocator, request.head.target, reload_token)) |fingerprint| {
            // `page:stylesheet` lets the client tell a markup/script edit
            // (re-render) apart from a css-only edit (refresh the link). A
            // third field carries the database verdict (1/0, cached probe)
            // when one is configured, so an open tab learns within seconds
            // that the database stopped answering — or started again.
            const hash_text = if (db_notice_settings != null)
                try std.fmt.allocPrint(allocator, "{x}:{x}:{d}", .{ fingerprint.page, fingerprint.stylesheet, @intFromBool(dbStatusOk(io, allocator)) })
            else
                try std.fmt.allocPrint(allocator, "{x}:{x}", .{ fingerprint.page, fingerprint.stylesheet });
            defer allocator.free(hash_text);
            try request.respond(hash_text, .{
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
        } else {
            try request.respond("Not Found\n", .{ .status = .not_found });
        }
        return;
    }

    if (try storage.readPublic(io, allocator, request.head.target)) |file| {
        defer allocator.free(file);
        try request.respond(file, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = storage.publicContentType(pollPathname(request.head.target)) },
                .{ .name = "cache-control", .value = "public, max-age=86400" },
            },
        });
        return;
    }

    if (try router.readPublicAsset(io, allocator, request.head.target)) |asset| {
        defer allocator.free(asset);
        try request.respond(asset, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = router.publicAssetContentType(request.head.target) },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        });
        return;
    }

    if (styles.isStylesheetRequest(request.head.target)) {
        const css = styles.generate(io, allocator) catch |err| {
            // The browser cannot render an error page where a stylesheet
            // belongs, so this failure goes to the terminal and a comment
            // stands in for the css.
            diagnostic.reportOnce(diagnostic.capture(io, err, request.head.target));
            try request.respond("/* Norsa could not generate the stylesheet — see the ns dev terminal. */\n", .{
                .status = .internal_server_error,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/css; charset=utf-8" },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
            return;
        };
        defer allocator.free(css);
        try request.respond(css, .{
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/css; charset=utf-8" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
        return;
    }

    const target = try allocator.dupe(u8, request.head.target);
    defer allocator.free(target);

    // Auth routes (signup/signin/signout/me) are handled by auth.zig.
    // Development serves plain HTTP on loopback, so no transport header is
    // trusted; cookies never carry `Secure` here.
    if (try auth.handle(io, allocator, request, target, .{})) return;

    // `POST /_norsa/query` is what the browser's `query(sql, params)` talks
    // to: one round trip to Postgres, typed rows back as JSON. The production
    // server answers it through the same function.
    if (request.head.method == .POST and std.mem.eql(u8, target, "/_norsa/query")) {
        // Origin check + CSRF: a cross-origin or tokenless drive-by cannot run
        // project SQL against the server's database identity.
        var q_csrf_buf: [128]u8 = undefined;
        const q_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &q_csrf_buf);
        const q_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowed(request) or !auth.csrfValidAlloc(allocator, "", q_csrf_cookie, q_csrf_header)) {
            try request.respond("Forbidden\n", .{
                .status = .forbidden,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return;
        }
        // It runs project SQL with the server's database identity, so it needs
        // a signed-in session unless the project opted out; the statement
        // allowlist in db.zig remains the second layer.
        if (!try auth.queryAuthorized(io, allocator, request, query_allow_anonymous)) {
            try db.respondSignInRequired(allocator, request, false);
            return;
        }
        try db.respondQueryRequest(io, allocator, request, db.default_max_request_bytes, false);
        return;
    }

    // `POST /_norsa/mail` is what the browser's `mail(...)` talks to.
    if (request.head.method == .POST and std.mem.eql(u8, target, "/_norsa/mail")) {
        var m_csrf_buf: [128]u8 = undefined;
        const m_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &m_csrf_buf);
        const m_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowed(request) or !auth.csrfValidAlloc(allocator, "", m_csrf_cookie, m_csrf_header)) {
            try request.respond("Forbidden\n", .{
                .status = .forbidden,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return;
        }
        const mail_body = request_body.readAlloc(allocator, request, db.default_max_request_bytes) catch |err| switch (err) {
            error.BodyTooLarge => {
                try request.respond("Request body too large\n", .{ .status = .payload_too_large });
                return;
            },
            else => return err,
        };
        defer allocator.free(mail_body);
        mail.dispatchJson(io, allocator, mail_body) catch |err| {
            const status: std.http.Status = switch (err) {
                error.MailNotConfigured => .service_unavailable,
                error.MailNotAllowed, error.NoRecipients => .forbidden,
                error.InvalidMailPayload => .bad_request,
                else => .bad_gateway,
            };
            std.debug.print("mail: {}\n", .{err});
            try request.respond("{\"ok\":false,\"error\":\"mail not sent\"}", .{
                .status = status,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json; charset=utf-8" }},
            });
            return;
        };
        try request.respond("{\"ok\":true}", .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json; charset=utf-8" }},
        });
        return;
    }

    // `POST /_norsa/upload` stores one multipart file and answers its URL.
    if (request.head.method == .POST and std.mem.eql(u8, target, "/_norsa/upload")) {
        var u_csrf_buf: [128]u8 = undefined;
        const u_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &u_csrf_buf);
        const u_csrf_header = auth.headerValue(request, "x-csrf-token");
        if (!auth.originAllowed(request) or !auth.csrfValidAlloc(allocator, "", u_csrf_cookie, u_csrf_header)) {
            try request.respond("Forbidden\n", .{
                .status = .forbidden,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return;
        }
        try storage.respondUploadRequest(io, allocator, request, false);
        return;
    }

    // Read the session cookie before any request body: iterating headers is
    // only valid while the request head is the reader's current state.
    var token_buf: [128]u8 = undefined;
    const auth_token = auth.readCookie(request, auth.cookie_name, &token_buf);

    // Capture origin + CSRF inputs for form-action POSTs before the body is
    // read: `iterateHeaders` panics once the head has been consumed.
    var form_origin_ok = true;
    var form_csrf_buf: [128]u8 = undefined;
    const form_csrf_cookie = auth.readCookie(request, auth.csrf_cookie_name, &form_csrf_buf);
    var form_csrf_header_buf: [256]u8 = undefined;
    var form_csrf_header_len: usize = 0;
    if (auth.headerValue(request, "x-csrf-token")) |h| {
        const n = @min(h.len, form_csrf_header_buf.len);
        @memcpy(form_csrf_header_buf[0..n], h[0..n]);
        form_csrf_header_len = n;
    }
    const form_csrf_header: ?[]const u8 = if (form_csrf_header_len > 0) form_csrf_header_buf[0..form_csrf_header_len] else null;
    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        form_origin_ok = auth.originAllowed(request);
    }

    // Form actions: GET/POST /path?/action embed the submitted fields as page
    // state. The body is read now so an unread body cannot corrupt the next
    // request on a keep-alive connection.
    var post_body: ?[]const u8 = null;
    var post_body_buf: ?[]u8 = null;
    defer if (post_body_buf) |buf| allocator.free(buf);
    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        const body = request_body.readAlloc(allocator, request, db.default_max_request_bytes) catch |err| switch (err) {
            error.BodyTooLarge => {
                try request.respond("Request body too large\n", .{
                    .status = .payload_too_large,
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
                });
                return;
            },
            else => return err,
        };
        post_body = body;
        post_body_buf = body;
    }

    // Form-action POSTs get the same origin + CSRF gate as the query endpoint.
    if (request.head.method == .POST and router.parseFormAction(target) != null) {
        if (!form_origin_ok or !auth.csrfValidAlloc(allocator, post_body orelse "", form_csrf_cookie, form_csrf_header)) {
            try request.respond("Forbidden\n", .{
                .status = .forbidden,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
            });
            return;
        }
    }

    const render_started = std.Io.Timestamp.now(io, .awake);
    // The development toolbar lists the files this render touched; the plain
    // resolver skips the bookkeeping for every other response path.
    var usage: template.Usage = .{};
    defer usage.deinit(allocator);
    const resolved = router.resolveDebug(io, allocator, target, post_body, auth_token, &usage) catch |err| {
        return respondRenderFailure(io, request, err, usage.segments.items);
    };
    const render_elapsed = std.Io.Timestamp.durationTo(render_started, std.Io.Timestamp.now(io, .awake));
    const render_ms: u64 = @intCast(@divTrunc(render_elapsed.nanoseconds, std.time.ns_per_ms));
    if (resolved) |resolved_page| {
        defer if (resolved_page.body) |body| allocator.free(body);
        defer if (resolved_page.redirect) |location| allocator.free(location);
        defer router.freeDebugAlloc(allocator, resolved_page);
        diagnostic.recovered();
        // A top-level `redirect(…)`/`goto(…)` in the page script is answered
        // here: a 302 before the document is sent, so the browser never paints
        // a page it is about to leave.
        if (resolved_page.redirect) |location| {
            try request.respond("", .{
                .status = resolved_page.status,
                .extra_headers = &.{
                    .{ .name = "location", .value = location },
                    .{ .name = "cache-control", .value = "no-store" },
                },
            });
            return;
        }
        const body = resolved_page.body.?;
        // Record this render's dependency files for the cheap poll path
        // (see dep_map above); the identity doubles as the page hash in
        // the head tag, so the tag and the endpoint agree about what is
        // being displayed without either side rendering. Renders without a
        // page file (error pages) keep the render hash.
        const dep_ids: ?DepIds = if (resolved_page.page_path) |pp|
            storeDeps(io, pollPathname(target), pp, resolved_page.layouts, resolved_page.components) catch null
        else
            null;
        const css_hash: ?u64 = if (dep_ids) |ids| ids.css else styles.currentHash(io, allocator) catch null;
        const routes = collectRoutesAlloc(io, allocator) catch &.{};
        defer freeRoutesAlloc(allocator, routes);
        const debug_info = try debugInfoAlloc(
            allocator,
            @tagName(request.head.method),
            target,
            @intCast(@backingInt(resolved_page.status)),
            resolved_page.page_path,
            resolved_page.layouts,
            resolved_page.components,
            resolved_page.segments,
            routes,
            render_ms,
            body.len,
            false,
        );
        defer allocator.free(debug_info);
        const response_body = try withHotReloadClientAlloc(io, allocator, body, if (dep_ids) |ids| ids.page else router.pageHash(body), css_hash, debug_info);
        defer allocator.free(response_body);
        // Issue the CSRF double-submit cookie so the browser has a token to
        // echo back on POSTs (auth, query, form actions).
        const csrf_token = try auth.generateCsrfToken(io, allocator);
        defer allocator.free(csrf_token);
        const csrf_cookie = try auth.csrfCookieAlloc(allocator, csrf_token, false);
        defer allocator.free(csrf_cookie);
        const headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "text/html; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
            .{ .name = "set-cookie", .value = csrf_cookie },
        };
        try request.respond(response_body, .{
            .status = resolved_page.status,
            .extra_headers = &headers,
        });
    } else {
        try request.respond("Not Found\n", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
    }
}

/// Answers a request whose render failed with the error page.
///
/// The page carries the same hot reload client and page hash a normal
/// response does, so the open tab keeps polling: the hash the fingerprint
/// reports for a broken file is the hash of this very page, which means the
/// view settles while broken and swaps back to the real page the moment the
/// source compiles again.
fn respondRenderFailure(io: std.Io, request: *std.http.Server.Request, err: anyerror, segments: []const template.Segment) !void {
    const allocator = std.heap.page_allocator;
    const report = diagnostic.capture(io, err, request.head.target);
    diagnostic.reportOnce(report);
    const body = try diagnostic.errorPageAlloc(io, allocator, report);
    defer allocator.free(body);
    const css_hash: ?u64 = styles.currentHash(io, allocator) catch null;
    // Even a failed render lists every route, so the bar on the error page
    // still shows the whole project.
    const routes = collectRoutesAlloc(io, allocator) catch &.{};
    defer freeRoutesAlloc(allocator, routes);
    const debug_info = try debugInfoAlloc(
        allocator,
        @tagName(request.head.method),
        request.head.target,
        @intCast(@backingInt(std.http.Status.internal_server_error)),
        null,
        &.{},
        &.{},
        segments,
        routes,
        0,
        body.len,
        true,
    );
    defer allocator.free(debug_info);
    const response_body = try withHotReloadClientAlloc(io, allocator, body, router.pageHash(body), css_hash, debug_info);
    defer allocator.free(response_body);
    const csrf_token = try auth.generateCsrfToken(io, allocator);
    defer allocator.free(csrf_token);
    const csrf_cookie = try auth.csrfCookieAlloc(allocator, csrf_token, false);
    defer allocator.free(csrf_cookie);
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "text/html; charset=utf-8" },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "set-cookie", .value = csrf_cookie },
    };
    try request.respond(response_body, .{
        .status = .internal_server_error,
        .extra_headers = &headers,
    });
}

/// Development client injected into the `<head>` of every page response.
///
/// It polls the fingerprint endpoint and hot updates the document in place:
/// a css-only edit refreshes the `/_norsa.css` link, while a markup or script
/// edit re-renders the page through `window.Norsa.refresh()`. Neither path
/// reloads the document, so scroll position and open state survive a save.
/// The poll starts from the stylesheet hash the document was rendered with
/// (`meta[data-norsa-css]`), so a css change made while the tab was closed
/// or in the background is applied on the first poll, not on the next edit.
/// `data-norsa-runtime` keeps navigation swaps from executing it again, and
/// the `__norsaReload` guard makes a duplicated script a no-op.
///
/// While the server cannot render a page the fingerprint reports the hash of
/// the error page, so the tab swaps to that view and back again by itself once
/// the source compiles — no reload, no restart.
///
/// The same client also surfaces runtime errors: uncaught exceptions,
/// rejections and failures inside an evaluated page script open a dismissible
/// overlay instead of only vanishing into the console.
///
/// The `meta[data-norsa-page]` tag beside it holds the hash of the markup it
/// travels with, so the comparison is always "what is on screen" against
/// "what the server has now". Client-side navigation swaps that tag along
/// with the content, which is what stops a normal navigation from looking
/// like a file edit.
///
/// A form action url runs its action on every render it answers, so a refresh
/// on one of those (`/form?/save`) drops the action part first: an edit must
/// never submit the form again with no fields in it.
/// The database notice the development client shows in the page corner,
/// already JSON (`{"ok":true,"info":"…","size":94208}` or
/// `{"ok":false,"error":"…"}`). The startup copy seeds the first paint, but
/// every rendered document re-probes through `db_notice_settings` (and
/// re-reads the SQLite file size), so a database that stops or starts after
/// `ns dev` shows its real state on the next load instead of the startup
/// answer forever. The reload poll carries a cached probe verdict as its
/// third field (`dbStatusOk`), which keeps an already-open tab honest too.
/// Empty when the project configures no database: nothing is injected then,
/// so no notice appears.
var db_notice: []const u8 = "";
var db_notice_path: []const u8 = "";
var db_notice_settings: ?DbSettings = null;

// ── hot-reload poll dependencies ──────────────────────────────────────────
// The reload poll used to re-render the page (full resolve) every 300 ms to
// learn whether anything changed — by far the dev server's main idle cost.
// Instead, each document render records the files it depended on (page,
// layout chain, expanded components, src/index.html, and the SQLite file
// when configured: database writes then still refresh the tab, Postgres
// ones do not). The poll answers from a stat-only identity over those files
// plus the stylesheet hash; when the identity moves, the client reloads the
// document as before, which re-records the dependencies. Paths never
// rendered through the document path (error pages) keep the old
// render-hash fingerprint.
const DepSet = struct {
    files: [][]u8,
};

var dep_mutex: std.Io.Mutex = .init;
var dep_map: std.StringHashMapUnmanaged(DepSet) = .empty;
const dep_allocator = std.heap.page_allocator;

fn pollPathname(target: []const u8) []const u8 {
    return std.mem.sliceTo(target, '?');
}

fn depFoldOne(io: std.Io, path: []const u8) u64 {
    var hasher = std.hash.Wyhash.init(0);
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
        hasher.update("missing:");
        hasher.update(path);
        return hasher.final();
    };
    // The SQLite file is rewritten by the app's own writes on ordinary page
    // loads (schema guards in layout scripts, query() writes), so its mtime
    // AND its header change counter move after every reload — folding
    // either would make the poll see a change forever and refresh in a
    // loop. Size alone is stable across same-content rewrites and still
    // moves on most external writes (new pages allocated).
    if (db_notice_settings) |settings| {
        if (settings.engine == .sqlite and std.mem.eql(u8, path, settings.database)) {
            hasher.update("db:");
            hasher.update(path);
            hasher.update(std.mem.asBytes(&stat.size));
            return hasher.final();
        }
    }
    hasher.update("present:");
    hasher.update(path);
    hasher.update(std.mem.asBytes(&stat.size));
    hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    return hasher.final();
}

fn depIdentity(io: std.Io, files: []const []const u8) u64 {
    var folded: u64 = 0;
    for (files) |path| folded ^= depFoldOne(io, path);
    return folded;
}

/// The two identities the poll reports: the page's (dependency files) and
/// the stylesheet's (the same files plus `src/layout.css` — a css-only edit
/// moves only the second, so the client swaps the link instead of
/// reloading, exactly as the render-hash protocol did).
const DepIds = struct {
    page: u64,
    css: u64,
};

fn depIdsOf(io: std.Io, files: []const []const u8) DepIds {
    const page = depIdentity(io, files);
    return .{ .page = page, .css = page ^ depFoldOne(io, "src/layout.css") };
}

/// Replaces the dependency set for `pathname` and returns the files'
/// current identities (also embedded in the document head, so the poll
/// and the tab agree without rendering).
fn storeDeps(io: std.Io, pathname: []const u8, page_path: []const u8, layouts: []const []u8, components: []const template.ComponentUse) !DepIds {
    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |f| dep_allocator.free(f);
        files.deinit(dep_allocator);
    }
    try files.append(dep_allocator, try dep_allocator.dupe(u8, page_path));
    for (layouts) |layout| try files.append(dep_allocator, try dep_allocator.dupe(u8, layout));
    for (components) |component| try files.append(dep_allocator, try dep_allocator.dupe(u8, component.path));
    try files.append(dep_allocator, try dep_allocator.dupe(u8, "src/index.html"));
    if (db_notice_settings) |settings| {
        if (settings.engine == .sqlite) try files.append(dep_allocator, try dep_allocator.dupe(u8, settings.database));
    }
    const ids = depIdsOf(io, files.items);
    const owned = try files.toOwnedSlice(dep_allocator);

    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    const key = dep_allocator.dupe(u8, pathname) catch {
        for (owned) |f| dep_allocator.free(f);
        dep_allocator.free(owned);
        return error.OutOfMemory;
    };
    errdefer dep_allocator.free(key);
    const gop = try dep_map.getOrPut(dep_allocator, key);
    if (gop.found_existing) {
        dep_allocator.free(key);
        for (gop.value_ptr.files) |f| dep_allocator.free(f);
        dep_allocator.free(gop.value_ptr.files);
    }
    gop.value_ptr.* = .{ .files = owned };
    return ids;
}

/// The current identities of `pathname`'s recorded dependencies, or null
/// when no render has recorded any (error pages, first-ever poll).
fn currentDepIdentity(io: std.Io, pathname: []const u8) ?DepIds {
    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    const deps = dep_map.get(pathname) orelse return null;
    return depIdsOf(io, deps.files);
}

// The shared runtime asset (see bindings.runtimeAssetName): pages reference
// it by hashed name, this process caches the bytes + path once. Guarded by
// dep_mutex (the same lock protocol as the dep map).
var runtime_asset_path_cache: ?[]const u8 = null;
var runtime_asset_js_cache: ?[]const u8 = null;
var nav_runtime_asset_path_cache: ?[]const u8 = null;
var nav_runtime_asset_js_cache: ?[]const u8 = null;

fn runtimeAssetPath(io: std.Io) []const u8 {
    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    if (runtime_asset_path_cache) |p| return p;
    const name = bindings.runtimeAssetName(dep_allocator) catch return "/_norsa.js";
    const full = std.fmt.allocPrint(dep_allocator, "/{s}", .{name}) catch return "/_norsa.js";
    runtime_asset_path_cache = full;
    return full;
}

fn runtimeAssetJsCached(io: std.Io) []const u8 {
    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    if (runtime_asset_js_cache) |js| return js;
    const js = bindings.runtimeAssetJs(dep_allocator) catch return "";
    runtime_asset_js_cache = js;
    return js;
}

fn navRuntimeAssetPath(io: std.Io) []const u8 {
    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    if (nav_runtime_asset_path_cache) |p| return p;
    const name = navigation.runtimeAssetName(dep_allocator) catch return "/_norsa.nav.js";
    const full = std.fmt.allocPrint(dep_allocator, "/{s}", .{name}) catch return "/_norsa.nav.js";
    nav_runtime_asset_path_cache = full;
    return full;
}

fn navRuntimeAssetJsCached(io: std.Io) []const u8 {
    dep_mutex.lockUncancelable(io);
    defer dep_mutex.unlock(io);
    if (nav_runtime_asset_js_cache) |js| return js;
    const js = navigation.runtimeAssetJs(dep_allocator) catch return "";
    nav_runtime_asset_js_cache = js;
    return js;
}

const hot_reload_client =
    \\<script data-norsa-runtime="reload">
    \\if (!window.__norsaReload) {
    \\window.__norsaReload = true;
    \\let cssHash;
    \\let actedOn;
    \\// Server and database liveness, tracked from this poll: the first
    \\// answer logs the connection, a lost answer logs the stop (once, not
    \\// per retry), and the next answer logs the return — in the DevTools
    \\// console and as `norsa:server` / `norsa:db` events the toolbar's Log
    \\// tab records. `dbUp` starts from the notice this document was
    \\// rendered with and follows the poll's third field (`1`/`0`, a cached
    \\// server-side probe) from there.
    \\let serverUp = null;
    \\let dbUp = window.__norsaDb ? !!window.__norsaDb.ok : null;
    \\const announceServer = (text, up) => {
    \\try { window.dispatchEvent(new CustomEvent('norsa:server', { detail: { text: text, up: up } })); } catch (e) {}
    \\};
    \\const markServer = (up) => {
    \\if (serverUp === up) return;
    \\const first = serverUp === null;
    \\serverUp = up;
    \\if (!up) {
    \\console.warn('[Norsa] dev server stopped — hot-reload poll failing, retrying every 300 ms');
    \\announceServer('[Norsa] dev server stopped — hot-reload poll failing, retrying every 300 ms', false);
    \\} else if (first) {
    \\console.info('[Norsa] dev server connected — ' + location.origin + ' (hot-reload poll active)');
    \\announceServer('[Norsa] dev server connected — hot-reload poll active', true);
    \\} else {
    \\console.info('[Norsa] dev server back — hot-reload poll resumed');
    \\announceServer('[Norsa] dev server back — hot-reload poll resumed', true);
    \\}
    \\};
    \\// The poll starts from the hash the document was rendered with: a
    \\// stylesheet change made while the tab was closed or in the background
    \\// is picked up on the first poll instead of needing a reload.
    \\const seededMeta = document.querySelector('meta[data-norsa-page]');
    \\if (seededMeta && seededMeta.hasAttribute('data-norsa-css')) cssHash = seededMeta.getAttribute('data-norsa-css');
    \\// Overlay for errors that happen in the browser: created on demand,
    \\// replaced by a later error, and removed with the body on a swap.
    \\
    \\// The server tags the script with a map of every line it wrote: file,
    \\// line in that file, and the original text. These helpers turn the line
    \\// a browser reports back into `file:line` plus the offending word.
    \\const isIdChar = (c) => (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c === '_' || c === '$';
    \\const wordAt = (text, col) => {
    \\const grab = (i) => {
    \\if (i < 0 || i >= text.length || !isIdChar(text[i])) return null;
    \\let a = i; while (a > 0 && isIdChar(text[a - 1])) a--;
    \\let b = i; while (b < text.length && isIdChar(text[b])) b++;
    \\return { word: text.slice(a, b), at: a };
    \\};
    \\// Browsers disagree about whether the column is zero- or one-based, so
    \\// the position is accepted as given and one to the left.
    \\return grab(col) || grab(col - 1) || { word: '', at: col > 0 ? col - 1 : 0 };
    \\};
    \\const sourceMap = () => {
    \\if (window.__norsaSrcMap) return window.__norsaSrcMap;
    \\// Read from the tag when the script itself never ran, which is exactly
    \\// what happens while it holds a syntax error.
    \\const tag = document.getElementById('norsa-srcmap');
    \\if (tag) { try { window.__norsaSrcMap = JSON.parse(tag.textContent); } catch (e) {} }
    \\return window.__norsaSrcMap;
    \\};
    \\const locate = (bodyLine) => {
    \\const map = sourceMap();
    \\if (!map || !map.s || !(bodyLine > 0)) return null;
    \\for (const seg of map.s) {
    \\if (bodyLine < seg.b || bodyLine >= seg.b + seg.n) continue;
    \\const lines = String(seg.x === undefined ? '' : seg.x).split('\n');
    \\const rel = bodyLine - seg.b;
    \\return { file: seg.f, line: seg.l + rel, text: lines[rel] === undefined ? '' : lines[rel] };
    \\}
    \\return null;
    \\};
    \\const wordIndex = (text, word) => {
    \\let i = text.indexOf(word);
    \\while (i >= 0) {
    \\const before = i > 0 ? text[i - 1] : '';
    \\const after = i + word.length < text.length ? text[i + word.length] : '';
    \\if (!isIdChar(before) && !isIdChar(after)) return i;
    \\i = text.indexOf(word, i + 1);
    \\}
    \\return -1;
    \\};
    \\const describe = (message, loc, col) => {
    \\// V8 reports the column of the whole statement, not of the name that
    \\// failed, so the word the message itself carries ("oen is not defined")
    \\// is the truer culprit whenever it appears on the line.
    \\let hit = { word: '', at: 0 };
    \\if (loc.text) hit = wordAt(loc.text, col);
    \\const named = String(message).match(/([A-Za-z_$][A-Za-z0-9_$]*) is not defined/) || String(message).match(/reading ['"]([^'"]+)['"]/);
    \\if (named && named[1] && loc.text && named[1] !== hit.word) {
    \\const at = wordIndex(loc.text, named[1]);
    \\if (at >= 0) hit = { word: named[1], at: at };
    \\}
    \\let out = String(message) + '\n' + loc.file + ':' + loc.line;
    \\if (loc.text) {
    \\out += ':' + (hit.word ? hit.at + 1 : (col > 0 ? col : 1));
    \\out += '\n' + loc.text;
    \\if (hit.word) out += '\n' + ' '.repeat(hit.at) + '^ ' + hit.word;
    \\} else if (col > 0) {
    \\out += ':' + col;
    \\}
    \\return out;
    \\};
    \\// A frame inside the served document — the runtime, an async continuation,
    \\// a timer, an event handler — is a line in the HTML, not in the evaluated
    \\// script.
    \\const documentFrame = (line) => {
    \\const found = line.match(/(?:https?|file):\/\/([^/]+)([^:]*):(\d+):(\d+)\)?$/);
    \\if (!found) return null;
    \\if (found[1] + found[2].replace(/[?#].*$/, '') !== location.host + location.pathname) return null;
    \\return { line: Number(found[3]), col: Number(found[4]) };
    \\};
    \\// Every position the stack names, top frame first: an evaluated page line
    \\// or a line in the served document.
    \\const stackPositions = (stack) => {
    \\if (typeof stack !== 'string') return [];
    \\const out = [];
    \\for (const line of stack.split('\n')) {
    \\const evald = line.match(/<anonymous>:(\d+):(\d+)/);
    \\if (evald) { out.push({ eval: true, line: Number(evald[1]), col: Number(evald[2]) }); continue; }
    \\const doc = documentFrame(line);
    \\if (doc) out.push({ eval: false, line: doc.line, col: doc.col });
    \\}
    \\return out;
    \\};
    \\// The page is fetched to find where its script begins; each document line
    \\// maps through the source map from there, and the first frame that lands in
    \\// a source file wins (a runtime frame does not, the page line calling it
    \\// does, so `query()` failures name the call instead of the runtime).
    \\const fromDocument = (message, positions) => {
    \\const first = positions[0];
    \\const plain = () => showRuntimeError(message + '\n' + (location.pathname || '/') + ':' + first.line + ':' + first.col);
    \\// The search works backwards from the end of the document: this client
    \\// and the navigation runtime both quote these very patterns, so a
    \\// forward search would match their source instead of the real tags.
    \\fetch(location.href).then((response) => response.text()).then((html) => {
    \\const bodyEnd = html.lastIndexOf('</body>');
    \\let at = bodyEnd >= 0 ? html.lastIndexOf('<script>(function () {', bodyEnd) : -1;
    \\if (at < 0) at = html.lastIndexOf('<script>(function () {');
    \\if (at < 0) return plain();
    \\const start = (html.slice(0, at).match(/\n/g) || []).length + 1;
    \\for (const pos of positions) {
    \\const loc = locate(pos.line - start);
    \\if (loc) { showRuntimeError(describe(message, loc, pos.col)); return; }
    \\}
    \\plain();
    \\}).catch(plain);
    \\};
    \\// Both overlays share the bottom-right corner: the database notice keeps
    \\// clear of the runtime error card by moving above it whenever it shows.
    \\const stackDbNotice = () => {
    \\const notice = document.getElementById('norsa-db-notice');
    \\if (!notice) return;
    \\const error = document.getElementById('norsa-runtime-error');
    \\const lift = error && error.parentNode ? error.getBoundingClientRect().height + 12 : 0;
    \\notice.style.bottom = (16 + lift) + 'px';
    \\};
    \\const showRuntimeError = (message) => {
    \\let box = document.getElementById('norsa-runtime-error');
    \\if (!box) {
    \\box = document.createElement('div');
    \\box.id = 'norsa-runtime-error';
    \\box.setAttribute('style', 'position:fixed;right:16px;bottom:16px;max-width:440px;z-index:2147483647;background:#161a21;color:#e6e8ee;border:1px solid rgba(239,68,68,.4);border-radius:12px;box-shadow:0 18px 44px rgba(0,0,0,.5);font:14px/1.5 ui-sans-serif,system-ui,sans-serif;overflow:hidden');
    \\const head = document.createElement('div');
    \\head.setAttribute('style', 'display:flex;justify-content:space-between;align-items:center;gap:10px;padding:10px 14px;background:#12151b;border-bottom:1px solid #232833');
    \\const label = document.createElement('strong');
    \\label.textContent = 'RUNTIME ERROR';
    \\label.setAttribute('style', 'color:#ff8b8b;font:600 11px/1 ui-monospace,Menlo,monospace;letter-spacing:.12em');
    \\const dismiss = document.createElement('button');
    \\dismiss.textContent = '×';
    \\dismiss.setAttribute('aria-label', 'Dismiss');
    \\dismiss.setAttribute('style', 'background:none;border:0;color:#7d8494;font-size:18px;line-height:1;cursor:pointer');
    \\dismiss.addEventListener('click', () => { box.remove(); stackDbNotice(); });
    \\head.appendChild(label);
    \\head.appendChild(dismiss);
    \\const pre = document.createElement('pre');
    \\pre.setAttribute('style', 'margin:0;padding:12px 14px;white-space:pre-wrap;word-break:break-word;font:13px/1.55 ui-monospace,Menlo,monospace;color:#ffd9d9');
    \\box.appendChild(head);
    \\box.appendChild(pre);
    \\document.body.appendChild(box);
    \\}
    \\box.querySelector('pre').textContent = String(message);
    \\stackDbNotice();
    \\};
    \\// Every failure page code can hand over ends here: a position inside the
    \\// evaluated script or inside the document maps back to the file and line
    \\// that wrote it; anything else keeps its message or stack.
    \\const reportError = (reason) => {
    \\if (typeof reason === 'string') { showRuntimeError(reason); return; }
    \\const message = reason && reason.message ? String(reason.message) : String(reason);
    \\const positions = stackPositions(reason && reason.stack);
    \\for (const pos of positions) {
    \\if (!pos.eval) continue;
    \\const loc = locate(pos.line - 1);
    \\if (loc) { showRuntimeError(describe(message, loc, pos.col)); return; }
    \\}
    \\const framed = positions.filter((pos) => !pos.eval);
    \\if (framed.length > 0) { fromDocument(message, framed); return; }
    \\showRuntimeError(reason && reason.stack ? String(reason.stack) : message);
    \\};
    \\window.__norsaShowError = (reason) => reportError(reason);
    \\// A syntax error thrown by evaluated script text carries no position inside
    \\// that text: the engine reports the eval call site instead. Parsing the
    \\// same text again inside a worker does report line and column, which map
    \\// back through the source map, so the card can name the file and line
    \\// without reloading the document. A worker exists only on this path, and
    \\// `if(false){…}` keeps the check from running the page code.
    \\window.__norsaShowParseError = (err, code) => {
    \\const message = err && err.message ? String(err.message) : String(err);
    \\const plain = () => showRuntimeError('SyntaxError: ' + message + '\n\nThe page script could not be parsed. Fix the unbalanced brace, bracket, quote or comma and save: the page updates without reloading.');
    \\let url;
    \\try {
    \\url = URL.createObjectURL(new Blob(['if(false){\n' + code + '\n}\npostMessage("parsed");'], { type: 'text/javascript' }));
    \\} catch (e) { plain(); return; }
    \\let settled = false;
    \\let worker;
    \\const finish = () => {
    \\if (settled) return true;
    \\settled = true;
    \\try { if (worker) worker.terminate(); } catch (e) {}
    \\URL.revokeObjectURL(url);
    \\return false;
    \\};
    \\try { worker = new Worker(url); } catch (e) { finish(); plain(); return; }
    \\worker.onmessage = () => { if (finish()) return; plain(); };
    \\worker.onerror = (event) => {
    \\if (finish()) return;
    \\const text = String(event.message || message).replace(/^Uncaught /, '');
    \\const line = (event.lineno | 0) - 1;
    \\const col = event.colno | 0;
    \\const loc = line > 0 ? locate(line - 1) : null;
    \\if (loc) showRuntimeError(describe(text, loc, col));
    \\else if (line > 0) showRuntimeError(text + '\n\npage script:' + line + ':' + col);
    \\else plain();
    \\};
    \\setTimeout(() => { if (!finish()) plain(); }, 5000);
    \\};
    \\window.addEventListener('error', (event) => {
    \\const message = String(event.message || 'Uncaught error');
    \\const source = String(event.filename || '');
    \\const line = event.lineno | 0;
    \\const col = event.colno | 0;
    \\// Evaluated code reports its line inside the evaluated script instead of
    \\// the document: Chrome leaves the filename empty, other engines name the
    \\// eval site, and the top stack frame marks both.
    \\const stack = event.error && event.error.stack ? String(event.error.stack) : '';
    \\const frame = stack.split('\n').slice(1).find((part) => part.trim().length > 0) || '';
    \\const marked = (text) => text.indexOf('> eval') >= 0 || text.indexOf('eval at') >= 0 || text.indexOf('eval (') >= 0 || text.indexOf('<anonymous>:') >= 0;
    \\if (line > 0 && (source === '' || marked(source) || marked(frame))) {
    \\const loc = locate(line - 1);
    \\showRuntimeError(loc ? describe(message, loc, col) : message + '\n' + (source || location.pathname || '/') + ':' + line + ':' + col);
    \\return;
    \\}
    \\if (line > 0) {
    \\// The event names one line in the document. A frame in the evaluated
    \\// page script maps directly, and a runtime frame (a failed `query()`,
    \\// say) only sits above the page line that called it: both are read from
    \\// the stack so the report points at the call, not at the runtime.
    \\const positions = stackPositions(stack);
    \\for (const pos of positions) {
    \\if (!pos.eval) continue;
    \\const loc = locate(pos.line - 1);
    \\if (loc) { showRuntimeError(describe(message, loc, pos.col)); return; }
    \\}
    \\const framed = [{ line: line, col: col }].concat(positions.filter((pos) => !pos.eval));
    \\fromDocument(message, framed);
    \\return;
    \\}
    \\showRuntimeError(message);
    \\});
    \\window.addEventListener('unhandledrejection', (event) => {
    \\reportError(event.reason);
    \\});
    \\// Database notice: one card in the bottom-right corner per document load,
    \\// injected by the server only when `.env` (or the environment) configures a
    \\// database that failed to answer: the card carries the reason. A working
    \\// connection is already shown by the toolbar's status dot, so it stays quiet.
    \\const dbNotice = window.__norsaDb;
    \\if (dbNotice && !dbNotice.ok) {
    \\const accent = '#ef4444';
    \\const box = document.createElement('div');
    \\box.id = 'norsa-db-notice';
    \\box.setAttribute('role', 'status');
    \\box.setAttribute('style', 'position:fixed;right:16px;bottom:16px;max-width:380px;z-index:2147483647;background:#161a21;color:#e6e8ee;border:1px solid ' + accent + '66;border-radius:12px;box-shadow:0 18px 44px rgba(0,0,0,.45);font:13px/1.5 ui-sans-serif,system-ui,sans-serif;overflow:hidden');
    \\const head = document.createElement('div');
    \\head.setAttribute('style', 'display:flex;justify-content:space-between;align-items:center;gap:10px;padding:8px 12px;background:#12151b;border-bottom:1px solid #232833');
    \\const label = document.createElement('strong');
    \\label.textContent = 'DATABASE ERROR';
    \\label.setAttribute('style', 'color:' + accent + ';font:600 11px/1 ui-monospace,Menlo,monospace;letter-spacing:.12em');
    \\const dismiss = document.createElement('button');
    \\dismiss.textContent = '×';
    \\dismiss.setAttribute('aria-label', 'Dismiss');
    \\dismiss.setAttribute('style', 'background:none;border:0;color:#7d8494;font-size:18px;line-height:1;cursor:pointer');
    \\dismiss.addEventListener('click', () => box.remove());
    \\head.appendChild(label);
    \\head.appendChild(dismiss);
    \\const body = document.createElement('div');
    \\body.setAttribute('style', 'padding:10px 12px;white-space:pre-wrap;word-break:break-word;font:12px/1.5 ui-monospace,Menlo,monospace;color:#ffd9d9');
    \\const line = (text) => {
    \\const row = document.createElement('div');
    \\row.textContent = text;
    \\body.appendChild(row);
    \\};
    \\line(String(dbNotice.error));
    \\box.appendChild(head);
    \\box.appendChild(body);
    \\const place = () => {
    \\document.body.appendChild(box);
    \\stackDbNotice();
    \\// The success card is informational, so it leaves on its own; an error
    \\// stays long enough to be read and can always be dismissed by hand.
    \\setTimeout(() => { if (box.parentNode) box.remove(); }, dbNotice.ok ? 7000 : 20000);
    \\};
    \\if (document.body) place(); else document.addEventListener('DOMContentLoaded', place, { once: true });
    \\}
    \\const refreshStylesheet = () => {
    \\const link = document.querySelector('link[rel="stylesheet"][href*="/_norsa.css"]');
    \\if (link) link.href = '/_norsa.css?rev=' + cssHash;
    \\};
    \\// A form action url (`?/save`) answers every render by running the action,
    \\// and a refresh has no fields to send, so the action part goes first: an
    \\// edit must not submit the form again. The path alone is the page the
    \\// action's own `goto(location.pathname)` shows.
    \\const refresh = () => {
    \\if (location.search.indexOf('?/') === 0) history.replaceState(history.state, '', location.pathname);
    \\if (window.Norsa && typeof window.Norsa.refresh === 'function') window.Norsa.refresh();
    \\else location.reload();
    \\};
    \\async function check() {
    \\try {
    \\const path = location.pathname + location.search;
    \\const response = await fetch(path + (path.indexOf('?') >= 0 ? '&' : '?') + '__norsa_reload=1', { cache: 'no-store' });
    \\markServer(true);
    \\if (response.ok) {
    \\const parts = (await response.text()).split(':');
    \\const nextPage = parts[0] || '';
    \\const nextCss = parts[1] || '';
    \\if (parts[2] === '0' || parts[2] === '1') {
    \\const okNow = parts[2] === '1';
    \\if (dbUp === null) dbUp = okNow;
    \\else if (okNow !== dbUp) {
    \\dbUp = okNow;
    \\if (window.__norsaDb) {
    \\window.__norsaDb.ok = okNow;
    \\if (!okNow) window.__norsaDb.error = 'Database stopped answering — the dev server probe just failed.';
    \\else delete window.__norsaDb.error;
    \\}
    \\if (!okNow) {
    \\console.warn('[Norsa] database connection lost');
    \\try { window.dispatchEvent(new CustomEvent('norsa:db', { detail: { ok: false } })); } catch (e) {}
    \\} else {
    \\console.info('[Norsa] database connection restored');
    \\try { window.dispatchEvent(new CustomEvent('norsa:db', { detail: { ok: true } })); } catch (e) {}
    \\}
    \\}
    \\}
    \\// Stylesheet hashes are the same on every path, so only the page hash
    \\// has to be read back from the document that is currently showing.
    \\if (cssHash !== undefined && nextCss !== cssHash) {
    \\cssHash = nextCss;
    \\refreshStylesheet();
    \\} else {
    \\cssHash = nextCss;
    \\}
    \\const meta = document.querySelector('meta[data-norsa-page]');
    \\const shown = meta ? meta.getAttribute('data-norsa-page') : '';
    \\if (shown !== '' && nextPage !== shown && actedOn !== nextPage) {
    \\actedOn = nextPage;
    \\refresh();
    \\}
    \\}
    \\} catch (err) { markServer(false); }
    \\setTimeout(check, 300);
    \\}
    \\check();
    \\}
    \\</script>
;

const debug_bar_client =
    \\<script data-norsa-runtime="debug">
    \\(() => {
    \\if (window.__norsaDevBar) return;
    \\window.__norsaDevBar = true;
    \\const serverInfo = () => window.__norsaDebug || {};
    \\const dbInfo = () => window.__norsaDb || null;
    \\// Counters and open state live in sessionStorage: they survive client-side
    \\// navigation and a reload in the same tab, while the server fields come
    \\// from the document currently on screen.
    \\const defaults = {
    \\  open: false, tab: 'request', light: false, requests: 0, polls: 0, queries: 0, mails: 0,
    \\  reloads: 0, renders: 0, navs: 0, lastReload: null, lastRender: null,
    \\  lastNav: null, logs: [], lastQuery: null, lastMail: null, jobs: null
    \\};
    \\const saved = (() => {
    \\  try {
    \\    const parsed = JSON.parse(sessionStorage.getItem('__norsaDevBar') || 'null');
    \\    if (parsed && typeof parsed === 'object') return parsed;
    \\  } catch (e) {}
    \\  return {};
    \\})();
    \\const state = Object.assign({}, defaults, saved);
    \\if (!Array.isArray(state.logs)) state.logs = [];
    \\const save = () => { try { sessionStorage.setItem('__norsaDevBar', JSON.stringify(state)); } catch (e) {} };
    \\const fmtMs = (value) => {
    \\  const n = Number(value);
    \\  if (!isFinite(n) || n < 0) return '—';
    \\  return (n < 10 ? n.toFixed(1) : Math.round(n)) + ' ms';
    \\};
    \\const fmtBytes = (value) => {
    \\  const n = Number(value);
    \\  if (!isFinite(n) || n < 0) return '—';
    \\  if (n < 1024) return n + ' B';
    \\  if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
    \\  return (n / 1048576).toFixed(2) + ' MB';
    \\};
    \\const ago = (time) => {
    \\  if (!time) return 'never';
    \\  const seconds = Math.max(0, Math.round((Date.now() - time) / 1000));
    \\  if (seconds < 60) return seconds + 's ago';
    \\  if (seconds < 3600) return Math.round(seconds / 60) + 'm ago';
    \\  return Math.round(seconds / 3600) + 'h ago';
    \\};
    \\const timeOf = (time) => {
    \\  try { return new Date(time).toLocaleTimeString(); } catch (e) { return '—'; }
    \\};
    \\const statusLabel = (code) => {
    \\  if (code >= 500) return 'Server Error';
    \\  if (code === 404) return 'Not Found';
    \\  if (code >= 400) return 'Client Error';
    \\  if (code >= 300) return 'Redirect';
    \\  if (code >= 200) return 'OK';
    \\  return '';
    \\};
    \\const toneOf = (code) => code >= 500 ? 'bad' : code >= 400 ? 'warn' : code >= 300 ? 'info' : 'ok';
    \\const host = document.createElement('div');
    \\host.id = 'norsa-devbar';
    \\host.setAttribute('data-norsa-runtime', 'debug');
    \\host.innerHTML =
    \\  '<style>' +
    \\  '#norsa-devbar{--nd-fg:#e6e8ee;--nd-fg2:#dbe1ea;--nd-bg:#161a21;--nd-bg2:#12151b;--nd-line:#232833;--nd-line2:#2a2f3a;--nd-dim:#8b93a3;--nd-faint:#6b7280;--nd-chip:#1e2430;--nd-chipfg:#9aa3b2;--nd-icon:#7d8494;--nd-hoverline:#2f3644;--nd-soft:#1b2130;--nd-note:#a8b1c2;--nd-codebg:#0e1117;--nd-trig1:#223026;--nd-ok:#86efac;--nd-info:#7dd3fc;--nd-warn:#fcd34d;--nd-bad:#fca5a5;--nd-track:rgba(255,255,255,.03);--nd-grid:rgba(255,255,255,.07);--nd-rowline:rgba(255,255,255,.035);--nd-hoverbg:rgba(255,255,255,.04);position:fixed;right:0;bottom:0;z-index:2147483646;font:13px/1.45 ui-sans-serif,system-ui,-apple-system,sans-serif;color:var(--nd-fg);text-align:left}' +
    \\  '#norsa-devbar.nd-light{--nd-fg:#1c2430;--nd-fg2:#2b3546;--nd-bg:#ffffff;--nd-bg2:#eef2f7;--nd-line:#dbe2ec;--nd-line2:#c3cedd;--nd-dim:#64748b;--nd-faint:#64748b;--nd-chip:#e8eef5;--nd-chipfg:#475569;--nd-icon:#64748b;--nd-hoverline:#c3cedd;--nd-soft:#f1f5f9;--nd-note:#475569;--nd-codebg:#e2e8f0;--nd-trig1:#d9ecdf;--nd-ok:#15803d;--nd-info:#0369a1;--nd-warn:#b45309;--nd-bad:#dc2626;--nd-track:rgba(15,23,42,.06);--nd-grid:rgba(15,23,42,.09);--nd-rowline:rgba(15,23,42,.08);--nd-hoverbg:rgba(15,23,42,.05)}' +
    \\  '#norsa-devbar *{box-sizing:border-box}' +
    \\  '#nd-btn{position:fixed;right:0;bottom:0;display:flex;align-items:center;justify-content:center;width:34px;height:34px;padding:0;border-radius:8px 0 0 0;border:1px solid var(--nd-line2);border-right:0;border-bottom:0;background:radial-gradient(circle at 35% 30%,var(--nd-trig1),var(--nd-bg) 70%);cursor:pointer}' +
    \\  '#norsa-devbar.nd-open #nd-btn{display:none}' +
    \\  '#nd-btn img{width:19px;height:19px;display:block;pointer-events:none}' +
    \\  '.nd-fallback{display:none;font-size:15px;line-height:1}' +
    \\  '.nd-dot{position:absolute;right:4px;top:4px;width:9px;height:9px;border-radius:50%;border:2px solid var(--nd-bg);background:#64748b}' +
    \\  '.nd-dot.nd-ok{background:#22c55e}.nd-dot.nd-info{background:#38bdf8}.nd-dot.nd-warn{background:#f59e0b}.nd-dot.nd-bad{background:#ef4444}' +
    \\  '#nd-bar{position:fixed;left:0;right:0;bottom:0;width:100%;max-height:min(56vh,480px);display:flex;flex-direction:column;background:var(--nd-bg);border-top:1px solid var(--nd-line2);box-shadow:0 -18px 50px rgba(0,0,0,.45);transform:translateY(100%);opacity:0;visibility:hidden;transition:transform .18s ease,opacity .18s ease,visibility .18s;overflow:hidden}' +
    \\  '#nd-bar.nd-open{transform:none;opacity:1;visibility:visible}' +
    \\  '#nd-bar-top{display:flex;align-items:center;gap:9px;min-height:40px;padding:0 14px;background:var(--nd-bg2);border-bottom:1px solid var(--nd-line);white-space:nowrap;flex:0 0 auto}' +
    \\  '#nd-logo{width:19px;height:19px;display:block;flex:0 0 auto}' +
    \\  '#nd-name{font-weight:650;letter-spacing:.01em}' +
    \\  '#nd-version{color:var(--nd-dim);font:11px/1 ui-monospace,Menlo,monospace;padding:3px 6px;border:1px solid var(--nd-line2);border-radius:999px}' +
    \\  '#nd-status{font:600 11px/1.4 ui-monospace,Menlo,monospace;padding:3px 7px;border-radius:999px;background:var(--nd-chip);color:var(--nd-chipfg)}' +
    \\  '#nd-status.nd-ok{color:var(--nd-ok);background:rgba(34,197,94,.12)}#nd-status.nd-info{color:var(--nd-info);background:rgba(56,189,248,.12)}#nd-status.nd-warn{color:var(--nd-warn);background:rgba(245,158,11,.12)}#nd-status.nd-bad{color:var(--nd-bad);background:rgba(239,68,68,.12)}' +
    \\  '#nd-tabs{display:flex;align-items:stretch;gap:2px;margin-left:6px;overflow-x:auto;flex:1 1 auto;min-width:0;scrollbar-width:none}' +
    \\  '#nd-tabs::-webkit-scrollbar{display:none}' +
    \\  '.nd-tab{position:relative;display:inline-flex;align-items:center;gap:6px;background:none;border:0;border-bottom:2px solid transparent;color:var(--nd-dim);font:12px/1 ui-sans-serif,system-ui,sans-serif;padding:10px 9px 8px;cursor:pointer;white-space:nowrap}' +
    \\  '.nd-tab svg{width:14px;height:14px;flex:0 0 auto}' +
    \\  '.nd-tab:hover{color:var(--nd-fg2);background:var(--nd-hoverbg)}' +
    \\  '.nd-tab.nd-active{color:var(--nd-fg);border-bottom-color:#34d399;background:rgba(52,211,153,.08)}' +
    \\  '#nd-reset,#nd-theme{margin-left:8px;display:inline-flex;align-items:center;justify-content:center;width:26px;height:26px;background:none;border:1px solid transparent;border-radius:6px;color:var(--nd-icon);cursor:pointer;flex:0 0 auto}' +
    \\  '#nd-reset:hover,#nd-theme:hover{color:var(--nd-fg);border-color:var(--nd-hoverline);background:var(--nd-soft)}' +
    \\  '#nd-reset svg,#nd-theme svg{width:14px;height:14px}' +
    \\  '#nd-close{display:inline-flex;align-items:center;justify-content:center;width:26px;height:26px;background:none;border:1px solid transparent;border-radius:6px;color:var(--nd-icon);font-size:20px;line-height:1;cursor:pointer;flex:0 0 auto}' +
    \\  '#nd-close:hover{color:var(--nd-fg);border-color:var(--nd-hoverline);background:var(--nd-soft)}' +
    \\  '#nd-body{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:0 32px;align-content:start;width:100%;max-width:1100px;margin:0 auto;padding:14px 16px 18px;overflow:auto;flex:1;min-height:0}' +
    \\  '@media (max-width:760px){#nd-body{grid-template-columns:1fr}}' +
    \\  '.nd-sec{grid-column:1/-1;margin:2px 0 7px;color:var(--nd-dim);font:600 10px/1.2 ui-monospace,Menlo,monospace;letter-spacing:.14em;text-transform:uppercase}' +
    \\  '.nd-sec:not(:first-child){margin-top:14px}' +
    \\  '.nd-row{display:flex;align-items:baseline;gap:12px;padding:3px 0;border-bottom:1px solid var(--nd-rowline)}' +
    \\  '.nd-k{color:var(--nd-dim);flex:0 0 122px}' +
    \\  '.nd-v{flex:1;text-align:right;word-break:break-word}' +
    \\  '.nd-mono{font-family:ui-monospace,Menlo,monospace;font-size:12px}' +
    \\  '.nd-v.nd-ok{color:var(--nd-ok)}.nd-v.nd-info{color:var(--nd-info)}.nd-v.nd-warn{color:var(--nd-warn)}.nd-v.nd-bad{color:var(--nd-bad)}' +
    \\  '.nd-db-state{display:inline-flex;align-items:center;gap:7px}' +
    \\  '.nd-db-dot{width:9px;height:9px;border-radius:50%;background:#64748b;flex:0 0 auto}' +
    \\  '.nd-db-dot.nd-ok{background:#22c55e;box-shadow:0 0 7px rgba(34,197,94,.85)}' +
    \\  '.nd-db-dot.nd-bad{background:#ef4444;box-shadow:0 0 7px rgba(239,68,68,.85)}' +
    \\  '.nd-tab-dot{position:absolute;top:5px;right:2px;width:9px;height:9px;border-radius:50%;background:#64748b;border:2px solid var(--nd-bg2);box-shadow:0 1px 4px rgba(0,0,0,.45);z-index:1}' +
    \\  '.nd-tab-dot.nd-ok{background:#22c55e;box-shadow:0 0 6px rgba(34,197,94,.85)}' +
    \\  '.nd-tab-dot.nd-bad{background:#ef4444;box-shadow:0 0 6px rgba(239,68,68,.85)}' +
    \\  '.nd-timeline{grid-column:1/-1;margin:2px 0 4px}' +
    \\  '.nd-tl-head,.nd-tl-row{display:grid;grid-template-columns:minmax(120px,1.2fr) 64px 58px 2fr;gap:10px;align-items:center;padding:3px 0}' +
    \\  '.nd-tl-head{color:var(--nd-faint);font:600 10px/1.4 ui-monospace,Menlo,monospace;letter-spacing:.1em;text-transform:uppercase;border-bottom:1px solid var(--nd-line);padding-bottom:5px}' +
    \\  '.nd-tl-row{border-bottom:1px solid var(--nd-rowline)}' +
    \\  '.nd-tl-name{color:var(--nd-fg2);word-break:break-word}' +
    \\  '.nd-tl-comp{color:var(--nd-dim);font:11px/1.4 ui-monospace,Menlo,monospace}' +
    \\  '.nd-tl-dur{color:var(--nd-fg);font:11px/1.4 ui-monospace,Menlo,monospace;text-align:right}' +
    \\  '.nd-tl-track{position:relative;height:12px;border-radius:3px;background-color:var(--nd-track);background-image:linear-gradient(90deg,var(--nd-grid) 1px,transparent 1px);background-size:25% 100%}' +
    \\  '.nd-tl-bar{position:absolute;top:2px;height:8px;border-radius:4px;background:linear-gradient(90deg,#f59e0b,#f97316);min-width:3px}' +
    \\  '.nd-tl-scale{position:relative;height:14px;color:var(--nd-faint);font:10px/1.4 ui-monospace,Menlo,monospace;text-transform:none;letter-spacing:0}' +
    \\  '.nd-tl-scale span{position:absolute;white-space:nowrap}' +
    \\  '.nd-note{grid-column:1/-1;margin:8px 0;padding:8px 10px;border-radius:8px;background:var(--nd-soft);color:var(--nd-note);font-size:12px;white-space:pre-wrap;word-break:break-word}' +
    \\  '.nd-code-wrap{grid-column:1/-1;min-width:0;margin:8px 0 0}' +
    \\  '.nd-code{display:block;box-sizing:border-box;margin:0;padding:9px 10px;border-radius:8px;background:var(--nd-codebg);border:1px solid var(--nd-line);color:var(--nd-fg);font:12px/1.55 ui-monospace,Menlo,monospace;white-space:pre-wrap;overflow-wrap:anywhere;word-break:break-word;max-height:150px;overflow:auto}' +
    \\  '.nd-actions{grid-column:1/-1;display:flex;gap:8px;margin-top:12px;flex-wrap:wrap}' +
    \\  '.nd-action{background:var(--nd-chip);border:1px solid var(--nd-hoverline);color:var(--nd-fg2);font:12px/1 ui-sans-serif,system-ui,sans-serif;border-radius:7px;padding:7px 10px;cursor:pointer}' +
    \\  '.nd-action:hover{border-color:var(--nd-hoverline);color:var(--nd-fg)}' +
    \\  '.nd-log{grid-column:1/-1;display:flex;gap:8px;padding:5px 0;border-bottom:1px solid var(--nd-rowline);font-size:12px;align-items:flex-start}' +
    \\  '.nd-log-time{flex:0 0 84px;color:var(--nd-faint);font-family:ui-monospace,Menlo,monospace;font-size:11px;white-space:nowrap}' +
    \\  '.nd-log-text{flex:1;white-space:pre-wrap;word-break:break-word}' +
    \\  '.nd-log.nd-warn .nd-log-text{color:var(--nd-warn)}.nd-log.nd-bad .nd-log-text{color:var(--nd-bad)}.nd-log.nd-info .nd-log-text{color:var(--nd-info)}' +
    \\  '.nd-tab:focus-visible{outline:1px solid #34d399;outline-offset:-2px;border-radius:4px}' +
    \\  '#nd-reset:focus-visible,#nd-theme:focus-visible,#nd-close:focus-visible{outline:1px solid #34d399;outline-offset:0}' +
    \\  '.nd-files{grid-column:1/-1;margin:2px 0 4px}' +
    \\  '.nd-file{display:flex;align-items:baseline;gap:10px;padding:5px 0;border-bottom:1px solid var(--nd-rowline)}' +
    \\  '.nd-tag{flex:0 0 auto;color:var(--nd-ok);background:rgba(52,211,153,.1);border:1px solid rgba(52,211,153,.25);border-radius:5px;padding:2px 6px;font:600 10px/1.3 ui-monospace,Menlo,monospace;letter-spacing:.03em;text-transform:uppercase}' +
    \\  '.nd-tag.nd-page{color:var(--nd-info);background:rgba(56,189,248,.1);border-color:rgba(56,189,248,.25)}' +
    \\  '.nd-tag.nd-count{color:var(--nd-warn);background:rgba(245,158,11,.1);border-color:rgba(245,158,11,.25)}' +
    \\  '.nd-path{flex:1;text-align:right;color:var(--nd-fg2);font:12px/1.45 ui-monospace,Menlo,monospace;word-break:break-word}' +
    \\  '.nd-filter{grid-column:1/-1;width:100%;margin:2px 0 8px;background:var(--nd-codebg);border:1px solid var(--nd-line);border-radius:7px;color:var(--nd-fg);font:12px/1.4 ui-sans-serif,system-ui,sans-serif;padding:7px 10px}' +
    \\  '.nd-filter:focus{outline:1px solid #34d399;border-color:#34d399}' +
    \\  '.nd-routes{grid-column:1/-1;margin:2px 0 4px}' +
    \\  '.nd-route{display:flex;align-items:baseline;gap:10px;padding:5px 6px;border-bottom:1px solid var(--nd-rowline);border-radius:6px;text-decoration:none}' +
    \\  '.nd-route:hover{background:var(--nd-hoverbg)}' +
    \\  '.nd-route-url{color:var(--nd-info);font:12px/1.45 ui-monospace,Menlo,monospace;word-break:break-word}' +
    \\  '.nd-route:hover .nd-route-url{color:var(--nd-info);text-decoration:underline}' +
    \\  '.nd-route-file{flex:1;text-align:right;color:var(--nd-faint);font:11px/1.45 ui-monospace,Menlo,monospace;word-break:break-word}' +
    \\  '.nd-route.nd-current{background:rgba(52,211,153,.07)}' +
    \\  '.nd-route.nd-current .nd-route-url{color:var(--nd-ok)}' +
    \\  '@media (max-width:860px){.nd-tab span:not(.nd-tab-dot){display:none}.nd-tab{padding:10px 8px}#nd-name{display:none}}' +
    \\  '</style>' +
    \\  '<button id="nd-btn" type="button" aria-label="Norsa dev tools" aria-expanded="false" title="Norsa dev tools (Ctrl+Shift+D)"><img data-norsa-logo src="/favicon.svg" alt="Norsa"><span class="nd-fallback">🌿</span><span class="nd-dot" id="nd-dot"></span></button>' +
    \\  '<section id="nd-bar" aria-label="Norsa development toolbar" aria-hidden="true">' +
    \\  '<div id="nd-bar-top">' +
    \\  '<img data-norsa-logo id="nd-logo" src="/favicon.svg" alt=""><span class="nd-fallback" id="nd-logo-fallback">🌿</span>' +
    \\  '<span id="nd-name">Norsa</span><span id="nd-version">dev</span><span id="nd-status">—</span>' +
    \\  '<nav id="nd-tabs">' +
    \\  '<button class="nd-tab" data-tab="request"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="4" y="3" width="16" height="18" rx="2"></rect><path d="M8 8h8M8 12h8M8 16h5"></path></svg><span>Request</span></button>' +
    \\  '<button class="nd-tab" data-tab="timers"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="9"></circle><path d="M12 7v5l3 2"></path></svg><span>Timers</span></button>' +
    \\  '<button class="nd-tab" data-tab="routes"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="6" cy="19" r="2"></circle><circle cx="18" cy="5" r="2"></circle><path d="M8 19h6a4 4 0 0 0 0-8H9a4 4 0 0 1 0-8h7"></path></svg><span>Routes</span></button>' +
    \\  '<button class="nd-tab" data-tab="components"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3 4 7.5v9L12 21l8-4.5v-9L12 3Z"></path><path d="M4 7.5 12 12l8-4.5M12 12v9"></path></svg><span>Components</span></button>' +
    \\  '<button class="nd-tab" data-tab="database"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><ellipse cx="12" cy="5" rx="8" ry="3"></ellipse><path d="M4 5v6c0 1.7 3.6 3 8 3s8-1.3 8-3V5"></path><path d="M4 11v6c0 1.7 3.6 3 8 3s8-1.3 8-3v-6"></path></svg><span class="nd-tab-dot nd-bad" id="nd-db-tab-dot"></span><span>Database</span></button>' +
    \\  '<button class="nd-tab" data-tab="jobs"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M12 3v3M12 18v3M3 12h3M18 12h3"></path><circle cx="12" cy="12" r="4"></circle></svg><span>Jobs</span></button>' +
    \\  '<button class="nd-tab" data-tab="hot"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 12a8 8 0 1 1-2.34-5.66"></path><path d="M20 4v5h-5"></path></svg><span>Hot reload</span></button>' +
    \\  '<button class="nd-tab" data-tab="logs"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><rect x="3" y="4" width="18" height="16" rx="2"></rect><path d="m7 9 3 3-3 3M13 15h4"></path></svg><span>Logs</span></button>' +
    \\  '</nav>' +
    \\  '<button id="nd-reset" type="button" title="Reset counters" aria-label="Reset counters"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M3 12a9 9 0 1 0 3-6.7"></path><path d="M3 4v5h5"></path></svg></button>' +
    \\  '<button id="nd-theme" type="button" title="Toggle dark mode" aria-label="Toggle dark mode"></button>' +
    \\  '<button id="nd-close" type="button" aria-label="Close">×</button>' +
    \\  '</div>' +
    \\  '<div id="nd-body"></div>' +
    \\  '</section>';
    \\document.documentElement.appendChild(host);
    \\const dbTabDot = host.querySelector('#nd-db-tab-dot');
    \\const themeBtn = host.querySelector('#nd-theme');
    \\const moonSvg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"></path></svg>';
    \\const sunSvg = '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><circle cx="12" cy="12" r="4"></circle><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"></path></svg>';
    \\// The toolbar's own theme toggle restyles only the toolbar (via the
    \\// `nd-light` class and its CSS variables); the page theme is untouched.
    \\// The choice rides along in the persisted toolbar state.
    \\const syncThemeIcon = () => {
    \\  if (!themeBtn) return;
    \\  const dark = !state.light;
    \\  if (themeBtn.dataset.dark === String(dark)) return;
    \\  themeBtn.dataset.dark = String(dark);
    \\  themeBtn.innerHTML = dark ? sunSvg : moonSvg;
    \\};
    \\if (state.light) host.classList.add('nd-light');
    \\syncThemeIcon();
    \\const btn = host.querySelector('#nd-btn');
    \\const panel = host.querySelector('#nd-bar');
    \\const dot = host.querySelector('#nd-dot');
    \\const versionEl = host.querySelector('#nd-version');
    \\const statusEl = host.querySelector('#nd-status');
    \\const bodyEl = host.querySelector('#nd-body');
    \\// The Norsa mark is a plain image: when a project has no favicon the
    \\// inline leaf stands in rather than leaving a broken image in the bar.
    \\for (const img of host.querySelectorAll('img[data-norsa-logo]')) {
    \\  img.addEventListener('error', () => {
    \\    img.style.display = 'none';
    \\    const fallback = img.parentElement && img.parentElement.querySelector('.nd-fallback');
    \\    if (fallback) fallback.style.display = 'inline-block';
    \\  });
    \\}
    \\// ── helpers to build rows without ever parsing page data as markup ──
    \\const el = (tag, cls, text) => {
    \\  const node = document.createElement(tag);
    \\  if (cls) node.className = cls;
    \\  if (text !== undefined && text !== null) node.textContent = String(text);
    \\  return node;
    \\};
    \\const row = (label, value, tone, mono, live) => {
    \\  const line = el('div', 'nd-row');
    \\  line.appendChild(el('span', 'nd-k', label));
    \\  const shown = value === undefined || value === null || value === '' ? '—' : String(value);
    \\  const cell = el('span', 'nd-v' + (mono ? ' nd-mono' : '') + (tone ? ' nd-' + tone : ''), shown);
    \\  if (live) {
    \\    cell.setAttribute('data-live', live.key || '');
    \\    if (live.kind) cell.setAttribute('data-live-kind', live.kind);
    \\  }
    \\  line.appendChild(cell);
    \\  return line;
    \\};
    \\const section = (text) => el('div', 'nd-sec', text);
    \\const note = (text) => el('div', 'nd-note', text);
    \\// A source file row: `tag` names its role (page, layout, a use count),
    \\// `path` is shown mono so it can be copied or read at a glance.
    \\const fileItem = (path, tag, tone) => {
    \\  const line = el('div', 'nd-file');
    \\  line.appendChild(el('span', 'nd-tag' + (tone ? ' nd-' + tone : ''), tag));
    \\  line.appendChild(el('span', 'nd-path', path));
    \\  return line;
    \\};
    \\// ── counters taken from the browser ────────────────────────────────
    \\const countNavigations = () => {
    \\  if (window.__norsaNavCountWrapped || !window.history) return;
    \\  window.__norsaNavCountWrapped = true;
    \\  for (const name of ['pushState', 'replaceState']) {
    \\    const original = history[name];
    \\    if (typeof original !== 'function') continue;
    \\    history[name] = function () {
    \\      const result = original.apply(this, arguments);
    \\      if (name === 'pushState') { state.navs += 1; state.lastNav = Date.now(); save(); }
    \\      return result;
    \\    };
    \\  }
    \\};
    \\const wrapReload = () => {
    \\  if (window.__norsaReloadWrapped) return;
    \\  try {
    \\    window.__norsaReloadWrapped = true;
    \\    const original = location.reload.bind(location);
    \\    location.reload = function () {
    \\      state.reloads += 1;
    \\      state.lastReload = Date.now();
    \\      save();
    \\      return original();
    \\    };
    \\  } catch (e) {}
    \\};
    \\const wrapRefresh = () => {
    \\  if (window.Norsa && typeof window.Norsa.refresh === 'function' && !window.Norsa.__norsaDevWrapped) {
    \\    window.Norsa.__norsaDevWrapped = true;
    \\    const original = window.Norsa.refresh;
    \\    window.Norsa.refresh = function () {
    \\      state.renders += 1;
    \\      state.lastRender = Date.now();
    \\      save();
    \\      return original.apply(this, arguments);
    \\    };
    \\  }
    \\};
    \\// The hot reload poll and every page fetch pass through here, so the
    \\// toolbar can report traffic without asking the server.
    \\const wrapFetch = () => {
    \\  if (window.__norsaFetchWrapped || typeof window.fetch !== 'function') return;
    \\  window.__norsaFetchWrapped = true;
    \\  const original = window.fetch;
    \\  window.fetch = function () {
    \\    let url = '';
    \\    try { url = typeof arguments[0] === 'string' ? arguments[0] : (arguments[0] && arguments[0].url) || ''; } catch (e) {}
    \\    state.requests += 1;
    \\    if (url.indexOf('__norsa_reload') >= 0) state.polls += 1;
    \\    if (state.requests % 20 === 0) save();
    \\    return original.apply(this, arguments);
    \\  };
    \\};
    \\// query(sql, params) uses a synchronous XMLHttpRequest, so that is where
    \\// database traffic is visible. Only calls to /_norsa/query are recorded;
    \\// everything else passes through untouched.
    \\const wrapXhr = () => {
    \\  if (window.__norsaXhrWrapped || typeof XMLHttpRequest === 'undefined') return;
    \\  window.__norsaXhrWrapped = true;
    \\  const open = XMLHttpRequest.prototype.open;
    \\  const send = XMLHttpRequest.prototype.send;
    \\  XMLHttpRequest.prototype.open = function (method, url) {
    \\    try { this.__norsaUrl = String(url); } catch (e) {}
    \\    return open.apply(this, arguments);
    \\  };
    \\  XMLHttpRequest.prototype.send = function (payload) {
    \\    const url = this.__norsaUrl || '';
    \\    const isQuery = url.indexOf('/_norsa/query') >= 0;
    \\    const isMail = url.indexOf('/_norsa/mail') >= 0;
    \\    if (!isQuery && !isMail) return send.apply(this, arguments);
    \\    const started = performance.now();
    \\    let parsed = {};
    \\    try { parsed = JSON.parse(String(payload)) || {}; } catch (e) {}
    \\    const record = (status) => {
    \\      if (isMail) {
    \\        const args = Array.isArray(parsed.args) ? parsed.args : [];
    \\        state.mails += 1;
    \\        state.lastMail = { to: String(args[0] || ''), subject: String(args[1] || ''), ms: Math.round((performance.now() - started) * 10) / 10, status: status, at: Date.now() };
    \\      } else {
    \\        state.queries += 1;
    \\        state.lastQuery = { sql: String(parsed.sql || ''), ms: Math.round((performance.now() - started) * 10) / 10, status: status, at: Date.now() };
    \\      }
    \\      save();
    \\      if (state.open && state.tab === 'database') renderBody();
    \\    };
    \\    try {
    \\      const result = send.apply(this, arguments);
    \\      record(this.status);
    \\      return result;
    \\    } catch (err) {
    \\      record(0);
    \\      throw err;
    \\    }
    \\  };
    \\};
    \\// ── tab content ────────────────────────────────────────────────────
    \\const navTiming = () => {
    \\  try {
    \\    const entry = performance.getEntriesByType && performance.getEntriesByType('navigation')[0];
    \\    if (entry) return entry;
    \\  } catch (e) {}
    \\  const legacy = performance.timing;
    \\  if (!legacy) return null;
    \\  return {
    \\    startTime: 0,
    \\    responseStart: legacy.responseStart - legacy.navigationStart,
    \\    domContentLoadedEventEnd: legacy.domContentLoadedEventEnd - legacy.navigationStart,
    \\    loadEventEnd: legacy.loadEventEnd - legacy.navigationStart,
    \\    transferSize: undefined,
    \\    type: 'navigate'
    \\  };
    \\};
    \\const renderRequest = (info) => {
    \\  const frag = document.createDocumentFragment();
    \\  const code = Number(info.status) || 0;
    \\  frag.appendChild(section('Request'));
    \\  frag.appendChild(row('Method', info.method));
    \\  frag.appendChild(row('Path', info.path || (location.pathname + location.search), null, true));
    \\  frag.appendChild(row('Status', code ? code + ' ' + statusLabel(code) : '—', code ? toneOf(code) : null));
    \\  frag.appendChild(row('Route', info.route || '(no page file)', null, true));
    \\  frag.appendChild(section('Render'));
    \\  frag.appendChild(row('Server render', fmtMs(info.renderMs)));
    \\  frag.appendChild(row('Response size', fmtBytes(info.bytes)));
    \\  frag.appendChild(row('Requests', state.requests, null, null, { key: 'requests' }));
    \\  frag.appendChild(row('Navigations', state.navs, null, null, { key: 'navs' }));
    \\  frag.appendChild(section('Environment'));
    \\  frag.appendChild(row('Norsa', info.version || '—'));
    \\  frag.appendChild(row('Mode', info.mode || 'development'));
    \\  frag.appendChild(row('Server', location.host, null, true));
    \\  if (info.failed) frag.appendChild(note('This document is the error page: the last render failed.'));
    \\  return frag;
    \\};
    \\// ── routes and components the render actually read ─────────────────
    \\const routeFiles = (info) => {
    \\  const layouts = Array.isArray(info.layouts) ? info.layouts : [];
    \\  const page = info.route ? String(info.route) : '';
    \\  return { page, layouts };
    \\};
    \\const renderRoutes = (info) => {
    \\  const frag = document.createDocumentFragment();
    \\  const files = routeFiles(info);
    \\  const components = Array.isArray(info.components) ? info.components : [];
    \\  const routes = Array.isArray(info.routes) ? info.routes : [];
    \\  const code = Number(info.status) || 0;
    \\  frag.appendChild(section('Matched route'));
    \\  frag.appendChild(row('Path', info.path || (location.pathname + location.search), null, true));
    \\  frag.appendChild(row('Status', code ? code + ' ' + statusLabel(code) : '—', code ? toneOf(code) : null));
    \\  frag.appendChild(row('Page', files.page || '(no page file)', null, true));
    \\  frag.appendChild(row('Layouts', files.layouts.length));
    \\  frag.appendChild(row('Components', components.length));
    \\  frag.appendChild(section('Files used'));
    \\  if (!files.page && files.layouts.length === 0) {
    \\    frag.appendChild(note('No page or layout file answered this route.'));
    \\  } else {
    \\    const list = el('div', 'nd-files');
    \\    if (files.page) list.appendChild(fileItem(files.page, 'page', 'page'));
    \\    files.layouts.forEach((path, index) => {
    \\      list.appendChild(fileItem(path, index === 0 ? 'layout' : 'layout ' + (index + 1)));
    \\    });
    \\    frag.appendChild(list);
    \\  }
    \\  if (info.failed) frag.appendChild(note('The matched page threw, so this document is the error page.'));
    \\  // Every page in the project, at the bottom of the tab: the server walks
    \\  // src/pages per request, so a page added while the tab is open shows up
    \\  // on the next navigation. Rows are real anchors, so clicking one goes
    \\  // through the normal client-side navigation.
    \\  frag.appendChild(section('All available routes (' + routes.length + ')'));
    \\  if (routes.length === 0) {
    \\    frag.appendChild(note('No page.nsn files found under src/pages.'));
    \\  } else {
    \\    const filter = el('input', 'nd-filter');
    \\    filter.type = 'text';
    \\    filter.placeholder = 'Filter routes…';
    \\    filter.setAttribute('aria-label', 'Filter routes');
    \\    const list = el('div', 'nd-routes');
    \\    const here = location.pathname.replace(/\/+$/, '') || '/';
    \\    for (const route of routes) {
    \\      const url = String(route.url || '/');
    \\      const isCurrent = route.file === info.route || url === here;
    \\      const line = el('a', 'nd-route' + (isCurrent ? ' nd-current' : ''));
    \\      line.href = url;
    \\      line.dataset.search = (url + ' ' + (route.file || '')).toLowerCase();
    \\      line.appendChild(el('span', 'nd-route-url', url));
    \\      if (route.dynamic) line.appendChild(el('span', 'nd-tag nd-count', 'dynamic'));
    \\      if (route.protected) line.appendChild(el('span', 'nd-tag', 'auth'));
    \\      if (route.kind === 'api') line.appendChild(el('span', 'nd-tag nd-page', 'API'));
    \\      if (route.methods) line.appendChild(el('span', 'nd-tag nd-count', route.methods));
    \\      if (isCurrent) line.appendChild(el('span', 'nd-tag nd-page', 'current'));
    \\      line.appendChild(el('span', 'nd-route-file', route.file || ''));
    \\      list.appendChild(line);
    \\    }
    \\    filter.addEventListener('input', () => {
    \\      const needle = filter.value.trim().toLowerCase();
    \\      for (const line of list.children) {
    \\        line.style.display = !needle || (line.dataset.search || '').indexOf(needle) >= 0 ? '' : 'none';
    \\      }
    \\    });
    \\    frag.appendChild(filter);
    \\    frag.appendChild(list);
    \\  }
    \\  return frag;
    \\};
    \\const renderComponents = (info) => {
    \\  const frag = document.createDocumentFragment();
    \\  const components = Array.isArray(info.components) ? info.components : [];
    \\  let expansions = 0;
    \\  for (const component of components) expansions += Number(component.count) || 1;
    \\  frag.appendChild(section('Components used'));
    \\  frag.appendChild(row('Files', components.length));
    \\  frag.appendChild(row('Expansions', expansions));
    \\  frag.appendChild(section('Expanded by the page and its layouts'));
    \\  if (components.length === 0) {
    \\    frag.appendChild(note('This page uses no components.'));
    \\    return frag;
    \\  }
    \\  const list = el('div', 'nd-files');
    \\  for (const component of components) {
    \\    const count = Number(component.count) || 1;
    \\    list.appendChild(fileItem(component.path, count > 1 ? '×' + count : 'used', count > 1 ? 'count' : ''));
    \\  }
    \\  frag.appendChild(list);
    \\  return frag;
    \\};
    \\// CodeIgniter-style waterfall: one row per render phase, its bar
    \\// positioned by start offset and sized by duration on a shared axis.
    \\const timelineEl = (segments, totalMs) => {
    \\  const wrap = el('div', 'nd-timeline');
    \\  let total = Number(totalMs) || 0;
    \\  for (const segment of segments) {
    \\    total = Math.max(total, (Number(segment.start) || 0) + (Number(segment.dur) || 0));
    \\  }
    \\  if (!(total > 0)) total = 1;
    \\  const head = el('div', 'nd-tl-head');
    \\  head.appendChild(el('span', null, 'Name'));
    \\  head.appendChild(el('span', null, 'Phase'));
    \\  const durHead = el('span', null, 'Duration');
    \\  durHead.style.textAlign = 'right';
    \\  head.appendChild(durHead);
    \\  const scale = el('div', 'nd-tl-scale');
    \\  for (let tickIndex = 0; tickIndex <= 4; tickIndex += 1) {
    \\    const tick = el('span', null, Math.round(total * tickIndex / 4) + ' ms');
    \\    tick.style.left = (tickIndex * 25) + '%';
    \\    tick.style.transform = tickIndex === 0 ? 'none' : tickIndex === 4 ? 'translateX(-100%)' : 'translateX(-50%)';
    \\    scale.appendChild(tick);
    \\  }
    \\  head.appendChild(scale);
    \\  wrap.appendChild(head);
    \\  for (const segment of segments) {
    \\    const start = Number(segment.start) || 0;
    \\    const dur = Number(segment.dur) || 0;
    \\    const line = el('div', 'nd-tl-row');
    \\    line.appendChild(el('span', 'nd-tl-name', segment.name));
    \\    line.appendChild(el('span', 'nd-tl-comp', segment.component || 'Timer'));
    \\    line.appendChild(el('span', 'nd-tl-dur', fmtMs(dur)));
    \\    const track = el('div', 'nd-tl-track');
    \\    const bar = el('span', 'nd-tl-bar');
    \\    bar.style.left = (start / total * 100) + '%';
    \\    bar.style.width = Math.max(dur / total * 100, 0.6) + '%';
    \\    bar.title = segment.name + ' — ' + fmtMs(dur);
    \\    track.appendChild(bar);
    \\    line.appendChild(track);
    \\    wrap.appendChild(line);
    \\  }
    \\  return wrap;
    \\};
    \\const renderTimers = (info) => {
    \\  const frag = document.createDocumentFragment();
    \\  frag.appendChild(section('Server'));
    \\  frag.appendChild(row('Render', fmtMs(info.renderMs)));
    \\  const segments = (Array.isArray(info.segments) ? info.segments : []).filter((segment) => segment && segment.name);
    \\  if (segments.length) frag.appendChild(timelineEl(segments, info.renderMs));
    \\  frag.appendChild(section('Browser'));
    \\  const timing = navTiming();
    \\  if (timing) {
    \\    frag.appendChild(row('Time to first byte', fmtMs(timing.responseStart - timing.startTime)));
    \\    frag.appendChild(row('DOM content loaded', fmtMs(timing.domContentLoadedEventEnd - timing.startTime)));
    \\    frag.appendChild(row('Load event', fmtMs(timing.loadEventEnd - timing.startTime)));
    \\    if (timing.transferSize) frag.appendChild(row('Transfer size', fmtBytes(timing.transferSize)));
    \\    frag.appendChild(row('Navigation type', timing.type || '—'));
    \\  } else {
    \\    frag.appendChild(note('Navigation Timing is not available in this browser.'));
    \\  }
    \\  frag.appendChild(section('Session'));
    \\  frag.appendChild(row('Uptime', Math.round(performance.now() / 1000) + ' s', null, null, { kind: 'uptime' }));
    \\  const memory = performance.memory;
    \\  if (memory) {
    \\    frag.appendChild(row('JS heap used', fmtBytes(memory.usedJSHeapSize)));
    \\    frag.appendChild(row('JS heap total', fmtBytes(memory.totalJSHeapSize)));
    \\  }
    \\  return frag;
    \\};
    \\const renderJobs = () => {
    \\  const frag = document.createDocumentFragment();
    \\  const info = state.jobs;
    \\  if (!info) {
    \\    frag.appendChild(note('Loading…'));
    \\    fetch('/__norsa_jobs', { cache: 'no-store' }).then((response) => response.json()).then((data) => {
    \\      state.jobs = data;
    \\      if (state.open && state.tab === 'jobs') renderBody();
    \\    }).catch(() => {
    \\      state.jobs = { configured: false };
    \\      if (state.open && state.tab === 'jobs') renderBody();
    \\    });
    \\    return frag;
    \\  }
    \\  if (!info.configured) {
    \\    frag.appendChild(note('No database configured, so there is no job queue.'));
    \\    return frag;
    \\  }
    \\  frag.appendChild(section('Queue'));
    \\  const counts = info.counts || {};
    \\  const names = Object.keys(counts);
    \\  if (!names.length) frag.appendChild(note('No jobs in the queue.'));
    \\  for (const name of names) frag.appendChild(row(name, counts[name], name === 'failed' ? 'bad' : name === 'pending' ? 'info' : 'ok'));
    \\  frag.appendChild(section('Recent jobs'));
    \\  const jobs = info.jobs || [];
    \\  if (!jobs.length) frag.appendChild(note('No jobs yet.'));
    \\  for (const job of jobs) {
    \\    frag.appendChild(row(String(job.id).slice(0, 12), job.queue + ' · ' + job.state + ' · attempts ' + job.attempts + (job.last_error ? ' · ' + job.last_error : ''), job.state === 'failed' ? 'bad' : job.state === 'done' ? 'ok' : 'info'));
    \\  }
    \\  frag.appendChild(section('Schedule'));
    \\  const schedule = info.schedule || [];
    \\  if (!schedule.length) frag.appendChild(note('No recurring entries. Add one with ns jobs:schedule add.'));
    \\  for (const entry of schedule) frag.appendChild(row(entry.name, entry.cron + ' · last run ' + (entry.last_run ? new Date(entry.last_run * 60000).toLocaleString() : 'never')));
    \\  return frag;
    \\};
    \\const renderDatabase = () => {
    \\  const frag = document.createDocumentFragment();
    \\  const database = dbInfo();
    \\  // The dot carries the connection state at a glance: green when the
    \\  // database answered, red when it errored or is not configured at all.
    \\  const statusRow = (text, tone, dotTone) => {
    \\    const line = el('div', 'nd-row');
    \\    line.appendChild(el('span', 'nd-k', 'Status'));
    \\    const cell = el('span', 'nd-v' + (tone ? ' nd-' + tone : ''));
    \\    const state = el('span', 'nd-db-state');
    \\    state.appendChild(el('span', 'nd-db-dot nd-' + dotTone));
    \\    state.appendChild(el('span', null, text));
    \\    cell.appendChild(state);
    \\    line.appendChild(cell);
    \\    return line;
    \\  };
    \\  frag.appendChild(section('Connection'));
    \\  if (database) {
    \\    frag.appendChild(statusRow(database.ok ? 'Connected' : 'Error', database.ok ? 'ok' : 'bad', database.ok ? 'ok' : 'bad'));
    \\    if (database.ok) frag.appendChild(row('Database', String(database.info || 'Database connected.'), null, true));
    \\    else frag.appendChild(note(String(database.error || 'Connection failed.')));
    \\    if (database.size != null && database.size !== undefined) frag.appendChild(row('File size', fmtBytes(database.size)));
    \\  } else {
    \\    frag.appendChild(statusRow('Not configured', 'info', 'bad'));
    \\    frag.appendChild(note('Add DB_* settings to .env to enable query(sql, params).'));
    \\  }
    \\  frag.appendChild(section('Queries'));
    \\  frag.appendChild(row('Executed', state.queries, null, null, { key: 'queries' }));
    \\  if (state.lastQuery) {
    \\    const last = state.lastQuery;
    \\    frag.appendChild(row('Last status', last.status, last.status >= 400 ? 'warn' : 'ok'));
    \\    frag.appendChild(row('Last duration', fmtMs(last.ms)));
    \\    frag.appendChild(section('Last statement'));
    \\    { const wrap = el('div', 'nd-code-wrap'); wrap.appendChild(el('pre', 'nd-code', last.sql || '(empty)')); frag.appendChild(wrap); }
    \\  } else {
    \\    frag.appendChild(note('No query(sql, params) call has run in this tab yet.'));
    \\  }
    \\  frag.appendChild(section('Mail'));
    \\  frag.appendChild(row('Sent', state.mails, null, null, { key: 'mails' }));
    \\  if (state.lastMail) {
    \\    const last = state.lastMail;
    \\    frag.appendChild(row('Last status', last.status, last.status >= 400 ? 'warn' : 'ok'));
    \\    frag.appendChild(row('Last duration', fmtMs(last.ms)));
    \\    frag.appendChild(row('Last recipient', last.to || '(none)', null, true));
    \\    if (last.subject) frag.appendChild(row('Last subject', last.subject, null, true));
    \\  } else {
    \\    frag.appendChild(note('No mail(...) call has run in this tab yet.'));
    \\  }
    \\  return frag;
    \\};
    \\const action = (label, run) => {
    \\  const button = el('button', 'nd-action', label);
    \\  button.type = 'button';
    \\  button.addEventListener('click', run);
    \\  return button;
    \\};
    \\const renderHot = () => {
    \\  const frag = document.createDocumentFragment();
    \\  frag.appendChild(section('Watcher'));
    \\  frag.appendChild(row('State', 'active', 'ok'));
    \\  frag.appendChild(row('Poll interval', '300 ms'));
    \\  frag.appendChild(row('Polls', state.polls, null, null, { key: 'polls' }));
    \\  frag.appendChild(section('Counters'));
    \\  frag.appendChild(row('Reloads', state.reloads, null, null, { key: 'reloads' }));
    \\  frag.appendChild(row('Last reload', ago(state.lastReload), null, null, { key: 'lastReload', kind: 'ago' }));
    \\  frag.appendChild(row('Re-renders', state.renders, null, null, { key: 'renders' }));
    \\  frag.appendChild(row('Last render', ago(state.lastRender), null, null, { key: 'lastRender', kind: 'ago' }));
    \\  frag.appendChild(row('Navigations', state.navs, null, null, { key: 'navs' }));
    \\  frag.appendChild(row('Last navigation', ago(state.lastNav), null, null, { key: 'lastNav', kind: 'ago' }));
    \\  const actions = el('div', 'nd-actions');
    \\  actions.appendChild(action('Re-render now', () => {
    \\    if (window.Norsa && typeof window.Norsa.refresh === 'function') window.Norsa.refresh();
    \\    else location.reload();
    \\  }));
    \\  actions.appendChild(action('Reload page', () => location.reload()));
    \\  frag.appendChild(actions);
    \\  return frag;
    \\};
    \\const renderLogs = () => {
    \\  const frag = document.createDocumentFragment();
    \\  frag.appendChild(section('Console'));
    \\  if (!state.logs.length) frag.appendChild(note('No warnings or errors captured in this tab.'));
    \\  for (let index = state.logs.length - 1; index >= 0; index -= 1) {
    \\    const entry = state.logs[index] || {};
    \\    const line = el('div', 'nd-log nd-' + (entry.level === 'warn' ? 'warn' : entry.level === 'info' ? 'info' : 'bad'));
    \\    line.appendChild(el('span', 'nd-log-time', timeOf(entry.at)));
    \\    line.appendChild(el('span', 'nd-log-text', entry.text || ''));
    \\    frag.appendChild(line);
    \\  }
    \\  if (state.logs.length) {
    \\    const actions = el('div', 'nd-actions');
    \\    actions.appendChild(action('Clear log', () => { state.logs = []; save(); renderBody(); }));
    \\    frag.appendChild(actions);
    \\  }
    \\  return frag;
    \\};
    \\const renderBody = () => {
    \\  const info = serverInfo();
    \\  const builders = { request: renderRequest, routes: renderRoutes, components: renderComponents, timers: renderTimers, database: renderDatabase, jobs: renderJobs, hot: renderHot, logs: renderLogs };
    \\  const builder = builders[state.tab] || renderRequest;
    \\  // Rebuilding a tab preserves the reader's place in the panel instead of
    \\  // jumping back to the top.
    \\  const scroll = bodyEl.scrollTop;
    \\  bodyEl.replaceChildren(builder(info));
    \\  bodyEl.scrollTop = scroll;
    \\  for (const tab of host.querySelectorAll('.nd-tab')) {
    \\    tab.classList.toggle('nd-active', tab.getAttribute('data-tab') === state.tab);
    \\  }
    \\};
    \\const updateHeader = () => {
    \\  const info = serverInfo();
    \\  const code = Number(info.status) || 0;
    \\  versionEl.textContent = 'v' + (info.version || 'dev');
    \\  statusEl.textContent = code ? code + ' ' + statusLabel(code) : 'dev';
    \\  statusEl.className = code ? toneOf(code) : '';
    \\  dot.className = 'nd-dot' + (code ? ' nd-' + toneOf(code) : '');
    \\  // The Database tab carries the same connection dot as the tab body:
    \\  // green only when the database answered, red otherwise.
    \\  const database = dbInfo();
    \\  if (dbTabDot) dbTabDot.className = 'nd-tab-dot ' + (database && database.ok ? 'nd-ok' : 'nd-bad');
    \\};
    \\const refreshLive = () => {
    \\  for (const cell of bodyEl.querySelectorAll('[data-live]')) {
    \\    const key = cell.getAttribute('data-live');
    \\    const kind = cell.getAttribute('data-live-kind');
    \\    if (kind === 'ago') cell.textContent = ago(state[key]);
    \\    else if (kind === 'uptime') cell.textContent = Math.round(performance.now() / 1000) + ' s';
    \\    else cell.textContent = state[key] === undefined || state[key] === null ? '0' : String(state[key]);
    \\  }
    \\};
    \\let seenInfo = null;
    \\const render = () => {
    \\  wrapRefresh();
    \\  updateHeader();
    \\  syncThemeIcon();
    \\  // A navigation swaps `window.__norsaDebug`, and the routes/components
    \\  // tabs describe exactly that request: rebuild when it changes. Otherwise
    \\  // counters are patched in place, so buttons stay under the pointer.
    \\  const current = window.__norsaDebug || null;
    \\  if (state.open) {
    \\    if (current !== seenInfo || bodyEl.childElementCount === 0) renderBody();
    \\    else refreshLive();
    \\  }
    \\  seenInfo = current;
    \\};
    \\// ── wiring ─────────────────────────────────────────────────────────
    \\const setOpen = (open, focus) => {
    \\  state.open = !!open;
    \\  // Focus must leave the bar before it is hidden from assistive tech.
    \\  const inside = panel.contains(document.activeElement);
    \\  if (!state.open && inside) document.activeElement.blur();
    \\  panel.classList.toggle('nd-open', state.open);
    \\  host.classList.toggle('nd-open', state.open);
    \\  panel.inert = !state.open;
    \\  panel.setAttribute('aria-hidden', state.open ? 'false' : 'true');
    \\  btn.setAttribute('aria-expanded', state.open ? 'true' : 'false');
    \\  save();
    \\  updateHeader();
    \\  if (state.open) {
    \\    renderBody();
    \\    if (focus) {
    \\      // The panel slides in; focusing before the transition starts is a
    \\      // no-op because the element is not focusable while hidden.
    \\      setTimeout(() => {
    \\        const first = panel.querySelector('.nd-tab');
    \\        if (first) first.focus();
    \\      }, 200);
    \\    }
    \\  } else if (inside) {
    \\    btn.focus();
    \\  }
    \\};
    \\btn.addEventListener('click', () => setOpen(!state.open, true));
    \\host.querySelector('#nd-close').addEventListener('click', () => setOpen(false));
    \\if (themeBtn) {
    \\  themeBtn.addEventListener('click', () => {
    \\    state.light = !state.light;
    \\    host.classList.toggle('nd-light', state.light);
    \\    save();
    \\    syncThemeIcon();
    \\  });
    \\}
    \\host.querySelector('#nd-reset').addEventListener('click', () => {
    \\  state.requests = 0; state.polls = 0; state.queries = 0; state.mails = 0;
    \\  state.reloads = 0; state.renders = 0; state.navs = 0;
    \\  state.lastReload = null; state.lastRender = null; state.lastNav = null;
    \\  state.lastQuery = null; state.lastMail = null; state.logs = [];
    \\  save();
    \\  renderBody();
    \\});
    \\for (const tab of host.querySelectorAll('.nd-tab')) {
    \\  tab.addEventListener('click', () => {
    \\    state.tab = tab.getAttribute('data-tab') || 'request';
    \\    save();
    \\    renderBody();
    \\  });
    \\}
    \\window.addEventListener('keydown', (event) => {
    \\  if (event.key === 'Escape' && state.open) setOpen(false);
    \\  if (event.ctrlKey && event.shiftKey && (event.key === 'D' || event.key === 'd')) {
    \\    event.preventDefault();
    \\    setOpen(!state.open, true);
    \\  }
    \\});
    \\// ── error log ──────────────────────────────────────────────────────
    \\const pushLog = (level, text) => {
    \\  try {
    \\    state.logs.push({ level: level, text: String(text).slice(0, 800), at: Date.now() });
    \\    if (state.logs.length > 40) state.logs.splice(0, state.logs.length - 40);
    \\    save();
    \\    if (state.open && state.tab === 'logs') renderBody();
    \\  } catch (e) {}
    \\};
    \\// The hot-reload poll reports server and database transitions here so
    \\// the Log tab (and, for the database, the Database tab) tracks reality
    \\// instead of the state at page load.
    \\window.addEventListener('norsa:server', (event) => {
    \\  const detail = (event && event.detail) || {};
    \\  pushLog(detail.up ? 'info' : 'warn', detail.text || 'Dev server state changed.');
    \\});
    \\window.addEventListener('norsa:db', (event) => {
    \\  const ok = !!(event && event.detail && event.detail.ok);
    \\  pushLog(ok ? 'info' : 'warn', ok ? 'Database connection restored.' : 'Database connection lost — the dev server probe is failing.');
    \\  if (state.open && state.tab === 'database') renderBody();
    \\});
    \\window.addEventListener('error', (event) => {
    \\  pushLog('error', (event && event.message) || 'Uncaught error');
    \\});
    \\window.addEventListener('unhandledrejection', (event) => {
    \\  const reason = event && event.reason;
    \\  pushLog('error', (reason && reason.message) || String(reason || 'Unhandled rejection'));
    \\});
    \\if (!console.__norsaDevWrapped) {
    \\  console.__norsaDevWrapped = true;
    \\  for (const level of ['error', 'warn']) {
    \\    const original = console[level];
    \\    if (typeof original !== 'function') continue;
    \\    console[level] = function () {
    \\      try {
    \\        const text = Array.from(arguments).map((part) => part && part.message ? part.message : String(part)).join(' ');
    \\        // `[Norsa]` lines are the hot-reload client's own announcements;
    \\        // they reach this log structured, via `norsa:server`/`norsa:db`.
    \\        if (text.indexOf('[Norsa]') !== 0) pushLog(level, text);
    \\      } catch (e) {}
    \\      return original.apply(console, arguments);
    \\    };
    \\  }
    \\}
    \\countNavigations();
    \\wrapReload();
    \\wrapFetch();
    \\wrapXhr();
    \\updateHeader();
    \\setOpen(state.open);
    \\setInterval(() => render(), 1000);
    \\})();
    \\</script>
;

/// One route in the project: the URL a `page.nsn` answers, the file behind
/// it, and whether the folder pattern is dynamic (`[slug]`) or protected
/// (`+folder`, which serves the segment without the `+`).
const RouteKind = enum { page, api };

const RouteEntry = struct {
    url: []u8,
    file: []u8,
    dynamic: bool,
    protected: bool,
    kind: RouteKind = .page,
    /// API routes only: the declared methods, comma separated ("GET, POST").
    methods: ?[]u8 = null,
};

/// Frees a route list from `collectRoutesAlloc`.
fn freeRoutesAlloc(allocator: std.mem.Allocator, routes: []const RouteEntry) void {
    for (routes) |route| {
        allocator.free(route.url);
        allocator.free(route.file);
        if (route.methods) |methods| allocator.free(methods);
    }
    if (routes.len > 0) allocator.free(routes);
}

/// Every route in the project, sorted by URL. The development server walks
/// `src/pages` on each page response (development only, and cheap next to a
/// render), mirroring the router's mapping: `src/pages/docs/page.nsn` serves
/// `/docs`, `[slug]` folders report their pattern and `+` folders the bare
/// segment. A project without `src/pages` simply yields no routes.
fn collectRoutesAlloc(io: std.Io, allocator: std.mem.Allocator) ![]RouteEntry {
    var out: std.ArrayList(RouteEntry) = .empty;
    errdefer freeRoutesAlloc(allocator, out.items);
    try collectRoutesInDir(io, allocator, &out, "src/pages", "", false, false, 0, .page);
    try collectRoutesInDir(io, allocator, &out, "src/api", "/api", false, false, 0, .api);
    var index: usize = 1;
    while (index < out.items.len) : (index += 1) {
        var hole = index;
        while (hole > 0 and std.mem.order(u8, out.items[hole - 1].url, out.items[hole].url) == .gt) : (hole -= 1) {
            const held = out.items[hole - 1];
            out.items[hole - 1] = out.items[hole];
            out.items[hole] = held;
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn collectRoutesInDir(
    io: std.Io,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(RouteEntry),
    dir_path: []const u8,
    url_prefix: []const u8,
    dynamic: bool,
    protected: bool,
    depth: usize,
    kind: RouteKind,
) !void {
    if (depth > 16) return;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .directory) {
            const seg_dynamic = entry.name.len > 1 and entry.name[0] == '[';
            const seg_protected = entry.name.len > 1 and entry.name[0] == '+';
            const display = if (seg_protected) entry.name[1..] else entry.name;
            const child_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name });
            defer allocator.free(child_dir);
            const child_url = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ url_prefix, display });
            defer allocator.free(child_url);
            try collectRoutesInDir(io, allocator, out, child_dir, child_url, dynamic or seg_dynamic, protected or seg_protected, depth + 1, kind);
        } else if (entry.kind == .file and std.mem.eql(u8, entry.name, "page.nsn")) {
            const url = try allocator.dupe(u8, if (url_prefix.len == 0) "/" else url_prefix);
            errdefer allocator.free(url);
            const file = try std.fmt.allocPrint(allocator, "{s}/page.nsn", .{dir_path});
            errdefer allocator.free(file);
            // An API route lists the methods its declarations answer, in the
            // conventional order, so the toolbar shows what each endpoint does.
            var methods: ?[]u8 = null;
            if (kind == .api) {
                if (std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(1024 * 1024))) |source| {
                    defer allocator.free(source);
                    const decls = api.parseAlloc(allocator, source) catch &.{};
                    defer {
                        for (decls) |decl| {
                            allocator.free(decl.name);
                            allocator.free(decl.sql);
                        }
                        if (decls.len > 0) allocator.free(decls);
                    }
                    const order = [_]struct { method: api.Method, text: []const u8 }{
                        .{ .method = .get, .text = "GET" },
                        .{ .method = .post, .text = "POST" },
                        .{ .method = .put, .text = "PUT" },
                        .{ .method = .patch, .text = "PATCH" },
                        .{ .method = .delete, .text = "DELETE" },
                    };
                    var joined: std.ArrayList(u8) = .empty;
                    defer joined.deinit(allocator);
                    for (order) |candidate| {
                        for (decls) |decl| {
                            if (decl.method != candidate.method) continue;
                            if (joined.items.len > 0) try joined.appendSlice(allocator, ", ");
                            try joined.appendSlice(allocator, candidate.text);
                            break;
                        }
                    }
                    if (joined.items.len > 0) methods = try joined.toOwnedSlice(allocator);
                } else |_| {}
            }
            errdefer if (methods) |list| allocator.free(list);
            try out.append(allocator, .{ .url = url, .file = file, .dynamic = dynamic, .protected = protected, .kind = kind, .methods = methods });
        }
    }
}

/// The per-request object the development toolbar reads from the head of the
/// document: the request it answered, the files the render touched (page,
/// layouts, expanded components) and every route the project defines, so the
/// bar can list them all without another round trip. Strings go through
/// `appendJsonString`, which escapes anything that could close the script
/// tag the object travels in.
fn debugInfoAlloc(
    allocator: std.mem.Allocator,
    method: []const u8,
    target: []const u8,
    status: u16,
    route_path: ?[]const u8,
    layouts: []const []const u8,
    components: []const template.ComponentUse,
    segments: []const template.Segment,
    routes: []const RouteEntry,
    render_ms: u64,
    body_len: usize,
    failed: bool,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"version\":");
    try appendJsonString(&out, allocator, build_options.version);
    try out.appendSlice(allocator, ",\"mode\":\"development\",\"method\":");
    try appendJsonString(&out, allocator, method);
    try out.appendSlice(allocator, ",\"path\":");
    try appendJsonString(&out, allocator, target);
    var number_buf: [96]u8 = undefined;
    try out.appendSlice(allocator, try std.fmt.bufPrint(
        &number_buf,
        ",\"status\":{d},\"renderMs\":{d},\"bytes\":{d}",
        .{ status, render_ms, body_len },
    ));
    if (route_path) |path| {
        try out.appendSlice(allocator, ",\"route\":");
        try appendJsonString(&out, allocator, path);
    } else {
        try out.appendSlice(allocator, ",\"route\":null");
    }
    try out.appendSlice(allocator, ",\"layouts\":[");
    for (layouts, 0..) |path, index| {
        if (index > 0) try out.append(allocator, ',');
        try appendJsonString(&out, allocator, path);
    }
    try out.appendSlice(allocator, "],\"components\":[");
    for (components, 0..) |component, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"path\":");
        try appendJsonString(&out, allocator, component.path);
        var count_buf: [48]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(&count_buf, ",\"count\":{d}}}", .{component.count}));
    }
    try out.appendSlice(allocator, "],\"segments\":[");
    for (segments, 0..) |segment, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"name\":");
        try appendJsonString(&out, allocator, segment.name);
        try out.appendSlice(allocator, ",\"component\":");
        try appendJsonString(&out, allocator, segment.component);
        var seg_buf: [96]u8 = undefined;
        try out.appendSlice(allocator, try std.fmt.bufPrint(
            &seg_buf,
            ",\"start\":{d:.2},\"dur\":{d:.2}}}",
            .{ segment.start_ms, segment.dur_ms },
        ));
    }
    try out.appendSlice(allocator, "],\"routes\":[");
    for (routes, 0..) |route, index| {
        if (index > 0) try out.append(allocator, ',');
        try out.appendSlice(allocator, "{\"url\":");
        try appendJsonString(&out, allocator, route.url);
        try out.appendSlice(allocator, ",\"file\":");
        try appendJsonString(&out, allocator, route.file);
        try out.appendSlice(allocator, if (route.dynamic) ",\"dynamic\":true" else ",\"dynamic\":false");
        try out.appendSlice(allocator, if (route.protected) ",\"protected\":true" else ",\"protected\":false");
        try out.appendSlice(allocator, if (route.kind == .api) ",\"kind\":\"api\"" else ",\"kind\":\"page\"");
        if (route.methods) |methods| {
            try out.appendSlice(allocator, ",\"methods\":");
            try appendJsonString(&out, allocator, methods);
        }
        try out.append(allocator, '}');
    }
    try out.appendSlice(allocator, if (failed) "],\"failed\":true}" else "],\"failed\":false}");
    return try out.toOwnedSlice(allocator);
}

/// Places `hot_reload_client` in the head of `document`, tagged with the hash
/// `page_hash` of the markup it was rendered from, falling back to the end of
/// the document when it has no head to hold them. `css_hash` seeds the poll's
/// stylesheet baseline through `meta[data-norsa-css]`, so a css change made
/// while the tab was away is fetched on the first poll instead of surviving
/// until the next css edit.
fn withHotReloadClientAlloc(io: std.Io, allocator: std.mem.Allocator, document: []const u8, page_hash: u64, css_hash: ?u64, debug_info: []const u8) ![]u8 {
    // The notice is re-probed for every document rather than served from the
    // startup copy: a database that stops (or starts) after `ns dev` must
    // show its real state on the next load, and the corner card keys off it.
    // Without stored settings — the tests hand-set the notice — the stored
    // string stands, with the SQLite file size re-read as before so a save
    // that grew the database shows up on the next page load.
    var fresh_notice: []const u8 = db_notice;
    var fresh_owned = false;
    if (db_notice_settings) |settings| {
        if (dbNoticeAlloc(io, allocator, settings)) |fresh| {
            fresh_notice = fresh;
            fresh_owned = true;
        } else |_| {}
    } else if (db_notice.len > 0 and db_notice_path.len > 0) {
        if (sqliteFileSize(io, db_notice_path)) |size| {
            const marker = ",\"size\":";
            if (std.mem.indexOf(u8, db_notice, marker)) |at| {
                var out: std.ArrayList(u8) = .empty;
                errdefer out.deinit(allocator);
                try out.appendSlice(allocator, db_notice[0..at]);
                var num_buf: [24]u8 = undefined;
                const num = std.fmt.bufPrint(&num_buf, "{d}", .{size}) catch unreachable;
                try out.appendSlice(allocator, ",\"size\":");
                try out.appendSlice(allocator, num);
                try out.append(allocator, '}');
                fresh_notice = try out.toOwnedSlice(allocator);
                fresh_owned = true;
            }
        }
    }
    defer if (fresh_owned) allocator.free(fresh_notice);
    const notice = if (fresh_notice.len > 0)
        try std.fmt.allocPrint(allocator, "<script>window.__norsaDb = {s};</script>", .{fresh_notice})
    else
        "";
    defer if (notice.len > 0) allocator.free(notice);
    // The per-request debug object carries no `data-norsa-runtime` marker, so
    // client-side navigation re-evaluates it and the toolbar always describes
    // the document on screen; the toolbar script itself does carry the marker
    // and is skipped, keeping one bar (and its counters) per tab.
    const debug_data = if (debug_info.len > 0)
        try std.fmt.allocPrint(allocator, "<script>window.__norsaDebug = {s};</script>", .{debug_info})
    else
        "";
    defer if (debug_data.len > 0) allocator.free(debug_data);
    const head = if (css_hash) |hash|
        // The css hash rides in the same tag the poll already reads, so a
        // document always advertises the stylesheet it was rendered with.
        try std.fmt.allocPrint(allocator, "<meta data-norsa-page=\"{x}\" data-norsa-css=\"{x}\">{s}{s}{s}{s}", .{ page_hash, hash, notice, debug_data, debug_bar_client, hot_reload_client })
    else
        try std.fmt.allocPrint(allocator, "<meta data-norsa-page=\"{x}\">{s}{s}{s}{s}", .{ page_hash, notice, debug_data, debug_bar_client, hot_reload_client });
    defer allocator.free(head);
    if (std.mem.indexOf(u8, document, "</head>")) |index| {
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ document[0..index], head, document[index..] });
    }
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ document, head });
}

test "hot reload client is placed in the head and stays idempotent" {
    const allocator = std.testing.allocator;
    const markup = "<html><head></head><body></body></html>";
    const document = try withHotReloadClientAlloc(std.testing.io, allocator, markup, router.pageHash(markup), null, "");
    defer allocator.free(document);

    const injected = std.mem.indexOf(u8, document, "<script data-norsa-runtime=\"reload\">") orelse return error.TestUnexpectedResult;
    const head_close = std.mem.indexOf(u8, document, "</head>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(injected < head_close);
    try std.testing.expect(std.mem.indexOf(u8, document, "window.Norsa.refresh") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "location.reload()") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "__norsa_reload=1") != null);
    // Parse errors are located in place; only the poll's last resort reloads.
    try std.testing.expect(std.mem.indexOf(u8, document, "__norsaShowParseError") != null);
    // A refresh on a form action url drops the action part first, so an edit
    // never runs the action again with no fields.
    try std.testing.expect(std.mem.indexOf(u8, document, "location.search.indexOf('?/') === 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "history.replaceState(history.state, '', location.pathname)") != null);

    // The tag carries the hash of the markup beside it, so a navigation
    // brings its own baseline instead of leaving the poller to compare
    // against a hash recorded for some other path.
    const expected = try std.fmt.allocPrint(allocator, "<meta data-norsa-page=\"{x}\">", .{router.pageHash(markup)});
    defer allocator.free(expected);
    try std.testing.expect(std.mem.indexOf(u8, document, expected) != null);
    try std.testing.expect(std.mem.indexOf(u8, document, "meta[data-norsa-page]") != null);

    // With a css hash the tag carries it, so the poll starts from the
    // stylesheet this document was rendered with.
    const seeded = try withHotReloadClientAlloc(std.testing.io, allocator, markup, router.pageHash(markup), 0xabcdef, "");
    defer allocator.free(seeded);
    try std.testing.expect(std.mem.indexOf(u8, seeded, "data-norsa-css=\"abcdef\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "data-norsa-css") != null);

    // without a head the script still reaches the document
    const tail = try withHotReloadClientAlloc(std.testing.io, allocator, "<html><body></body></html>", 0, null, "");
    defer allocator.free(tail);
    try std.testing.expect(std.mem.indexOf(u8, tail, "data-norsa-runtime=\"reload\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail, "data-norsa-page=") != null);
}

test "database notices are escaped json" {
    const allocator = std.testing.allocator;
    const also = try dbNoticeJsonAlloc(allocator, false, "database \"x\" </script>\nnext", null);
    defer allocator.free(also);

    // The message can never close the script tag it travels in, and the parsed
    // value is exactly what the database reported.
    try std.testing.expect(std.mem.indexOf(u8, also, "</script") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, also, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("database \"x\" </script> next", parsed.value.object.get("error").?.string);

    const connected = try dbNoticeJsonAlloc(allocator, true, "postgres@127.0.0.1:5432/myapp", null);
    defer allocator.free(connected);
    try std.testing.expectEqualStrings(
        "{\"ok\":true,\"info\":\"postgres@127.0.0.1:5432/myapp\"}",
        connected,
    );

    // A SQLite file carries its size; Postgres never does.
    const sized = try dbNoticeJsonAlloc(allocator, true, "db/azmayn.db", 94208);
    defer allocator.free(sized);
    try std.testing.expectEqualStrings(
        "{\"ok\":true,\"info\":\"db/azmayn.db\",\"size\":94208}",
        sized,
    );
    const sized_failed = try dbNoticeJsonAlloc(allocator, false, "db/azmayn.db", 0);
    defer allocator.free(sized_failed);
    try std.testing.expect(std.mem.indexOf(u8, sized_failed, ",\"size\":0}") != null);
}

test "dependency identity tracks file size, content edits and disappearance" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/dep.txt", .{tmp.sub_path});
    defer allocator.free(path);

    try tmp.dir.writeFile(io, .{ .sub_path = "dep.txt", .data = "hello" });
    const files = [_][]const u8{path};
    const first = depIdentity(io, &files);
    try std.testing.expectEqual(first, depIdentity(io, &files));

    // A size-changing edit always moves the identity.
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.txt", .data = "hello, longer" });
    try std.testing.expect(first != depIdentity(io, &files));

    // A missing file folds to its marker, distinct from both states.
    const present = depIdentity(io, &files);
    try tmp.dir.deleteFile(io, "dep.txt");
    const missing = depIdentity(io, &files);
    try std.testing.expect(present != missing);
    try std.testing.expectEqual(missing, depIdentity(io, &files));

    // Restoring the file (size + a fresh mtime) moves it again.
    try tmp.dir.writeFile(io, .{ .sub_path = "dep.txt", .data = "hello, longer" });
    try std.testing.expect(missing != depIdentity(io, &files));
}

test "the database size in the notice is re-read from the live file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const markup = "<html><head></head><body></body></html>";

    const saved_notice = db_notice;
    const saved_path = db_notice_path;
    defer {
        db_notice = saved_notice;
        db_notice_path = saved_path;
    }

    // A real file on disk: the injected notice carries the file's own size.
    var tmp_path = std.testing.tmpDir(.{});
    defer tmp_path.cleanup();
    const file_path = "size-check.db";
    try tmp_path.dir.writeFile(io, .{ .sub_path = file_path, .data = "12345" });
    const absolute = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/{s}", .{ &tmp_path.sub_path, file_path });
    defer allocator.free(absolute);

    db_notice_path = absolute;
    db_notice = "{\"ok\":true,\"info\":\"db/scratch.db\",\"size\":1}";
    const page = try withHotReloadClientAlloc(io, allocator, markup, 1, null, "");
    defer allocator.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "\"size\":5") != null);

    // The toolbar renders the size row from the same field, under a
    // Database row naming the file / server.
    try std.testing.expect(std.mem.indexOf(u8, page, "row('Database', String(database.info") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "row('File size', fmtBytes(database.size))") != null);
}

test "the database notice is injected only when the project configures one" {
    const allocator = std.testing.allocator;
    const markup = "<html><head></head><body></body></html>";

    const saved = db_notice;
    defer db_notice = saved;

    // No DB_* setting: the client carries no database data at all.
    db_notice = "";
    const quiet = try withHotReloadClientAlloc(std.testing.io, allocator, markup, 1, null, "");
    defer allocator.free(quiet);
    try std.testing.expect(std.mem.indexOf(u8, quiet, "<script>window.__norsaDb = ") == null);

    // Configured: the notice rides ahead of the client, in the head.
    db_notice = "{\"ok\":false,\"error\":\"ConnectionRefused\"}";
    const loud = try withHotReloadClientAlloc(std.testing.io, allocator, markup, 1, null, "");
    defer allocator.free(loud);
    const notice = std.mem.indexOf(u8, loud, "<script>window.__norsaDb = {") orelse return error.TestUnexpectedResult;
    const head_end = std.mem.indexOf(u8, loud, "</head>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(notice < head_end);
    try std.testing.expect(std.mem.indexOf(u8, loud, "\"ok\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, loud, "norsa-db-notice") != null);
}

test "the dev toolbar carries the request it answered" {
    const allocator = std.testing.allocator;
    const component_path = try allocator.dupe(u8, "src/components/Callout.nsn");
    defer allocator.free(component_path);
    const route_url = try allocator.dupe(u8, "/products/[slug]");
    defer allocator.free(route_url);
    const route_file = try allocator.dupe(u8, "src/pages/products/[slug]/page.nsn");
    defer allocator.free(route_file);
    const seg_name = try allocator.dupe(u8, "Routing");
    defer allocator.free(seg_name);
    const seg_component = try allocator.dupe(u8, "Timer");
    defer allocator.free(seg_component);
    const info = try debugInfoAlloc(
        allocator,
        "GET",
        "/docs?x=</script>",
        200,
        "src/pages/docs/page.nsn",
        &.{"src/pages/layout.nsn"},
        &.{.{ .path = component_path, .count = 2 }},
        &.{.{ .name = seg_name, .component = seg_component, .start_ms = 0, .dur_ms = 1.25 }},
        &.{.{ .url = route_url, .file = route_file, .dynamic = true, .protected = false }},
        12,
        345,
        false,
    );
    defer allocator.free(info);

    // Values that could end the script tag are escaped before they reach it.
    try std.testing.expect(std.mem.indexOf(u8, info, "</script") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, info, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("GET", parsed.value.object.get("method").?.string);
    try std.testing.expectEqualStrings("/docs?x=</script>", parsed.value.object.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 200), parsed.value.object.get("status").?.integer);
    try std.testing.expectEqual(@as(i64, 12), parsed.value.object.get("renderMs").?.integer);
    try std.testing.expectEqual(@as(i64, 345), parsed.value.object.get("bytes").?.integer);
    try std.testing.expectEqualStrings("src/pages/docs/page.nsn", parsed.value.object.get("route").?.string);
    try std.testing.expectEqual(false, parsed.value.object.get("failed").?.bool);

    // Layouts, components and every route travel with the request, so the
    // toolbar can show what the render read without asking the server again.
    const layouts = parsed.value.object.get("layouts").?.array;
    try std.testing.expectEqual(@as(usize, 1), layouts.items.len);
    try std.testing.expectEqualStrings("src/pages/layout.nsn", layouts.items[0].string);
    const components = parsed.value.object.get("components").?.array;
    try std.testing.expectEqual(@as(usize, 1), components.items.len);
    try std.testing.expectEqualStrings("src/components/Callout.nsn", components.items[0].object.get("path").?.string);
    try std.testing.expectEqual(@as(i64, 2), components.items[0].object.get("count").?.integer);
    // Render phases travel too, so the Timers tab can draw its waterfall
    // without asking the server for anything.
    const segments = parsed.value.object.get("segments").?.array;
    try std.testing.expectEqual(@as(usize, 1), segments.items.len);
    try std.testing.expectEqualStrings("Routing", segments.items[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("Timer", segments.items[0].object.get("component").?.string);
    try std.testing.expectEqual(@as(f64, 0), segments.items[0].object.get("start").?.float);
    try std.testing.expectEqual(@as(f64, 1.25), segments.items[0].object.get("dur").?.float);
    const routes = parsed.value.object.get("routes").?.array;
    try std.testing.expectEqual(@as(usize, 1), routes.items.len);
    try std.testing.expectEqualStrings("/products/[slug]", routes.items[0].object.get("url").?.string);
    try std.testing.expectEqualStrings("src/pages/products/[slug]/page.nsn", routes.items[0].object.get("file").?.string);
    try std.testing.expectEqual(true, routes.items[0].object.get("dynamic").?.bool);
    try std.testing.expectEqual(false, routes.items[0].object.get("protected").?.bool);

    // The toolbar reads this object from the head of the document, ahead of
    // the client that renders it.
    const markup = "<html><head></head><body></body></html>";
    const document = try withHotReloadClientAlloc(std.testing.io, allocator, markup, 1, null, info);
    defer allocator.free(document);
    const data = std.mem.indexOf(u8, document, "window.__norsaDebug = {") orelse return error.TestUnexpectedResult;
    const bar = std.mem.indexOf(u8, document, "data-norsa-runtime=\"debug\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(data < bar);
}

test "the runtime overlay reads the source map and joins lines for real" {
    // The client is a Zig multiline string, so escapes pass through as they
    // are written: a doubled backslash would show a literal \n in the overlay
    // instead of starting a new line.
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "\\\\n") == null);

    // The overlay turns the line a browser reports back into file, line and
    // word through the map the server renders beside the script.
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "norsa-srcmap") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "__norsaSrcMap") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "describe(") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "> eval") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "^ ' + hit.word") != null);

    // A failure can be blamed on a frame in the evaluated page script or on one
    // in the served document (the runtime, an async continuation); both are
    // read from the stack, in order, so a runtime frame falls through to the
    // page line that called it.
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "stackPositions(") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "documentFrame(") != null);
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "const reportError = (reason)") != null);

    // The document line is resolved against the real script tag: the client
    // quotes that very pattern, so the search has to skip its own source.
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "lastIndexOf('<script>(function") != null);
    // The word named in the message is preferred over the statement column
    // V8 reports, so `oen is not defined` underlines `oen`.
    try std.testing.expect(std.mem.indexOf(u8, hot_reload_client, "is not defined") != null);
}

test "default command shows welcome" {
    try std.testing.expect(cliMode(&[_][]const u8{"ns"}) == .welcome);
}

test "upgrade command and its help are their own modes" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "upgrade" }) == .upgrade);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "upgrade", "--help" }) == .upgrade_help);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "upgrade", "-h" }) == .upgrade_help);
}

test "version comparison orders releases" {
    try std.testing.expectEqual(@as(i8, -1), compareVersions("0.0.5", "0.0.6"));
    try std.testing.expectEqual(@as(i8, 1), compareVersions("0.0.6", "0.0.5"));
    try std.testing.expectEqual(@as(i8, 0), compareVersions("0.0.5", "0.0.5"));
    try std.testing.expectEqual(@as(i8, -1), compareVersions("0.0.9", "0.0.10"));
    try std.testing.expectEqual(@as(i8, -1), compareVersions("0.9", "1.0.0"));
    try std.testing.expectEqual(@as(i8, 0), compareVersions("0.0.6-beta", "0.0.6"));
    try std.testing.expectEqualStrings("0.0.6", trimVersion(" v0.0.6\n"));
}

test "dev command enables server" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "dev" }) == .dev);
}

test "ns dev startup skips auth schema when no database is configured" {
    // With no database configured the dev server must not try to reach the
    // default Postgres connection. Before the fix this call attempted a
    // connection and failed when no Postgres was running.
    ensureDevAuthSchema(std.testing.io, std.testing.allocator, false);
}

test "dev help is scoped to the dev command" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "dev", "--help" }) == .dev_help);
}

test "serve host and port accept long and equals forms" {
    const both = try parseServeArgs(&.{ "--host", "0.0.0.0", "--port", "3000" });
    try std.testing.expectEqual(@as(?u16, 3000), both.port);
    try std.testing.expectEqualStrings("0.0.0.0", both.host.?);

    const equals = try parseServeArgs(&.{ "--host=::", "-p", "8081" });
    try std.testing.expectEqual(@as(?u16, 8081), equals.port);
    try std.testing.expectEqualStrings("::", equals.host.?);

    const none = try parseServeArgs(&.{});
    try std.testing.expectEqual(@as(?u16, null), none.port);
    try std.testing.expect(none.host == null);
    try std.testing.expect(!none.static_site);

    const static = try parseServeArgs(&.{"--static"});
    try std.testing.expect(static.static_site);
}

test "serve rejects malformed host options" {
    try std.testing.expectError(error.MissingHost, parseServeArgs(&.{"--host"}));
    try std.testing.expectError(error.MissingHost, parseServeArgs(&.{"--host="}));
    try std.testing.expectError(error.MissingHost, parseServeArgs(&.{ "--host", "  " }));
    try std.testing.expectError(error.DuplicateHostOption, parseServeArgs(&.{ "--host", "0.0.0.0", "--host=::" }));
    try std.testing.expectError(error.UnknownServeOption, parseServeArgs(&.{"--quiet"}));
}

test "db:studio command and help are recognized" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "db:studio" }) == .db_studio);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "db:studio", "--help" }) == .db_studio_help);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "db:studio", "-h" }) == .db_studio_help);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "db:studio", "--port", "4984" }) == .db_studio);
}

test "init command and help are recognized" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "build" }) == .build);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "build", "--help" }) == .build_help);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "serve" }) == .serve);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "serve", "--help" }) == .serve_help);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "init" }) == .init);
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "init", "--help" }) == .init_help);
}

test "app names fold into file names" {
    const cases = [_]struct { raw: []const u8, want: []const u8 }{
        .{ .raw = "my app", .want = "my-app" },
        .{ .raw = "Wildcat News!", .want = "Wildcat-News" },
        .{ .raw = "app_v2", .want = "app_v2" },
        .{ .raw = "../evil", .want = "evil" },
        .{ .raw = "  ", .want = "norsa-server" },
    };
    for (cases) |case| {
        const got = try fileSafeNameAlloc(std.testing.allocator, case.raw);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "init gitignore hides secrets, local data and the standalone server" {
    // Guard the generated .gitignore: .env, the SQLite database and its
    // backups, uploads, and the standalone binary are all local artifacts.
    const required = [_][]const u8{ ".env", "db/", "backups/", "storage/", "norsa-server" };
    var lines = std.mem.splitScalar(u8, init_gitignore, '\n');
    for (required) |entry| {
        var found = false;
        lines.reset();
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, entry)) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
}

test "init help lists every subcommand" {
    // Guard the init help against dropping a subcommand that exists.
    const required = [_][]const u8{ "  db ", "  auth ", "  data ", "  admin ", "  mail " };
    for (required) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, init_help_subcommands, entry) != null);
    }
}

test "help command shows help" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "--help" }) == .help);
}

test "init db flags are read in both forms" {
    const both = try parseInitDbArgs(&.{ "--engine", "postgres", "--database", "shop", "--force" });
    try std.testing.expectEqual(@as(?db.Engine, .postgres), both.engine);
    try std.testing.expectEqualStrings("shop", both.database.?);
    try std.testing.expect(both.force);

    const equals = try parseInitDbArgs(&.{"--engine=sqlite"});
    try std.testing.expectEqual(@as(?db.Engine, .sqlite), equals.engine);
    try std.testing.expect(equals.database == null);
    try std.testing.expect(!equals.force);

    const help = try parseInitDbArgs(&.{"--help"});
    try std.testing.expect(help.help);

    const none = try parseInitDbArgs(&.{});
    try std.testing.expectEqual(@as(?db.Engine, null), none.engine);
    try std.testing.expect(none.database == null);
}

test "init db rejects unknown flags and engines" {
    try std.testing.expectError(error.MissingEngine, parseInitDbArgs(&.{"--engine"}));
    try std.testing.expectError(error.MissingDatabase, parseInitDbArgs(&.{"--database"}));
    try std.testing.expectError(error.UnknownEngine, parseInitDbArgs(&.{ "--engine", "mysql" }));
    try std.testing.expectError(error.UnknownOption, parseInitDbArgs(&.{"--quiet"}));
}

test "parseEngine accepts the spellings people reach for" {
    try std.testing.expectEqual(db.Engine.sqlite, parseEngine("sqlite").?);
    try std.testing.expectEqual(db.Engine.sqlite, parseEngine("SQLite3").?);
    try std.testing.expectEqual(db.Engine.sqlite, parseEngine(" \"sqlite\" ").?);
    try std.testing.expectEqual(db.Engine.postgres, parseEngine("PostgreSQL").?);
    try std.testing.expectEqual(db.Engine.postgres, parseEngine("postgres").?);
    try std.testing.expect(parseEngine("mysql") == null);
    try std.testing.expect(parseEngine("") == null);
}

test "an active env line is updated where it stands" {
    const allocator = std.testing.allocator;

    const engine = try setEnvValue(allocator, "PORT=6677\nDB_ENGINE=postgres\nDB_DATABASE=myapp\n", "DB_ENGINE", "sqlite");
    defer allocator.free(engine);
    try std.testing.expectEqualStrings("PORT=6677\nDB_ENGINE=sqlite\nDB_DATABASE=myapp\n", engine);

    const database = try setEnvValue(allocator, engine, "DB_DATABASE", "shop.db");
    defer allocator.free(database);
    try std.testing.expectEqualStrings("PORT=6677\nDB_ENGINE=sqlite\nDB_DATABASE=shop.db\n", database);
}

test "the data page warning and the enabling path share one rule" {
    // Startup says it only when the page is there and its queries are refused.
    try std.testing.expect(dataPageNeedsWarning(true, false));
    try std.testing.expect(!dataPageNeedsWarning(true, true));
    try std.testing.expect(!dataPageNeedsWarning(false, false));
    try std.testing.expect(!dataPageNeedsWarning(false, true));

    // Scaffolding writes the line only when nothing answered the question; an
    // answer from the environment or `.env` is never overwritten.
    try std.testing.expectEqual(AnonymousQueryAction.none, anonymousQueryAction(true, false, false));
    try std.testing.expectEqual(AnonymousQueryAction.warn, anonymousQueryAction(false, true, false));
    try std.testing.expectEqual(AnonymousQueryAction.warn, anonymousQueryAction(false, false, true));
    try std.testing.expectEqual(AnonymousQueryAction.enable, anonymousQueryAction(false, false, false));

    // Both notices print the same text, which names the page and the fix.
    try std.testing.expect(std.mem.indexOf(u8, anonymous_query_warning, "/data") != null);
    try std.testing.expect(std.mem.indexOf(u8, anonymous_query_warning, "QUERY_ALLOW_ANONYMOUS=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, anonymous_query_warning, "401 sign in required") != null);
}

test "the commented example whose value matches is the one switched on" {
    const allocator = std.testing.allocator;
    const before =
        \\# SQLite: a file, no server.
        \\# DB_ENGINE=sqlite
        \\# DB_DATABASE=db/app.db
        \\
        \\# PostgreSQL.
        \\# DB_ENGINE=postgres
        \\# DB_DATABASE=myapp
        \\
        \\PORT=6677
        \\
    ;

    const engine = try setEnvValue(allocator, before, "DB_ENGINE", "postgres");
    defer allocator.free(engine);
    // The PostgreSQL example is now live and the SQLite one is left as it was,
    // so the file still reads as one coherent choice.
    try std.testing.expectEqualStrings(
        \\# SQLite: a file, no server.
        \\# DB_ENGINE=sqlite
        \\# DB_DATABASE=db/app.db
        \\
        \\# PostgreSQL.
        \\DB_ENGINE=postgres
        \\# DB_DATABASE=myapp
        \\
        \\PORT=6677
        \\
    , engine);
    try std.testing.expect(activeEnvLine(engine, "DB_ENGINE"));

    // A name no example mentions has no block of its own, so it is written
    // beside the live engine instead of under a heading that would describe it
    // wrongly — or stranded at the bottom of the file.
    const database = try setEnvValue(allocator, engine, "DB_DATABASE", "shop");
    defer allocator.free(database);
    try std.testing.expectEqualStrings(
        \\# SQLite: a file, no server.
        \\# DB_ENGINE=sqlite
        \\# DB_DATABASE=db/app.db
        \\
        \\# PostgreSQL.
        \\DB_ENGINE=postgres
        \\DB_DATABASE=shop
        \\# DB_DATABASE=myapp
        \\
        \\PORT=6677
        \\
    , database);
}

test "a key no line mentions is appended, and comments are not settings" {
    const allocator = std.testing.allocator;

    const appended = try setEnvValue(allocator, "# Norsa environment.\n", "DB_DATABASE", "db/app.db");
    defer allocator.free(appended);
    try std.testing.expectEqualStrings("# Norsa environment.\nDB_DATABASE=db/app.db\n", appended);

    const without_trailing_newline = try setEnvValue(allocator, "PORT=6677", "DB_ENGINE", "sqlite");
    defer allocator.free(without_trailing_newline);
    try std.testing.expectEqualStrings("PORT=6677\nDB_ENGINE=sqlite\n", without_trailing_newline);

    // A comment mentioning a value is still a comment: it never counts as the
    // setting being on.
    const commented = "# DB_ENGINE=postgres\nPORT=6677\n";
    try std.testing.expect(!activeEnvLine(commented, "DB_ENGINE"));
    try std.testing.expect(activeEnvLine(commented, "PORT"));
}

test "version command is recognized" {
    try std.testing.expect(cliMode(&[_][]const u8{ "ns", "version" }) == .version);
}

test "only explicit on-values enable the proxy header" {
    try std.testing.expect(truthySetting("1"));
    try std.testing.expect(truthySetting("true"));
    try std.testing.expect(truthySetting(" YES "));
    try std.testing.expect(truthySetting("On"));
    try std.testing.expect(!truthySetting("0"));
    try std.testing.expect(!truthySetting("false"));
    try std.testing.expect(!truthySetting(""));
    try std.testing.expect(!truthySetting("https"));
}

test "parse port accepts default values" {
    try std.testing.expect(try parsePort("6677") == 6677);
    try std.testing.expect(try parsePort("3000") == 3000);
}

test "parse port rejects invalid values" {
    try std.testing.expectError(error.InvalidPort, parsePort("0"));
    try std.testing.expectError(error.InvalidPort, parsePort("abc"));
}

test "dev port option accepts long, short and equals forms" {
    try std.testing.expectEqual(@as(?u16, 3000), try parseDevPortArgs(&.{ "--port", "3000" }));
    try std.testing.expectEqual(@as(?u16, 4000), try parseDevPortArgs(&.{ "-p", "4000" }));
    try std.testing.expectEqual(@as(?u16, 5000), try parseDevPortArgs(&.{"--port=5000"}));
    try std.testing.expectEqual(@as(?u16, null), try parseDevPortArgs(&.{}));
}

test "dev port option rejects missing, duplicate and unknown arguments" {
    try std.testing.expectError(error.MissingPort, parseDevPortArgs(&.{"--port"}));
    try std.testing.expectError(error.DuplicatePortOption, parseDevPortArgs(&.{ "--port", "3000", "-p", "4000" }));
    try std.testing.expectError(error.UnknownDevOption, parseDevPortArgs(&.{"--host"}));
    const dev_defaults = try parseDevArgs(&.{});
    try std.testing.expectEqual(@as(?u16, null), dev_defaults.port);
    try std.testing.expectEqual(@as(?[]const u8, null), dev_defaults.host);
    const dev_network = try parseDevArgs(&.{ "--port", "2000", "--host", "0.0.0.0" });
    try std.testing.expectEqual(@as(?u16, 2000), dev_network.port);
    try std.testing.expectEqualStrings("0.0.0.0", dev_network.host.?);
    try std.testing.expectEqualStrings("::", (try parseDevArgs(&.{"--host=::"})).host.?);
    try std.testing.expectError(error.DuplicateHostOption, parseDevArgs(&.{ "--host", "127.0.0.1", "--host", "0.0.0.0" }));
    try std.testing.expectError(error.MissingHost, parseDevArgs(&.{"--host"}));
    try std.testing.expectError(error.InvalidPort, parseDevPortArgs(&.{ "--port", "0" }));
}

/// Sends one `GET` for `target` and reads the complete response back.
///
/// Responses carry a `content-length`, so the head says exactly where the
/// message ends and the socket is ready for the next request.
fn testExchange(stream: std.Io.net.Stream, io: std.Io, target: []const u8, buffer: []u8) ![]const u8 {
    var head: [512]u8 = undefined;
    var writer_impl = stream.writer(io, &head);
    try writer_impl.interface.print("GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n", .{target});
    try writer_impl.interface.flush();
    return testReadResponse(stream, io, buffer);
}

/// Sends one `POST` with a JSON body and reads the complete response back.
fn testPostExchange(
    stream: std.Io.net.Stream,
    io: std.Io,
    target: []const u8,
    body: []const u8,
    buffer: []u8,
) ![]const u8 {
    var head: [512]u8 = undefined;
    var writer_impl = stream.writer(io, &head);
    try writer_impl.interface.print(
        "POST {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ target, body.len, body },
    );
    try writer_impl.interface.flush();
    return testReadResponse(stream, io, buffer);
}

/// Reads one response whose `content-length` marks its end.
fn testReadResponse(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) ![]const u8 {
    var total: usize = 0;
    var response_end: ?usize = null;
    while (true) {
        if (response_end) |end| {
            if (total >= end) return buffer[0..total];
        } else if (std.mem.indexOf(u8, buffer[0..total], "\r\n\r\n")) |header_end| {
            const content_length = testContentLength(buffer[0..header_end]) orelse return error.HttpHeadersInvalid;
            response_end = header_end + 4 + content_length;
            continue;
        }
        const message = try stream.socket.receive(io, buffer[total..]);
        if (message.data.len == 0) return error.EndOfStream;
        total += message.data.len;
    }
}

fn testContentLength(head: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, head, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " "), "content-length")) continue;
        return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch return null;
    }
    return null;
}

/// Binds a free loopback port, returning the listener and the address to dial.
const TestEndpoint = struct {
    listener: std.Io.net.Server,
    bound: std.Io.net.IpAddress,
};

fn testListener(io: std.Io) !TestEndpoint {
    const requested = std.Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    const listener = try requested.listen(io, .{ .reuse_address = true });
    const port = switch (listener.socket.address) {
        .ip4 => |a| a.port,
        .ip6 => unreachable,
    };
    return .{
        .listener = listener,
        .bound = std.Io.net.IpAddress.parseIp4("127.0.0.1", port) catch unreachable,
    };
}

/// Accepts the one connection the test dials and serves it to the end.
fn serveOneConnection(io: std.Io, listener: *std.Io.net.Server) void {
    const stream = listener.accept(io) catch |err| {
        std.debug.print("\x1b[31mconnection error: {}\x1b[0m\n", .{err});
        return;
    };
    var ctx = DevServeCtx{ .io = io };
    const job = std.heap.page_allocator.create(DevConnJob) catch {
        stream.close(io);
        return;
    };
    job.* = .{ .stream = stream };
    while (serveDevStep(&ctx, job) == .again) {}
}

test "one connection answers repeated requests" {
    const io = std.testing.io;
    var endpoint = try testListener(io);

    var client: ?std.Io.net.Stream = null;
    var server_thread: ?std.Thread = null;
    // One unwind path so every failure leaves the connection closed before the
    // thread serving it is joined, and the listener closed last.
    defer {
        if (client) |stream| stream.close(io);
        if (server_thread) |thread| thread.join();
        endpoint.listener.deinit(io);
    }

    // Dialled before the accept thread exists, so a failure here cannot leave
    // an accept blocked forever; the connection just waits in the backlog.
    client = try endpoint.bound.connect(io, .{ .mode = .stream });
    server_thread = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });

    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);

    const first = try testExchange(client.?, io, "/?__norsa_reload=1", buffer);
    try std.testing.expect(std.mem.indexOf(u8, first, "\r\n\r\n") != null);

    // The connection is still usable: the server loops for another head
    // instead of closing after one response while advertising keep-alive.
    const second = try testExchange(client.?, io, "/", buffer);
    try std.testing.expect(std.mem.indexOf(u8, second, "\r\n\r\n") != null);
}

test "the query endpoint requires a session" {
    const io = std.testing.io;
    var endpoint = try testListener(io);

    var client: ?std.Io.net.Stream = null;
    var server_thread: ?std.Thread = null;
    defer {
        if (client) |stream| stream.close(io);
        if (server_thread) |thread| thread.join();
        endpoint.listener.deinit(io);
    }

    client = try endpoint.bound.connect(io, .{ .mode = .stream });
    server_thread = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });

    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);

    // A valid CSRF token is supplied, but no session: the request is refused
    // before any SQL is considered, so this holds whether or not a database
    // is reachable.
    var head: [512]u8 = undefined;
    var writer_impl = client.?.writer(io, &head);
    try writer_impl.interface.print(
        "POST /_norsa/query HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nCookie: norsa_csrf=csrftoken\r\nX-CSRF-Token: csrftoken\r\nContent-Length: {d}\r\n\r\n{s}",
        .{ "{\"sql\":\"SELECT 1\"}".len, "{\"sql\":\"SELECT 1\"}" },
    );
    try writer_impl.interface.flush();
    const response = try testReadResponse(client.?, io, buffer);
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 401"));
    try std.testing.expect(std.mem.indexOf(u8, response, "sign in required") != null);
}

test "an idle connection does not hold up another" {
    const io = std.testing.io;
    var endpoint = try testListener(io);

    var idle_client: ?std.Io.net.Stream = null;
    var busy_client: ?std.Io.net.Stream = null;
    var idle_thread: ?std.Thread = null;
    var busy_thread: ?std.Thread = null;
    defer {
        // Every socket closes before the thread serving it is joined, and the
        // listener goes last so no accept can outlive it.
        if (idle_client) |stream| stream.close(io);
        if (busy_client) |stream| stream.close(io);
        if (busy_thread) |thread| thread.join();
        if (idle_thread) |thread| thread.join();
        endpoint.listener.deinit(io);
    }

    // Both connections are dialled before any accept thread exists, so a later
    // failure cannot leave one blocked forever. The idle one never sends a
    // byte, exactly like the speculative connections a browser opens and then
    // leaves parked.
    idle_client = try endpoint.bound.connect(io, .{ .mode = .stream });
    busy_client = try endpoint.bound.connect(io, .{ .mode = .stream });
    idle_thread = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });
    busy_thread = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });

    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);

    // Served while the other connection is parked in `receiveHead`.
    const response = try testExchange(busy_client.?, io, "/", buffer);
    try std.testing.expect(std.mem.indexOf(u8, response, "\r\n\r\n") != null);
}

/// Reads exactly `dest.len` bytes of a raw test socket.
fn testReadExact(stream: std.Io.net.Stream, io: std.Io, dest: []u8) !void {
    var filled: usize = 0;
    while (filled < dest.len) {
        const message = try stream.socket.receive(io, dest[filled..]);
        if (message.data.len == 0) return error.EndOfStream;
        filled += message.data.len;
    }
}

/// Sends a WebSocket handshake for `target` (plus any `extra` header lines)
/// and expects the 101 head back.
fn testWsHandshake(stream: std.Io.net.Stream, io: std.Io, target: []const u8, extra: []const u8, buffer: []u8) !void {
    var head: [512]u8 = undefined;
    var writer_impl = stream.writer(io, &head);
    try writer_impl.interface.print(
        "GET {s} HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n{s}\r\n",
        .{ target, extra },
    );
    try writer_impl.interface.flush();
    var total: usize = 0;
    while (std.mem.indexOf(u8, buffer[0..total], "\r\n\r\n") == null) {
        try testReadExact(stream, io, buffer[total .. total + 1]);
        total += 1;
    }
    try std.testing.expect(std.mem.startsWith(u8, buffer[0..total], "HTTP/1.1 101"));
    try std.testing.expect(std.mem.indexOf(u8, buffer[0..total], "sec-websocket-accept:") != null);
}

/// Sends one masked text frame, the way a browser client must.
fn testWsSendText(stream: std.Io.net.Stream, io: std.Io, payload: []const u8) !void {
    std.debug.assert(payload.len < 126);
    const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
    var frame: [64]u8 = undefined;
    var n: usize = 0;
    frame[n] = 0x81; // FIN + text
    n += 1;
    frame[n] = 0x80 | @as(u8, @intCast(payload.len)); // masked, short length
    n += 1;
    @memcpy(frame[n..][0..4], &mask);
    n += 4;
    for (payload, 0..) |byte, i| {
        frame[n + i] = byte ^ mask[i % 4];
    }
    n += payload.len;
    var head: [512]u8 = undefined;
    var writer_impl = stream.writer(io, &head);
    try writer_impl.interface.writeAll(frame[0..n]);
    try writer_impl.interface.flush();
}

/// Reads one unmasked short text frame and returns its payload length.
fn testWsReadText(stream: std.Io.net.Stream, io: std.Io, dest: []u8) !usize {
    var header: [2]u8 = undefined;
    try testReadExact(stream, io, &header);
    try std.testing.expectEqual(@as(u8, 0x81), header[0]); // FIN + text
    try std.testing.expectEqual(@as(u8, 0), header[1] & 0x80); // server frames are unmasked
    const len: usize = header[1];
    try std.testing.expect(len < 126);
    try testReadExact(stream, io, dest[0..len]);
    return len;
}

test "websocket rooms broadcast to everyone in the room" {
    const io = std.testing.io;
    var endpoint = try testListener(io);

    var client_a: ?std.Io.net.Stream = null;
    var client_b: ?std.Io.net.Stream = null;
    var thread_a: ?std.Thread = null;
    var thread_b: ?std.Thread = null;
    defer {
        if (client_a) |stream| stream.close(io);
        if (client_b) |stream| stream.close(io);
        if (thread_a) |thread| thread.join();
        if (thread_b) |thread| thread.join();
        endpoint.listener.deinit(io);
    }

    // Both connections are dialled before any accept thread exists, so a
    // failure cannot leave a server thread blocked in `accept`.
    client_a = try endpoint.bound.connect(io, .{ .mode = .stream });
    client_b = try endpoint.bound.connect(io, .{ .mode = .stream });
    thread_a = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });
    thread_b = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });

    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);

    try testWsHandshake(client_a.?, io, "/_norsa/ws/chat/lobby", "", buffer);
    try testWsHandshake(client_b.?, io, "/_norsa/ws/chat/lobby", "", buffer);

    try testWsSendText(client_a.?, io, "hello room");

    var dest: [64]u8 = undefined;
    const received_b = try testWsReadText(client_b.?, io, &dest);
    try std.testing.expectEqualStrings("hello room", dest[0..received_b]);

    // The sender hears its own message too: a page renders everything it
    // shows through the one callback, its own sends included.
    const received_a = try testWsReadText(client_a.?, io, &dest);
    try std.testing.expectEqualStrings("hello room", dest[0..received_a]);
}

test "a cross-origin websocket handshake is refused" {
    const io = std.testing.io;
    var endpoint = try testListener(io);

    var client: ?std.Io.net.Stream = null;
    var server_thread: ?std.Thread = null;
    defer {
        if (client) |stream| stream.close(io);
        if (server_thread) |thread| thread.join();
        endpoint.listener.deinit(io);
    }

    client = try endpoint.bound.connect(io, .{ .mode = .stream });
    server_thread = try std.Thread.spawn(.{}, serveOneConnection, .{ io, &endpoint.listener });

    const buffer = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(buffer);

    // The Origin names another site, so the handshake is refused before the
    // upgrade: no socket, however valid the key.
    var head: [512]u8 = undefined;
    var writer_impl = client.?.writer(io, &head);
    try writer_impl.interface.print(
        "GET /_norsa/ws/chat/lobby HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: http://evil.example\r\n\r\n",
        .{},
    );
    try writer_impl.interface.flush();

    var total: usize = 0;
    while (std.mem.indexOf(u8, buffer[0..total], "\r\n\r\n") == null) {
        try testReadExact(client.?, io, buffer[total .. total + 1]);
        total += 1;
    }
    try std.testing.expect(std.mem.startsWith(u8, buffer[0..total], "HTTP/1.1 403"));
}
