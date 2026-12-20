//! Terminal styling for the Norsa CLI: one palette, shared by every command.
//!
//! Colors are emitted only when stderr is a terminal and `NO_COLOR` is unset
//! (https://no-color.org), so piped output, logs and CI stay plain text.
//!
//! The vocabulary is deliberately small, and every command uses it the same
//! way:
//!   success  green   something was created, written or finished
//!   warning  yellow  skipped or needs attention, but not fatal
//!   failure  red     the command failed
//!   info     cyan    a URL, a command to run, the thing being acted on
//!   heading  blue    section titles
//!   dim              hints, defaults, secondary detail

const std = @import("std");

/// Escape codes are worth emitting: a terminal is attached and NO_COLOR is unset.
var enabled: bool = false;

/// Stamps print in UTC instead of local time (LOG_TIME_UTC): the canonical
/// form when logs from several machines are collected together.
var utc_only: bool = false;

/// Decides once per process whether styling is emitted and which clock stamps
/// use. `no_color` is true when the environment carries NO_COLOR (any value,
/// even empty); `utc` when LOG_TIME_UTC asks for UTC stamps.
pub fn init(io: std.Io, no_color: bool, utc: bool) void {
    const tty = std.Io.File.stderr().isTty(io) catch false;
    enabled = tty and !no_color;
    utc_only = utc;
}

/// Whether escape codes are emitted (a terminal, and NO_COLOR unset).
pub fn isEnabled() bool {
    return enabled;
}

const reset = "\x1b[0m";

/// Text with a single ANSI style, formatted with `{}`:
/// `std.debug.print("{}\n", .{cli_style.green("created")})`.
pub const Painted = struct {
    code: []const u8,
    text: []const u8,

    pub fn format(self: Painted, writer: *std.Io.Writer) !void {
        if (!enabled) return writer.writeAll(self.text);
        try writer.writeAll(self.code);
        try writer.writeAll(self.text);
        try writer.writeAll(reset);
    }
};

pub fn green(text: []const u8) Painted {
    return .{ .code = "\x1b[32m", .text = text };
}

pub fn yellow(text: []const u8) Painted {
    return .{ .code = "\x1b[33m", .text = text };
}

pub fn red(text: []const u8) Painted {
    return .{ .code = "\x1b[31m", .text = text };
}

pub fn cyan(text: []const u8) Painted {
    return .{ .code = "\x1b[36m", .text = text };
}

pub fn blue(text: []const u8) Painted {
    return .{ .code = "\x1b[34m", .text = text };
}

/// Bold green, the framework name in banners (Vite's `VITE`).
pub fn boldGreen(text: []const u8) Painted {
    return .{ .code = "\x1b[1;32m", .text = text };
}

pub fn magenta(text: []const u8) Painted {
    return .{ .code = "\x1b[35m", .text = text };
}

pub fn bold(text: []const u8) Painted {
    return .{ .code = "\x1b[1m", .text = text };
}

pub fn dim(text: []const u8) Painted {
    return .{ .code = "\x1b[2m", .text = text };
}

/// `✓ message` in green: something was created, written or finished.
pub fn ok(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("{f} " ++ fmt ++ "\n", .{green("✓")} ++ args);
}

/// `! message` in yellow: skipped or needs attention, but not fatal.
pub fn warn(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("{f} " ++ fmt ++ "\n", .{yellow("!")} ++ args);
}

/// `✗ message` in red: the command failed.
pub fn fail(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("{f} " ++ fmt ++ "\n", .{red("✗")} ++ args);
}

/// `➜ message` with the arrow in cyan: a URL, a command, the thing acted on.
pub fn info(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("{f}  " ++ fmt ++ "\n", .{green("➜")} ++ args);
}

/// A short date-time stamp at zero offset, for banners and log lines:
/// `2026-12-19 23:00:27 +00:00` (the same numeric offset form as local
/// stamps, so scripts parse one shape). Writes into `buf` and returns it.
pub fn dateTimeUtc(buf: []u8, io: std.Io) []const u8 {
    const ns = std.Io.Clock.real.now(io).toNanoseconds();
    const secs: u64 = @intCast(@divFloor(ns, std.time.ns_per_s));
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = epoch_secs.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} +00:00", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch "";
}

/// Just the clock, for per-line logs: `23:00:27`.
pub fn clockUtc(buf: []u8, io: std.Io) []const u8 {
    const full = dateTimeUtc(buf, io);
    if (full.len >= 19) return full[11..19];
    return full;
}

/// The C library `struct tm` as POSIX lays it out (the fields localtime_r
/// fills). Windows uses its own layout, so it falls back to UTC instead.
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

extern "c" fn localtime_r(timep: *const i64, result: *Tm) ?*Tm;

/// Local wall-clock stamp with its offset: `2026-12-20 23:35:51 +0600`.
/// UTC is unambiguous but unfriendly while debugging on your own machine;
/// local time alone hides the zone. With the offset you get both. Falls back
/// to UTC on Windows, where the C runtime's `tm` has a different shape.
pub fn dateTimeLocal(buf: []u8, io: std.Io) []const u8 {
    if (utc_only) return dateTimeUtc(buf, io);
    if (@import("builtin").os.tag == .windows) return dateTimeUtc(buf, io);
    const ns = std.Io.Clock.real.now(io).toNanoseconds();
    const secs: i64 = @intCast(@divFloor(ns, std.time.ns_per_s));
    var tm: Tm = undefined;
    if (localtime_r(&secs, &tm) == null) return dateTimeUtc(buf, io);
    const off_minutes: i64 = @divTrunc(tm.gmtoff, 60);
    const sign: u8 = if (off_minutes < 0) '-' else '+';
    const magnitude: u64 = @abs(off_minutes);
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {c}{d:0>2}:{d:0>2}", .{
        @as(u32, @intCast(tm.year + 1900)),
        @as(u32, @intCast(tm.mon + 1)),
        @as(u32, @intCast(tm.mday)),
        @as(u32, @intCast(tm.hour)),
        @as(u32, @intCast(tm.min)),
        @as(u32, @intCast(tm.sec)),
        sign,
        @as(u32, @intCast(@divTrunc(magnitude, 60))),
        @as(u32, @intCast(@mod(magnitude, 60))),
    }) catch "";
}

/// Just the local clock, for per-line logs: `23:00:27`.
pub fn clockLocal(buf: []u8, io: std.Io) []const u8 {
    const full = dateTimeLocal(buf, io);
    if (full.len >= 19) return full[11..19];
    return full;
}

const weekday_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Day of week for a civil date, 0 = Sunday (Sakamoto's algorithm).
fn weekdayOf(year: i64, month: i64, day: i64) usize {
    const offsets = [_]i64{ 0, 3, 2, 5, 0, 3, 5, 1, 4, 6, 2, 4 };
    const y = if (month < 3) year - 1 else year;
    const index = y + @divTrunc(y, 4) - @divTrunc(y, 100) + @divTrunc(y, 400) + offsets[@intCast(month - 1)] + day;
    return @intCast(@mod(index, 7));
}

/// Classic server stamp for log lines, CodeIgniter style:
/// `[Sun Dec 20 13:45:25 2026]`. Uses the same local/UTC choice as the other
/// stamps (LOG_TIME_UTC).
pub fn stamp(buf: []u8, io: std.Io) []const u8 {
    var dt_buf: [32]u8 = undefined;
    const dt = dateTimeLocal(&dt_buf, io);
    if (dt.len < 19) return "";
    const year = std.fmt.parseInt(i64, dt[0..4], 10) catch return "";
    const month = std.fmt.parseInt(i64, dt[5..7], 10) catch return "";
    const day = std.fmt.parseInt(i64, dt[8..10], 10) catch return "";
    return std.fmt.bufPrint(buf, "[{s} {s} {d:0>2} {s} {d}]", .{
        weekday_names[weekdayOf(year, month, day)],
        month_names[@intCast(month - 1)],
        @as(u32, @intCast(day)),
        dt[11..19],
        year,
    }) catch "";
}

test "stamps carry the weekday and the year" {
    var buf: [48]u8 = undefined;
    const text = stamp(&buf, std.testing.io);
    try std.testing.expect(text.len == "[Sun Dec 20 13:45:25 2026]".len);
    try std.testing.expect(text[0] == '[' and text[text.len - 1] == ']');
    try std.testing.expect(text[1] == 'S' or text[1] == 'M' or text[1] == 'T' or text[1] == 'W' or text[1] == 'F');
}

test "utc stamps have a stable shape" {
    var buf: [32]u8 = undefined;
    const text = dateTimeUtc(&buf, std.testing.io);
    try std.testing.expect(text.len == "2026-12-19 23:00:27 +00:00".len);
    try std.testing.expect(text[4] == '-');
    try std.testing.expectEqualStrings("+00:00", text[text.len - 6 ..]);
}

test "LOG_TIME_UTC switches stamps to the zero offset" {
    init(std.testing.io, true, true);
    defer init(std.testing.io, true, false);
    var buf: [32]u8 = undefined;
    const text = dateTimeLocal(&buf, std.testing.io);
    try std.testing.expectEqualStrings("+00:00", text[text.len - 6 ..]);
    try std.testing.expect(text[13] == ':' and text[16] == ':');
}
