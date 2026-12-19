//! A bounded worker pool for connection serving, shared by `ns dev` and
//! `ns serve`.
//!
//! Workers serve one unit of work at a time. A unit is one request on a
//! connection, not the whole connection: when the handler answers
//! `.again` (keep-alive: more requests may follow on this connection),
//! the job goes back on the requeue lane and any worker may take its
//! next request. That lets a fixed worker set multiplex many keep-alive
//! connections instead of one worker getting pinned to one idle socket.
//!
//! Two lanes feed the workers, alternating fairly when both are busy:
//! the fresh lane is bounded (`submit` blocks the accept loop when full,
//! the backpressure signal), the requeue lane is unbounded (it holds
//! only connections that already exist) and never blocks a worker.
//!
//! The pool is process-lifetime: workers are detached and `shutdown`
//! only flags them to finish queued work and exit when idle — it never
//! joins or frees, because a worker may sit in a keep-alive read when
//! the listener closes, and the process exits right after in that case.

const std = @import("std");

/// Workers in a default pool: one per CPU, bounded so a huge host does
/// not drown the database pool in idle connections. The server blocks on
/// socket reads, so more workers than cores only adds scheduling overhead:
/// a 4-thread machine with 16 workers spent most of its time switching
/// between runnable threads instead of serving requests.
pub fn defaultWorkerCount() usize {
    const cpus = std.Thread.getCpuCount() catch 4;
    return std.math.clamp(cpus, 1, 64);
}

/// Fresh-lane capacity for a default pool of `workers` threads.
pub fn defaultQueueCapacity(workers: usize) usize {
    return std.math.clamp(workers * 16, 64, 1024);
}

/// What a handler decided after one unit of work: serve this job's next
/// unit (`again`, requeued) or release it (`done`, job already freed by
/// the handler).
pub const Step = enum { again, done };

pub fn Pool(
    comptime Ctx: type,
    comptime Job: type,
    comptime handle: fn (*Ctx, *Job) Step,
) type {
    return struct {
        io: std.Io,
        ctx: *Ctx,
        mutex: std.Io.Mutex = .init,
        not_empty: std.Io.Condition = .init,
        not_full: std.Io.Condition = .init,
        fresh: []*Job,
        fresh_head: usize = 0,
        fresh_tail: usize = 0,
        fresh_count: usize = 0,
        again: std.ArrayList(*Job) = .empty,
        again_head: usize = 0,
        prefer_again: bool = false,
        stopped: bool = false,

        const Self = @This();

        /// Starts `worker_count` detached workers draining both lanes.
        pub fn init(io: std.Io, ctx: *Ctx, worker_count: usize, queue_capacity: usize) !*Self {
            const a = std.heap.page_allocator;
            const self = try a.create(Self);
            errdefer a.destroy(self);
            self.* = .{
                .io = io,
                .ctx = ctx,
                .fresh = try a.alloc(*Job, @max(queue_capacity, 1)),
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

        /// Queues one accepted job, blocking while the fresh lane is full.
        pub fn submit(self: *Self, job: *Job) !void {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            while (self.fresh_count == self.fresh.len and !self.stopped) {
                self.not_full.wait(self.io, &self.mutex) catch {};
            }
            if (self.stopped) return error.ShuttingDown;
            self.fresh[self.fresh_tail] = job;
            self.fresh_tail = (self.fresh_tail + 1) % self.fresh.len;
            self.fresh_count += 1;
            self.not_empty.signal(self.io);
        }

        /// Asks workers to exit once the lanes are drained. Detached on
        /// purpose (see the module note): never joined, never freed.
        pub fn shutdown(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            self.stopped = true;
            self.not_empty.broadcast(self.io);
            self.not_full.broadcast(self.io);
            self.mutex.unlock(self.io);
        }

        fn takeNext(self: *Self) ?*Job {
            // Caller holds the mutex.
            const have_fresh = self.fresh_count > 0;
            const have_again = self.again_head < self.again.items.len;
            if (!have_fresh and !have_again) return null;
            const take_again = have_again and (!have_fresh or self.prefer_again);
            self.prefer_again = !self.prefer_again;
            if (take_again) {
                const job = self.again.items[self.again_head];
                self.again_head += 1;
                if (self.again_head == self.again.items.len) {
                    self.again.clearRetainingCapacity();
                    self.again_head = 0;
                }
                return job;
            }
            const job = self.fresh[self.fresh_head];
            self.fresh_head = (self.fresh_head + 1) % self.fresh.len;
            self.fresh_count -= 1;
            self.not_full.signal(self.io);
            return job;
        }

        fn workerMain(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            while (true) {
                var job = self.takeNext();
                while (job == null and !self.stopped) {
                    self.not_empty.wait(self.io, &self.mutex) catch {};
                    job = self.takeNext();
                }
                if (job == null) break; // stopped and drained
                self.mutex.unlock(self.io);

                const step = handle(self.ctx, job.?);

                // Requeue and take the next job under one lock: keep-alive
                // requests otherwise pay a second lock and wake per request.
                self.mutex.lockUncancelable(self.io);
                if (step == .again) {
                    self.again.append(std.heap.page_allocator, job.?) catch {};
                    self.not_empty.signal(self.io);
                }
            }
            self.mutex.unlock(self.io);
        }
    };
}
