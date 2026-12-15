//! A bounded worker pool for connection serving, shared by `ns dev` and
//! `ns serve`.
//!
//! The accept loop hands each accepted stream to the pool; a fixed set of
//! worker threads runs the connection handler. Replacing thread-per-
//! connection bounds memory and thread count under load: past the queue
//! capacity, `submit` blocks the accept loop (backpressure) instead of
//! spawning unbounded threads.
//!
//! The pool is process-lifetime: workers are detached and `shutdown` only
//! flags them to finish queued work and exit when idle — it never joins or
//! frees, because a worker may sit in a keep-alive read when the listener
//! closes, and the process exits right after in that case anyway.

const std = @import("std");

/// Workers in a default pool: scales with the machine, bounded so a huge
/// host does not drown the database pool in idle connections.
pub fn defaultWorkerCount() usize {
    const cpus = std.Thread.getCpuCount() catch 4;
    return std.math.clamp(cpus * 4, 8, 64);
}

/// Queue capacity for a default pool of `workers` threads.
pub fn defaultQueueCapacity(workers: usize) usize {
    return std.math.clamp(workers * 16, 64, 1024);
}

pub fn Pool(comptime Ctx: type, comptime handle: fn (*Ctx, std.Io.net.Stream) void) type {
    return struct {
        io: std.Io,
        ctx: *Ctx,
        mutex: std.Io.Mutex = .init,
        not_empty: std.Io.Condition = .init,
        not_full: std.Io.Condition = .init,
        queue: []std.Io.net.Stream,
        head: usize = 0,
        tail: usize = 0,
        count: usize = 0,
        stopped: bool = false,

        const Self = @This();

        /// Starts `worker_count` detached workers draining a bounded queue.
        pub fn init(io: std.Io, ctx: *Ctx, worker_count: usize, queue_capacity: usize) !*Self {
            const a = std.heap.page_allocator;
            const self = try a.create(Self);
            errdefer a.destroy(self);
            self.* = .{
                .io = io,
                .ctx = ctx,
                .queue = try a.alloc(std.Io.net.Stream, @max(queue_capacity, 1)),
            };
            var spawned: usize = 0;
            while (spawned < worker_count) : (spawned += 1) {
                const thread = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
                    if (spawned == 0) return err;
                    break;
                };
                thread.detach();
            }
            return self;
        }

        /// Queues one accepted stream, blocking while the queue is full.
        pub fn submit(self: *Self, stream: std.Io.net.Stream) !void {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            while (self.count == self.queue.len and !self.stopped) {
                self.not_full.wait(self.io, &self.mutex) catch {};
            }
            if (self.stopped) return error.ShuttingDown;
            self.queue[self.tail] = stream;
            self.tail = (self.tail + 1) % self.queue.len;
            self.count += 1;
            self.not_empty.signal(self.io);
        }

        /// Asks workers to exit once the queue is drained. Detached on
        /// purpose (see the module note): never joined, never freed.
        pub fn shutdown(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopped = true;
            self.not_empty.broadcast(self.io);
            self.not_full.broadcast(self.io);
            self.mutex.unlock(self.io);
        }

        fn workerMain(self: *Self) void {
            while (true) {
                self.mutex.lock(self.io) catch continue;
                while (self.count == 0 and !self.stopped) {
                    self.not_empty.wait(self.io, &self.mutex) catch {};
                }
                if (self.count == 0 and self.stopped) {
                    self.mutex.unlock(self.io);
                    return;
                }
                const stream = self.queue[self.head];
                self.head = (self.head + 1) % self.queue.len;
                self.count -= 1;
                self.not_full.signal(self.io);
                self.mutex.unlock(self.io);

                handle(self.ctx, stream);
            }
        }
    };
}
