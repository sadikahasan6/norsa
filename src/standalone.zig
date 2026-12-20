//! Minimal production-only server written by `ns build --binary`.
//!
//! This root has no CLI, no dev server, and no template toolchain: it loads the
//! already-built `dist/` bundle and answers it from memory. It is compiled by
//! the framework itself, embedded in `ns`, and copied out by `ns build
//! --binary`, so a project never needs the Zig toolchain to produce or run its
//! standalone server.
//!
//! It reads the project's `.env` the same way `ns serve` does (an exported
//! variable wins), so a copied binary reuses the database and query settings
//! instead of starting with the framework defaults.

const std = @import("std");
const db = @import("db.zig");
const auth = @import("auth.zig");
const mail = @import("mail.zig");
const storage = @import("storage.zig");
const middleware = @import("middleware.zig");
const telemetry = @import("telemetry.zig");
const port_owner = @import("port.zig");
const production = @import("production.zig");
const api = @import("api.zig");

fn valueAfter(args: []const []const u8, index: *usize, flag: []const u8) ?[]const u8 {
    const name = args[index.*];
    if (std.mem.eql(u8, name, flag)) {
        if (index.* + 1 >= args.len) return null;
        index.* += 1;
        return args[index.*];
    }
    if (std.mem.startsWith(u8, name, flag) and name.len > flag.len and name[flag.len] == '=') {
        return name[flag.len + 1 ..];
    }
    return null;
}

/// `true` for the usual ways of writing "on" (`1`, `true`, `yes`, `on`).
fn truthy(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n\"'");
    const on = [_][]const u8{ "1", "true", "yes", "on" };
    for (on) |spelling| {
        if (std.ascii.eqlIgnoreCase(trimmed, spelling)) return true;
    }
    return false;
}

fn parsePort(value: []const u8) ?u16 {
    const parsed = std.fmt.parseInt(u16, std.mem.trim(u8, value, " \t\r"), 10) catch return null;
    if (parsed == 0) return null;
    return parsed;
}

fn parseSslMode(value: []const u8) db.SslMode {
    if (std.ascii.eqlIgnoreCase(value, "disable")) return .disable;
    if (std.ascii.eqlIgnoreCase(value, "verify-full")) return .verify_full;
    return .require;
}

fn looksLikeSqliteFile(value: []const u8) bool {
    const suffixes = [_][]const u8{ ".db", ".sqlite", ".sqlite3" };
    for (suffixes) |suffix| {
        if (std.ascii.endsWithIgnoreCase(value, suffix)) return true;
    }
    return false;
}

/// The project's value for `key`: an exported variable first, then `.env` in
/// the working directory. The returned slice lives for the whole process.
fn projectValue(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    if (init.environ_map.get(key)) |raw| {
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len > 0) return value;
    }
    const cwd = std.Io.Dir.cwd();
    const contents = cwd.readFileAlloc(io, ".env", allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(contents);

    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..equals], " \t");
        if (!std.mem.eql(u8, name, key)) continue;
        const value = std.mem.trim(u8, trimmed[equals + 1 ..], " \t\r\"'");
        if (value.len == 0) return null;
        return try allocator.dupe(u8, value);
    }
    return null;
}

/// Points the process at the project's database, the same way `ns serve` does.
/// With no `DB_*` setting at all the server keeps the framework defaults.
fn applyDatabase(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) !void {
    const engine_value = (try projectValue(init, io, allocator, "DB_ENGINE")) orelse
        try projectValue(init, io, allocator, "DB_CONNECTION");
    const host = try projectValue(init, io, allocator, "DB_HOST");
    const port_value = try projectValue(init, io, allocator, "DB_PORT");
    const database = try projectValue(init, io, allocator, "DB_DATABASE");
    const user = try projectValue(init, io, allocator, "DB_USERNAME");
    const password = try projectValue(init, io, allocator, "DB_PASSWORD");
    if (engine_value == null and host == null and port_value == null and database == null and user == null and password == null) return;

    const sqlite = if (engine_value) |value|
        std.ascii.eqlIgnoreCase(value, "sqlite") or std.ascii.eqlIgnoreCase(value, "sqlite3")
    else if (database) |value|
        looksLikeSqliteFile(value)
    else
        false;

    if (sqlite) {
        if (try projectValue(init, io, allocator, "NORSA_SQLITE_TIMING")) |timing| {
            db.setSqliteTimingEnabled(!(timing.len == 1 and timing[0] == '0'));
        }
        try db.initSqlite(io, database orelse "db/app.db", true);
        auth.ensureSchema(io, allocator) catch |err| std.debug.print("auth schema: {}\n", .{err});
        return;
    }

    const port = if (port_value) |value| (parsePort(value) orelse 5432) else 5432;
    if (try projectValue(init, io, allocator, "DB_POOL")) |pool_value| {
        db.setPoolMax(io, std.math.clamp(std.fmt.parseInt(usize, pool_value, 10) catch 8, 1, 64));
    }
    try db.initAddress(
        host orelse "127.0.0.1",
        port,
        database orelse "myapp",
        user orelse "postgres",
        password orelse "",
        if (try projectValue(init, io, allocator, "DB_SSLMODE")) |value| parseSslMode(value) else .require,
        try projectValue(init, io, allocator, "DB_SSLROOTCERT"),
    );
    auth.ensureSchema(io, allocator) catch |err| std.debug.print("auth schema: {}\n", .{err});
}

fn getValue(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator, key: []const u8) ?[]const u8 {
    return projectValue(init, io, allocator, key) catch null;
}

/// MAIL_* settings, SITE_URL, and the `mail(...)` allowlist, same as `ns serve`.
fn setupMail(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const host = getValue(init, io, allocator, "MAIL_HOST");
    const port = getValue(init, io, allocator, "MAIL_PORT");
    const encryption_value = getValue(init, io, allocator, "MAIL_ENCRYPTION");
    const username = getValue(init, io, allocator, "MAIL_USERNAME");
    const password = getValue(init, io, allocator, "MAIL_PASSWORD");
    const from = getValue(init, io, allocator, "MAIL_FROM");
    const insecure_value = getValue(init, io, allocator, "MAIL_INSECURE");
    if (host != null or port != null or encryption_value != null or username != null or
        password != null or from != null or insecure_value != null)
    {
        const encryption = if (encryption_value) |text| mail.parseEncryption(text) else .none;
        mail.configure(.{
            .host = host orelse "127.0.0.1",
            .port = if (port) |text| (parsePort(text) orelse mail.defaultPort(encryption)) else mail.defaultPort(encryption),
            .encryption = encryption,
            .username = username,
            .password = password,
            .from = from orelse "Norsa <norsa@localhost>",
            .insecure = if (insecure_value) |text| std.mem.eql(u8, text, "1") or std.ascii.eqlIgnoreCase(text, "true") else false,
        });
    }
    auth.site_url = getValue(init, io, allocator, "SITE_URL");
    mail.loadProjectStatements(io, allocator) catch |err| std.debug.print("mail allowlist: {}\n", .{err});
}

/// STORAGE_* (and S3_* when the driver is s3) for uploaded files.
fn setupStorage(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const driver_value = getValue(init, io, allocator, "STORAGE_DRIVER") orelse "local";
    const limit = if (getValue(init, io, allocator, "STORAGE_MAX_BYTES")) |text|
        (std.fmt.parseInt(usize, text, 10) catch storage.default_max_bytes)
    else
        storage.default_max_bytes;
    storage.configure(.{
        .driver = if (std.ascii.eqlIgnoreCase(driver_value, "s3")) .s3 else .local,
        .path = getValue(init, io, allocator, "STORAGE_PATH") orelse storage.default_path,
        .max_bytes = std.math.clamp(limit, 1024, 512 * 1024 * 1024),
        .max_dimension = if (getValue(init, io, allocator, "STORAGE_MAX_DIMENSION")) |text|
            @intCast(std.math.clamp(std.fmt.parseInt(u32, text, 10) catch 8000, 64, 100000))
        else
            8000,
        .s3_endpoint = getValue(init, io, allocator, "S3_ENDPOINT") orelse "",
        .s3_bucket = getValue(init, io, allocator, "S3_BUCKET") orelse "",
        .s3_region = getValue(init, io, allocator, "S3_REGION") orelse "us-east-1",
        .s3_access_key = getValue(init, io, allocator, "S3_ACCESS_KEY") orelse "",
        .s3_secret_key = getValue(init, io, allocator, "S3_SECRET_KEY") orelse "",
    });
}

/// MIDDLEWARE_* settings for the native middleware chain.
fn setupMiddleware(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const is_on = struct {
        fn check(value: []const u8) bool {
            return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        }
    }.check;
    const maintenance = if (getValue(init, io, allocator, "MIDDLEWARE_MAINTENANCE")) |value| is_on(value) else false;
    var allow: std.ArrayListUnmanaged([]const u8) = .empty;
    if (getValue(init, io, allocator, "MIDDLEWARE_MAINTENANCE_ALLOW")) |text| {
        var items = std.mem.splitScalar(u8, text, ',');
        while (items.next()) |item| {
            const trimmed = std.mem.trim(u8, item, " \t");
            if (trimmed.len > 0) allow.append(allocator, trimmed) catch {};
        }
    }
    middleware.configure(.{
        .maintenance = maintenance,
        .maintenance_allow = allow.items,
        .redirect_host = getValue(init, io, allocator, "MIDDLEWARE_REDIRECT_HOST"),
    });
}

/// METRICS / METRICS_TOKEN / LOG_FORMAT for the telemetry slice.
fn setupTelemetry(init: std.process.Init, io: std.Io, allocator: std.mem.Allocator) void {
    const is_on = struct {
        fn check(value: []const u8) bool {
            return std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
        }
    }.check;
    const enabled = if (getValue(init, io, allocator, "METRICS")) |value| is_on(value) else false;
    const json_logs = if (getValue(init, io, allocator, "LOG_FORMAT")) |value|
        std.ascii.eqlIgnoreCase(value, "json")
    else
        false;
    telemetry.configure(.{
        .enabled = enabled,
        .token = getValue(init, io, allocator, "METRICS_TOKEN"),
        .json_logs = json_logs,
    }, io);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const allocator = init.gpa;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_it.deinit();
    _ = args_it.next();

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    while (args_it.next()) |arg| try args.append(allocator, arg);

    var host: []const u8 = "127.0.0.1";
    if (try projectValue(init, io, allocator, "HOST")) |value| host = value;

    var port: u16 = 6677;
    if (try projectValue(init, io, allocator, "PORT")) |value| {
        if (parsePort(value)) |parsed| port = parsed;
    }

    var i: usize = 0;
    while (i < args.items.len) : (i += 1) {
        if (valueAfter(args.items, &i, "--host")) |value| {
            host = value;
            continue;
        }
        if (valueAfter(args.items, &i, "--port")) |value| {
            port = std.fmt.parseInt(u16, value, 10) catch {
                std.debug.print("Invalid port: {s}\n", .{value});
                std.process.exit(2);
            };
            continue;
        }
        std.debug.print("Unknown option: {s}\n", .{args.items[i]});
        std.process.exit(2);
    }

    try applyDatabase(init, io, allocator);
    api.setSigningSecret(try projectValue(init, io, allocator, "NORSA_SIGNING_SECRET"));
    setupMail(init, io, allocator);
    setupStorage(init, io, allocator);
    setupMiddleware(init, io, allocator);
    setupTelemetry(init, io, allocator);

    const allow_anonymous = if (try projectValue(init, io, allocator, "QUERY_ALLOW_ANONYMOUS")) |value| truthy(value) else false;
    const trust_proxy = if (try projectValue(init, io, allocator, "TRUST_PROXY_PROTO")) |value| truthy(value) else false;

    // `production.serve` binds a literal IP address, so the friendly
    // `localhost` name maps to loopback before it reaches the parser.
    const bind_host: []const u8 = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
    production.serve(io, allocator, bind_host, port, .{
        .dist_dir = "dist",
        .dynamic = true,
        .allow_anonymous_queries = allow_anonymous,
        .trust_proxy_proto = trust_proxy,
    }) catch |err| switch (err) {
        error.NoDistBundle => {
            std.debug.print("\x1b[31mNo dist/ bundle found. Run ns build first.\x1b[0m\n", .{});
            std.process.exit(1);
        },
        error.AddressInUse => {
            if (port_owner.find(io, allocator, port) catch null) |conflict| {
                std.debug.print(
                    "\x1b[33mPort {d} is already in use by {s}.\x1b[0m\nStop that process, or run with --port <another-port> to continue.\n",
                    .{ port, conflict.owner },
                );
                conflict.deinit();
            } else {
                std.debug.print("\x1b[33mPort {d} is already in use. Run with --port <another-port> to continue.\x1b[0m\n", .{port});
            }
            std.process.exit(1);
        },
        else => return err,
    };
}

test "standalone configures mail and storage settings like ns serve" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var map = std.process.Environ.Map.init(allocator);
    defer map.deinit();
    try map.put("MAIL_HOST", "smtp.example.test");
    try map.put("MAIL_PORT", "2525");
    try map.put("MAIL_ENCRYPTION", "starttls");
    try map.put("MAIL_USERNAME", "mailer");
    try map.put("MAIL_PASSWORD", "mail-secret");
    try map.put("MAIL_FROM", "Ops <ops@example.test>");
    try map.put("MAIL_INSECURE", "1");
    try map.put("SITE_URL", "https://example.test");
    try map.put("STORAGE_DRIVER", "s3");
    try map.put("STORAGE_PATH", "uploads-test");
    try map.put("STORAGE_MAX_BYTES", "12345");
    try map.put("STORAGE_MAX_DIMENSION", "2048");
    try map.put("S3_ENDPOINT", "http://127.0.0.1:9000");
    try map.put("S3_BUCKET", "bucket");
    try map.put("S3_REGION", "eu-test-1");
    try map.put("S3_ACCESS_KEY", "access");
    try map.put("S3_SECRET_KEY", "secret-key");

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const init: std.process.Init = .{
        .minimal = undefined,
        .arena = &arena_state,
        .gpa = allocator,
        .io = io,
        .environ_map = &map,
        .preopens = undefined,
    };

    const previous_mail = mail.configuredSettings();
    defer if (previous_mail) |previous| {
        mail.configure(previous);
    } else {
        mail.resetConfiguration();
    };
    const previous_storage = storage.active();
    defer storage.configure(previous_storage);
    const previous_site_url = auth.site_url;
    defer auth.site_url = previous_site_url;

    setupMail(init, io, allocator);
    setupStorage(init, io, allocator);

    const mail_settings = mail.configuredSettings() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("smtp.example.test", mail_settings.host);
    try std.testing.expectEqual(@as(u16, 2525), mail_settings.port);
    try std.testing.expectEqual(mail.Encryption.starttls, mail_settings.encryption);
    try std.testing.expectEqualStrings("mailer", mail_settings.username.?);
    try std.testing.expectEqualStrings("mail-secret", mail_settings.password.?);
    try std.testing.expectEqualStrings("Ops <ops@example.test>", mail_settings.from);
    try std.testing.expect(mail_settings.insecure);
    try std.testing.expectEqualStrings("https://example.test", auth.site_url.?);

    const storage_settings = storage.active();
    try std.testing.expectEqual(storage.Driver.s3, storage_settings.driver);
    try std.testing.expectEqualStrings("uploads-test", storage_settings.path);
    try std.testing.expectEqual(@as(usize, 12345), storage_settings.max_bytes);
    try std.testing.expectEqual(@as(u32, 2048), storage_settings.max_dimension);
    try std.testing.expectEqualStrings("http://127.0.0.1:9000", storage_settings.s3_endpoint);
    try std.testing.expectEqualStrings("bucket", storage_settings.s3_bucket);
    try std.testing.expectEqualStrings("eu-test-1", storage_settings.s3_region);
    try std.testing.expectEqualStrings("access", storage_settings.s3_access_key);
    try std.testing.expectEqualStrings("secret-key", storage_settings.s3_secret_key);
}
