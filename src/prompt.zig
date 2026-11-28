//! Interactive prompts for the `ns` CLI.
//!
//! `ns init` asks the question every new project starts with — *which
//! database?* — and this module reads the answer. On a terminal the list
//! behaves like the ones in modern project initializers: the arrow keys (or
//! `j` and `k`) move the marker, `Enter` confirms it, a digit jumps straight to
//! an option, and a typed answer such as `sqlite` matches by name.
//!
//! Every prompt is written with `std.debug.print`, like the rest of the CLI, so
//! the question stays on stderr and never mixes into a redirected stdout. When
//! the terminal cannot be switched to raw mode the same question is printed as
//! a numbered list and answered with one line of text, so both paths ask for the
//! same thing in the same words.

const std = @import("std");
const builtin = @import("builtin");

/// One answer a select prompt can offer.
pub const Option = struct {
    /// What a typed answer is matched against (`sqlite`), case-insensitively.
    value: []const u8,
    /// What the terminal shows (`SQLite`).
    label: []const u8,
    /// One short line saying when this is the right pick.
    description: []const u8 = "",
};

/// True when standard input is a terminal: the signal that a person is sitting
/// in front of the CLI and can be asked a question at all. A piped or
/// redirected `ns init` never waits for an answer it cannot get.
pub fn isInteractive(io: std.Io) bool {
    return std.Io.File.stdin().isTty(io) catch false;
}

/// Asks `question` and returns the index of the chosen option, or null when the
/// user skips it (Ctrl+C, Ctrl+D, or end of input). A skipped question is not a
/// failure: the caller reports it as "left unconfigured".
pub fn select(io: std.Io, question: []const u8, options: []const Option, default_index: usize) !?usize {
    std.debug.assert(options.len > 0);
    if (isInteractive(io)) {
        switch (try selectRaw(question, options, default_index)) {
            .chosen => |index| return index,
            .cancelled => return null,
            // Not a terminal that can be driven key by key: ask the text way.
            .unavailable => {},
        }
    }
    return selectText(io, question, options, default_index);
}

/// Asks a free-form question and answers with `default` when the line comes
/// back empty. Returns null when the input ends before an answer arrives.
///
/// The typed answer is copied into `buf`, which the caller keeps alive for as
/// long as the returned slice is used. `default` is stored as-is, so it must
/// outlive the call too — a literal always does.
pub fn input(io: std.Io, question: []const u8, default: []const u8, buf: []u8) !?[]const u8 {
    std.debug.print("\x1b[36m?\x1b[0m {s} \x1b[2m({s})\x1b[0m: ", .{ question, default });
    const answer = (try readLine(io)) orelse return null;
    if (answer.len == 0) return default;
    const len = @min(answer.len, buf.len);
    @memcpy(buf[0..len], answer[0..len]);
    return buf[0..len];
}

/// The answer to a typed select: the option's number, value or label.
fn matchOption(answer: []const u8, options: []const Option) ?usize {
    if (answer.len == 1 and answer[0] >= '1' and answer[0] <= '9') {
        const index: usize = answer[0] - '1';
        if (index < options.len) return index;
        return null;
    }
    for (options, 0..) |option, index| {
        if (std.ascii.eqlIgnoreCase(answer, option.value)) return index;
        if (std.ascii.eqlIgnoreCase(answer, option.label)) return index;
    }
    return null;
}

// One reader for the process, so a line the first prompt already pulled into its
// buffer is not thrown away when the next prompt asks for another one.
var stdin_reader: ?std.Io.File.Reader = null;
var stdin_buffer: [4096]u8 = undefined;

/// The next line of standard input, trimmed, or null at end of input. The slice
/// belongs to the shared reader, so the caller uses it before asking again.
fn readLine(io: std.Io) !?[]const u8 {
    if (stdin_reader == null) stdin_reader = std.Io.File.stdin().reader(io, &stdin_buffer);
    const reader = &stdin_reader.?;
    const line = (try reader.interface.takeDelimiter('\n')) orelse return null;
    return std.mem.trim(u8, line, " \t\r");
}

const RawSelection = union(enum) {
    chosen: usize,
    cancelled,
    unavailable,
};

/// Draws one screenful of a select prompt and remembers how many lines it used,
/// so the next draw can erase this one and take its place instead of scrolling
/// a fresh copy below it.
const View = struct {
    lines: usize = 0,

    fn erase(self: *View) void {
        if (self.lines == 0) return;
        std.debug.print("\r\x1b[{d}A\x1b[0J", .{self.lines});
        self.lines = 0;
    }

    /// One line of the block. Every format string must end in `\n`: that is
    /// what keeps the arithmetic in `erase` correct.
    fn line(self: *View, comptime format: []const u8, args: anytype) void {
        std.debug.print(format, args);
        self.lines += 1;
    }
};

fn renderSelect(
    view: *View,
    question: []const u8,
    options: []const Option,
    selected: usize,
    typed: []const u8,
    message: []const u8,
) void {
    view.erase();
    view.line("\x1b[36m?\x1b[0m {s}\n", .{question});
    for (options, 0..) |option, index| {
        const current = index == selected;
        const marker: []const u8 = if (current) "\x1b[36m❯\x1b[0m" else " ";
        if (current) {
            view.line("  {s} {d}) \x1b[1m{s}\x1b[0m  \x1b[2m{s}\x1b[0m\n", .{ marker, index + 1, option.label, option.description });
        } else {
            view.line("  {s} {d}) {s}  \x1b[2m{s}\x1b[0m\n", .{ marker, index + 1, option.label, option.description });
        }
    }
    if (message.len > 0) view.line("  \x1b[31m{s}\x1b[0m\n", .{message});
    if (typed.len > 0) view.line("  \x1b[2manswer:\x1b[0m {s}\n", .{typed});
    view.line("  \x1b[2marrows/j/k move · enter choose · ctrl+c skip\x1b[0m\n", .{});
}

/// Replaces the whole block with the one line that records the answer, so the
/// choice stays visible in the scrollback after the prompt is gone.
fn finishSelect(view: *View, question: []const u8, options: []const Option, chosen: ?usize) RawSelection {
    view.erase();
    if (chosen) |index| {
        std.debug.print("\x1b[36m?\x1b[0m {s} \x1b[36m{s}\x1b[0m\n", .{ question, options[index].label });
        return .{ .chosen = index };
    }
    std.debug.print("\x1b[2m?\x1b[0m {s} \x1b[2mskipped\x1b[0m\n", .{question});
    return .cancelled;
}

const Direction = enum { up, down, none };

/// Reads an escape sequence that may stop after the `ESC` itself. The timed
/// reads are what keeps a lone Escape key from hanging the prompt forever.
fn readDirection(raw: *Raw) !?Direction {
    const second = (try raw.readByteTimed(1)) orelse return null;
    if (second != '[' and second != 'O') return .none;
    const third = (try raw.readByteTimed(1)) orelse return .none;
    return switch (third) {
        'A' => .up,
        'B' => .down,
        else => .none,
    };
}

fn selectRaw(question: []const u8, options: []const Option, default_index: usize) !RawSelection {
    var raw = Raw.enter() catch return .unavailable;
    defer raw.leave();

    var view: View = .{};
    var selected: usize = if (default_index < options.len) default_index else 0;
    var typed: [64]u8 = undefined;
    var typed_len: usize = 0;
    var message: []const u8 = "";

    renderSelect(&view, question, options, selected, typed[0..typed_len], message);

    while (true) {
        const next = try raw.readByte();
        const byte = next orelse return finishSelect(&view, question, options, null);
        switch (byte) {
            // Ctrl+C and Ctrl+D: the same "get me out" answer that end of input
            // gives the text prompt.
            0x03, 0x04 => return finishSelect(&view, question, options, null),
            '\n', '\r' => {
                if (typed_len == 0) return finishSelect(&view, question, options, selected);
                if (matchOption(typed[0..typed_len], options)) |index| {
                    return finishSelect(&view, question, options, index);
                }
                message = "Not one of the options — pick a number or clear what you typed.";
            },
            0x1b => {
                message = "";
                if (try readDirection(&raw)) |direction| switch (direction) {
                    .up => selected = if (selected == 0) options.len - 1 else selected - 1,
                    .down => selected = if (selected + 1 == options.len) 0 else selected + 1,
                    .none => {},
                };
            },
            0x7f, 0x08 => {
                message = "";
                if (typed_len > 0) typed_len -= 1;
            },
            else => {
                message = "";
                // `j` and `k` move like an editor while nothing is typed; as
                // soon as an answer is being typed they are ordinary letters,
                // so `sqlite` can still be spelled out.
                if (typed_len == 0 and byte == 'k') {
                    selected = if (selected == 0) options.len - 1 else selected - 1;
                } else if (typed_len == 0 and byte == 'j') {
                    selected = if (selected + 1 == options.len) 0 else selected + 1;
                } else if (byte >= 0x20 and byte < 0x7f and typed_len < typed.len) {
                    typed[typed_len] = byte;
                    typed_len += 1;
                }
            },
        }
        renderSelect(&view, question, options, selected, typed[0..typed_len], message);
    }
}

/// The same question for a terminal that cannot be driven byte by byte: a
/// numbered list and one line of text.
fn selectText(io: std.Io, question: []const u8, options: []const Option, default_index: usize) !?usize {
    std.debug.print("\x1b[36m?\x1b[0m {s}\n", .{question});
    for (options, 0..) |option, index| {
        if (option.description.len > 0) {
            std.debug.print("  {d}) {s}  \x1b[2m{s}\x1b[0m\n", .{ index + 1, option.label, option.description });
        } else {
            std.debug.print("  {d}) {s}\n", .{ index + 1, option.label });
        }
    }
    while (true) {
        const fallback: usize = if (default_index < options.len) default_index else 0;
        std.debug.print("\x1b[36m?\x1b[0m {s} [{d}]: ", .{ question, fallback + 1 });
        const answer = (try readLine(io)) orelse {
            std.debug.print("\n", .{});
            return null;
        };
        if (answer.len == 0) return fallback;
        if (matchOption(answer, options)) |index| return index;
        std.debug.print("  \x1b[31mType a number from {d} to {d}, or a name like {s}.\x1b[0m\n", .{ 1, options.len, options[0].value });
    }
}

/// Standard input with echo off and no line editing, so each key arrives on
/// its own. The two implementations below expose the same three methods; the
/// prompt loop above never learns which one it is talking to.
const Raw = if (builtin.os.tag == .windows) WindowsRaw else PosixRaw;

/// POSIX terminals: the input side is switched to termios raw mode. Only the
/// input side is changed: output still goes through the terminal's normal
/// processing, which is what keeps `\n` behaving like `\n`.
const PosixRaw = struct {
    original: std.posix.termios,
    raw: std.posix.termios,
    entered: bool = false,

    const min_index = @intFromEnum(std.posix.V.MIN);
    const time_index = @intFromEnum(std.posix.V.TIME);

    fn enter() error{NotATerminal}!PosixRaw {
        const fd = std.posix.STDIN_FILENO;
        const original = std.posix.tcgetattr(fd) catch return error.NotATerminal;

        var raw = original;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHOE = false;
        raw.lflag.ECHOK = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ECHOCTL = false;
        raw.lflag.ECHOKE = false;
        // Signals stay with us: Ctrl+C is read as a byte and answered by the
        // prompt, so leaving the loop can restore the terminal on the way out
        // instead of dying with it still switched to raw mode.
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ISTRIP = false;
        raw.cc[min_index] = 1;
        raw.cc[time_index] = 0;

        std.posix.tcsetattr(fd, .NOW, raw) catch return error.NotATerminal;
        return .{ .original = original, .raw = raw, .entered = true };
    }

    fn leave(self: *PosixRaw) void {
        if (!self.entered) return;
        std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, self.original) catch {};
        self.entered = false;
    }

    fn readByte(_: *PosixRaw) !?u8 {
        var buf: [1]u8 = undefined;
        const read = try std.posix.read(std.posix.STDIN_FILENO, &buf);
        if (read == 0) return null;
        return buf[0];
    }

    /// A byte that may never arrive: `tenths` tenths of a second is the whole
    /// budget, so an escape sequence that stops after `ESC` cannot hang.
    fn readByteTimed(self: *PosixRaw, tenths: u8) !?u8 {
        self.raw.cc[min_index] = 0;
        self.raw.cc[time_index] = tenths;
        defer {
            self.raw.cc[min_index] = 1;
            self.raw.cc[time_index] = 0;
            std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, self.raw) catch {};
        }
        std.posix.tcsetattr(std.posix.STDIN_FILENO, .NOW, self.raw) catch return null;
        return try self.readByte();
    }
};

/// Windows consoles: `ENABLE_VIRTUAL_TERMINAL_INPUT` makes the console deliver
/// arrow keys as the same `ESC [ A` sequences the POSIX path reads, so the
/// prompt loop is shared. Line editing and echo are turned off, and processed
/// input is off so Ctrl+C arrives as a byte instead of a control event.
const WindowsRaw = struct {
    original_mode: std.os.windows.DWORD,
    handle: std.os.windows.HANDLE,
    entered: bool = false,

    fn enter() error{NotATerminal}!WindowsRaw {
        const handle = GetStdHandle(std_input_handle);
        var mode: std.os.windows.DWORD = 0;
        if (GetConsoleMode(handle, &mode) == .FALSE) return error.NotATerminal;

        const raw = (mode & ~(enable_line_input | enable_echo_input | enable_processed_input)) |
            enable_virtual_terminal_input;
        if (SetConsoleMode(handle, raw) == .FALSE) return error.NotATerminal;
        return .{ .original_mode = mode, .handle = handle, .entered = true };
    }

    fn leave(self: *WindowsRaw) void {
        if (!self.entered) return;
        _ = SetConsoleMode(self.handle, self.original_mode);
        self.entered = false;
    }

    fn readByte(self: *WindowsRaw) !?u8 {
        var buf: [1]u8 = undefined;
        var read: std.os.windows.DWORD = 0;
        if (ReadFile(self.handle, &buf, 1, &read, null) == .FALSE) return null;
        if (read == 0) return null;
        return buf[0];
    }

    /// A byte that may never arrive: `tenths` tenths of a second is the whole
    /// budget, so an escape sequence that stops after `ESC` cannot hang.
    fn readByteTimed(self: *WindowsRaw, tenths: u8) !?u8 {
        const milliseconds: std.os.windows.DWORD = @as(std.os.windows.DWORD, tenths) * 100;
        if (WaitForSingleObject(self.handle, milliseconds) != wait_object_0) return null;
        return self.readByte();
    }
};

const windows = std.os.windows;

const std_input_handle: windows.DWORD = @bitCast(@as(i32, -10));
const enable_processed_input: windows.DWORD = 0x0001;
const enable_line_input: windows.DWORD = 0x0002;
const enable_echo_input: windows.DWORD = 0x0004;
const enable_virtual_terminal_input: windows.DWORD = 0x0200;
const wait_object_0: windows.DWORD = 0;

// The few Win32 calls raw console input needs. Zig 0.17's `std.os.windows`
// does not wrap console input, so they are declared here.
extern "kernel32" fn GetStdHandle(std_handle: windows.DWORD) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetConsoleMode(handle: windows.HANDLE, mode: *windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleMode(handle: windows.HANDLE, mode: windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn ReadFile(
    handle: windows.HANDLE,
    buffer: [*]u8,
    bytes_to_read: windows.DWORD,
    bytes_read: *windows.DWORD,
    overlapped: ?*anyopaque,
) callconv(.winapi) windows.BOOL;
extern "kernel32" fn WaitForSingleObject(handle: windows.HANDLE, milliseconds: windows.DWORD) callconv(.winapi) windows.DWORD;

test "a typed answer matches an option by number, value or label" {
    const options = [_]Option{
        .{ .value = "sqlite", .label = "SQLite" },
        .{ .value = "postgres", .label = "PostgreSQL" },
        .{ .value = "none", .label = "None" },
    };

    try std.testing.expectEqual(@as(?usize, 1), matchOption("2", &options));
    try std.testing.expectEqual(@as(?usize, 0), matchOption("sqlite", &options));
    try std.testing.expectEqual(@as(?usize, 1), matchOption("PostgreSQL", &options));
    try std.testing.expectEqual(@as(?usize, 2), matchOption("NONE", &options));
    try std.testing.expectEqual(@as(?usize, null), matchOption("mysql", &options));
    try std.testing.expectEqual(@as(?usize, null), matchOption("4", &options));
    try std.testing.expectEqual(@as(?usize, null), matchOption("", &options));
}
