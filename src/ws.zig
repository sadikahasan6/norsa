//! WebSocket rooms for the browser's `ws(path, onMessage, onStatus?)` helper
//! (see bindings.zig).
//!
//! A client connects to `/_norsa/ws/<room>`; everything it sends is broadcast
//! verbatim to every other client in the room — and back to the sender, so a
//! page appends its own messages through the same callback as everyone else's.
//! The handshake and framing are `std.http.Server.WebSocket`'s; this module
//! owns only the client registry. One blocking read loop per connection fits
//! the servers' thread-per-connection model: the thread that accepted the
//! HTTP request becomes the socket's reader and stays there until the peer
//! goes away.
//!
//! Scope, deliberately minimal for v1: rooms are relay-only (no history, no
//! persistence, nothing reaches the database), messages are single frames up
//! to the connection's reader buffer (8 KiB in production), and a room is
//! open to any same-origin client that knows its path — the Origin check
//! stops other websites from joining, but per-room authorization is not
//! enforced. A peer that vanishes without a TCP close is only noticed when a
//! broadcast write to it fails.

const std = @import("std");
const auth = @import("auth.zig");
const websocket = @import("websocket/websocket.zig");

/// Every WebSocket endpoint lives under this path; the rest is the room.
pub const path_prefix = "/_norsa/ws";

/// The hub's memory outlives every request, so it comes from the page
/// allocator rather than a per-request arena.
const hub_allocator = std.heap.page_allocator;

const Op = enum { text, binary, pong };

const Client = struct {
    backend: union(enum) {
        std: std.http.Server.WebSocket,
        httpz: *websocket.Conn,
    },
    room: []const u8,
    /// Serializes frames: the connection's own thread (pong replies) and any
    /// broadcaster may write to the same socket at the same time.
    mutex: std.Io.Mutex = .init,
    /// Set when a write fails or the read loop ends; broadcasters skip dead
    /// clients and the owner removes them from the registry.
    dead: std.atomic.Value(bool) = .init(false),
    /// The read loop holds one reference; each in-flight broadcast snapshot
    /// holds one more. Freed when the count reaches zero, never before.
    refs: std.atomic.Value(usize) = .init(1),

    fn retain(self: *Client) void {
        _ = self.refs.fetchAdd(1, .acq_rel);
    }

    fn release(self: *Client) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            hub_allocator.free(self.room);
            hub_allocator.destroy(self);
        }
    }

    fn send(self: *Client, io: std.Io, data: []const u8, op: Op) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        switch (self.backend) {
            .std => |*socket| try socket.writeMessage(data, switch (op) {
                .text => .text,
                .binary => .binary,
                .pong => .pong,
            }),
            .httpz => |conn| switch (op) {
                .text => try conn.writeText(data),
                .binary => try conn.writeBin(data),
                .pong => {
                    var buf: [125]u8 = undefined;
                    const n = @min(data.len, buf.len);
                    @memcpy(buf[0..n], data[0..n]);
                    try conn.writePong(buf[0..n]);
                },
            },
        }
    }
};

var hub_mutex: std.Io.Mutex = .init;
var hub_clients: std.ArrayList(*Client) = .empty;

fn joinClient(io: std.Io, client: *Client) !void {
    hub_mutex.lockUncancelable(io);
    defer hub_mutex.unlock(io);
    try hub_clients.append(hub_allocator, client);
}

/// Marks the client dead, unregisters it, and drops the read loop's
/// reference. A broadcaster still holding a reference finishes its write
/// (which will fail or land harmlessly) and frees the client on release.
fn leaveClient(io: std.Io, client: *Client) void {
    client.dead.store(true, .release);
    hub_mutex.lockUncancelable(io);
    defer hub_mutex.unlock(io);
    for (hub_clients.items, 0..) |candidate, index| {
        if (candidate == client) {
            _ = hub_clients.swapRemove(index);
            break;
        }
    }
    client.release();
}

/// Sends `data` to every live client in `room`. The snapshot retains each
/// recipient under the hub lock, then writes happen lock-free so one slow
/// socket cannot stall the others or the sender's read loop. `data` must
/// stay valid for the call — it points into the sender's reader buffer, so
/// broadcasting synchronously (before the next read) is what keeps it alive.
fn broadcast(io: std.Io, room: []const u8, op: Op, data: []const u8) void {
    var snapshot: std.ArrayList(*Client) = .empty;
    defer snapshot.deinit(hub_allocator);
    {
        hub_mutex.lockUncancelable(io);
        defer hub_mutex.unlock(io);
        for (hub_clients.items) |client| {
            if (client.dead.load(.acquire)) continue;
            if (!std.mem.eql(u8, client.room, room)) continue;
            client.retain();
            snapshot.append(hub_allocator, client) catch {
                client.release();
                for (snapshot.items) |kept| kept.release();
                return;
            };
        }
    }
    for (snapshot.items) |client| {
        if (!client.dead.load(.acquire)) {
            client.send(io, data, op) catch client.dead.store(true, .release);
        }
        client.release();
    }
}

/// True when `target` addresses a WebSocket room: exactly the prefix, or the
/// prefix followed by a room path or a query string. `/_norsa/wsfoo` is a
/// page path, not a room.
pub fn isWsTarget(target: []const u8) bool {
    if (!std.mem.startsWith(u8, target, path_prefix)) return false;
    const rest = target[path_prefix.len..];
    return rest.len == 0 or rest[0] == '/' or rest[0] == '?';
}

/// The room named by a target `/_norsa/ws/chat/lobby?via=nav`: `chat/lobby`.
/// The bare prefix is the `default` room. Query strings are not part of the
/// room name, so tracking parameters cannot split one room into many.
pub fn roomFromTarget(target: []const u8) []const u8 {
    const path = std.mem.sliceTo(target, '?');
    const room = std.mem.trim(u8, path[path_prefix.len..], "/");
    return if (room.len == 0) "default" else room;
}

fn respondStatus(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    try request.respond(body, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
            .{ .name = "cache-control", .value = "no-store" },
        },
    });
}

/// Answers a WebSocket request to `/_norsa/ws/<room>`: upgrades the
/// connection, registers the client, and pumps messages to the room until
/// the peer goes away. Returns false when the target is not a room (the
/// caller serves it as HTTP as usual); true when the connection has been
/// taken over — answered or upgraded — and must not return to the HTTP loop.
pub fn handleWebSocket(io: std.Io, request: *std.http.Server.Request, transport: auth.Transport) !bool {
    if (!isWsTarget(request.head.target)) return false;

    const key = switch (request.upgradeRequested()) {
        .websocket => |k| k orelse {
            try respondStatus(request, .bad_request, "Bad WebSocket handshake\n");
            return true;
        },
        .other => {
            try respondStatus(request, .bad_request, "Unsupported upgrade\n");
            return true;
        },
        .none => {
            try respondStatus(request, .upgrade_required, "Upgrade Required\n");
            return true;
        },
    };
    // Browsers send cookies on the handshake, so the session cookie would
    // ride along; the Origin gate is what stops another site from opening a
    // socket against this server with the visitor's credentials attached.
    if (!auth.originAllowedFor(request, transport)) {
        try respondStatus(request, .forbidden, "Forbidden\n");
        return true;
    }

    var socket = try request.respondWebSocket(.{ .key = key });

    const room = hub_allocator.dupe(u8, roomFromTarget(request.head.target)) catch return true;
    errdefer hub_allocator.free(room);
    const client = hub_allocator.create(Client) catch return true;
    errdefer hub_allocator.destroy(client);
    client.* = .{ .backend = .{ .std = socket }, .room = room };
    joinClient(io, client) catch return true;

    // The handshake waited in the connection's buffered writer until now.
    // Flushing only after the join means a client holding a 101 response is
    // already registered, so a message broadcast in this instant reaches it.
    try socket.flush();

    defer leaveClient(io, client);
    while (true) {
        // The returned slice points into the reader buffer and is invalid
        // after the next read, so the ping reply and the broadcast below
        // both complete before the loop comes back here.
        const message = socket.readSmallMessage() catch break;
        switch (message.opcode) {
            // std hands pings to the caller instead of answering them.
            .ping => client.send(io, message.data, .pong) catch break,
            .text => broadcast(io, client.room, .text, message.data),
            .binary => broadcast(io, client.room, .binary, message.data),
            else => {},
        }
    }
    return true;
}

/// httpz WebSocket handler for production rooms. The connection is registered
/// after the 101 reply is written (`afterInit`) so broadcasts cannot reach the
/// socket ahead of the handshake.
pub const HttpzHandler = struct {
    pub const Init = struct {
        io: std.Io,
        room: []const u8,
    };

    io: std.Io,
    conn: *websocket.Conn,
    room: []u8,
    client: ?*Client = null,

    pub fn init(conn: *websocket.Conn, ctx: Init) !HttpzHandler {
        const room = hub_allocator.dupe(u8, ctx.room) catch return error.OutOfMemory;
        return .{ .io = ctx.io, .conn = conn, .room = room };
    }

    pub fn afterInit(self: *HttpzHandler) !void {
        const client = hub_allocator.create(Client) catch return error.OutOfMemory;
        client.* = .{ .backend = .{ .httpz = self.conn }, .room = self.room };
        joinClient(self.io, client) catch {
            hub_allocator.destroy(client);
            return error.OutOfMemory;
        };
        self.client = client;
    }

    pub fn clientMessage(self: *HttpzHandler, data: []const u8, kind: websocket.MessageType) !void {
        if (self.client) |client| {
            broadcast(self.io, client.room, if (kind == .text) .text else .binary, data);
        }
    }

    pub fn close(self: *HttpzHandler) void {
        if (self.client) |client| {
            self.client = null;
            leaveClient(self.io, client);
        } else {
            hub_allocator.free(self.room);
        }
    }
};

test "room names come from the path after the prefix" {
    const cases = [_]struct { target: []const u8, room: []const u8 }{
        .{ .target = "/_norsa/ws", .room = "default" },
        .{ .target = "/_norsa/ws/", .room = "default" },
        .{ .target = "/_norsa/ws?via=nav", .room = "default" },
        .{ .target = "/_norsa/ws/chat/lobby", .room = "chat/lobby" },
        .{ .target = "/_norsa/ws/chat/lobby?via=nav", .room = "chat/lobby" },
        .{ .target = "/_norsa/ws/chat/lobby/", .room = "chat/lobby" },
    };
    for (cases) |case| {
        try std.testing.expect(isWsTarget(case.target));
        try std.testing.expectEqualStrings(case.room, roomFromTarget(case.target));
    }
    try std.testing.expect(!isWsTarget("/_norsa/wsfoo"));
    try std.testing.expect(!isWsTarget("/_norsa/query"));
    try std.testing.expect(!isWsTarget("/chat"));
}
