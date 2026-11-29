//! Batching for the export pipeline: a bounded queue drained by one
//! `io.concurrent` task, with the OTel batch processor defaults and
//! behaviour (sdk/trace/batch_span_processor.go). `Batcher` is generic
//! over the queued item, so the log pipeline reuses it;
//! `BatchSpanProcessor` is the span processor built on it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Context = @import("../context.zig").Context;
const deadline_mod = @import("deadline.zig");
const Deadline = deadline_mod.Deadline;
const proc_mod = @import("processor.zig");
const ExportError = proc_mod.ExportError;
const SpanData = @import("span.zig").SpanData;

/// Batch settings. The defaults are the OpenTelemetry defaults, which
/// `OTEL_BSP_*` and `OTEL_BLRP_*` describe.
pub const Config = struct {
    /// Items queued beyond this are dropped and counted.
    max_queue_size: usize = 2048,
    /// The most items one export carries.
    max_export_batch_size: usize = 512,
    /// The longest an item waits before the next export.
    schedule_delay: Io.Duration = .fromMilliseconds(5000),
    /// Bounds each export.
    export_timeout: Io.Duration = .fromMilliseconds(30000),
    /// What a full queue drops. Either way the drop is counted.
    overflow: Overflow = .drop_newest,

    pub const Overflow = enum {
        /// Drop the item being queued, as Go's batch span processor does.
        drop_newest,
        /// Drop the oldest queued item to make room, as Go's batch log
        /// processor does.
        drop_oldest,
    };
};

/// Why `Batcher.create` failed.
pub const CreateError = Allocator.Error || Io.ConcurrentError;

/// A bounded queue of `T` with one background task that exports it in
/// batches: when a full batch is queued, when the schedule delay passes,
/// on `forceFlush` and on `shutdown`.
pub fn Batcher(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Where batches go, and how a dropped or exported item is freed.
        pub const Sink = struct {
            ptr: *anyopaque,
            /// Exports a batch. The items are valid only during the call.
            exportFn: *const fn (ptr: *anyopaque, items: []const T, deadline: Deadline) ExportError!void,
            /// Frees one item once it has been exported or dropped.
            releaseFn: *const fn (ptr: *anyopaque, item: T) void,
        };

        gpa: Allocator,
        io: Io,
        config: Config,
        sink: Sink,
        on_error: proc_mod.ErrorHandler,
        component: []const u8,

        mutex: Io.Mutex = .init,
        /// Signals the worker: a full batch, a flush or shutdown.
        work: Io.Condition = .init,
        /// Signals flushers: a flush finished.
        idle: Io.Condition = .init,
        ring: []T,
        head: usize = 0,
        len: usize = 0,
        batch: []T,
        flush_requested: u64 = 0,
        flush_completed: u64 = 0,
        active_flushers: usize = 0,
        stopping: bool = false,
        dropped: std.atomic.Value(u64) = .init(0),
        /// How many batch exports have failed, and the latest failure. A
        /// flush or shutdown compares the count before and after, so it
        /// reports a batch that failed while it ran.
        failures: u64 = 0,
        last_failure: ExportError = error.ExportFailed,

        /// Set by `shutdown` before it cancels the worker.
        giving_up: std.atomic.Value(bool) = .init(false),
        worker: Io.Future(void) = undefined,
        worker_done: Io.Event = .unset,
        shutdown_done: Io.Event = .unset,
        shutdown_result: ?ExportError = null,

        /// Starts the background task. `component` names the batcher in
        /// error reports and must outlive it.
        pub fn create(gpa: Allocator, io: Io, config: Config, sink: Sink, on_error: proc_mod.ErrorHandler, component: []const u8) CreateError!*Self {
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const ring = try gpa.alloc(T, @max(config.max_queue_size, 1));
            errdefer gpa.free(ring);
            const batch = try gpa.alloc(T, @max(config.max_export_batch_size, 1));
            errdefer gpa.free(batch);
            self.* = .{
                .gpa = gpa,
                .io = io,
                .config = config,
                .sink = sink,
                .on_error = on_error,
                .component = component,
                .ring = ring,
                .batch = batch,
            };
            self.worker = try io.concurrent(run, .{self});
            return self;
        }

        /// Shuts down if that has not happened, then frees the batcher.
        pub fn destroy(self: *Self) void {
            self.shutdown(deadline_mod.after(self.io, .zero)) catch {};
            self.gpa.free(self.ring);
            self.gpa.free(self.batch);
            self.gpa.destroy(self);
        }

        /// Queues an item. A full queue drops it, or the oldest queued
        /// item under `.drop_oldest`, and counts the drop.
        /// After shutdown the item is released without counting. Never
        /// blocks on the exporter.
        pub fn enqueue(self: *Self, item: T) void {
            self.mutex.lockUncancelable(self.io);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                self.sink.releaseFn(self.sink.ptr, item);
                return;
            }
            if (self.len == self.ring.len) {
                var dropped = item;
                if (self.config.overflow == .drop_oldest) {
                    // The tail slot of a full ring is the head slot.
                    dropped = self.ring[self.head];
                    self.ring[self.head] = item;
                    self.head = (self.head + 1) % self.ring.len;
                }
                self.mutex.unlock(self.io);
                _ = self.dropped.fetchAdd(1, .monotonic);
                self.sink.releaseFn(self.sink.ptr, dropped);
                return;
            }
            self.ring[(self.head + self.len) % self.ring.len] = item;
            self.len += 1;
            const full = self.len >= self.batch.len;
            self.mutex.unlock(self.io);
            if (full) self.work.signal(self.io);
        }

        /// The number of items dropped because the queue was full.
        pub fn droppedCount(self: *const Self) u64 {
            return self.dropped.load(.monotonic);
        }

        /// Exports everything queued, in batches, and waits for it until
        /// `deadline`. Each batch exports under `config.export_timeout`,
        /// so a timed-out flush does not drop batches still queued. A
        /// flush after shutdown is a no-op, as in Go.
        ///
        /// A batch export that fails while the flush waits is the flush's
        /// result, whoever started that export. The error handler still
        /// receives each failure.
        pub fn forceFlush(self: *Self, deadline: Deadline) ExportError!void {
            self.mutex.lock(self.io) catch return error.Canceled;
            defer self.mutex.unlock(self.io);
            if (self.stopping) return;
            const failures_before = self.failures;
            self.flush_requested += 1;
            const want = self.flush_requested;
            self.active_flushers += 1;
            defer {
                self.active_flushers -= 1;
                if (self.active_flushers == 0 and self.flush_completed < self.flush_requested) {
                    self.flush_completed = self.flush_requested;
                }
            }
            self.work.signal(self.io);
            while (self.flush_completed < want) {
                self.idle.waitTimeout(self.io, &self.mutex, deadline_mod.timeout(deadline)) catch |err| switch (err) {
                    error.Timeout => return error.Timeout,
                    error.Canceled => return error.Canceled,
                };
            }
            if (self.failures != failures_before) return self.last_failure;
        }

        /// Stops accepting items, exports what is queued, and stops the
        /// task. When `deadline` passes first, the task is canceled, the
        /// rest of the queue is released, and the result is
        /// `error.Timeout`. A batch export that fails while the queue
        /// drains is the result otherwise. Later calls wait for the first
        /// and return its result.
        pub fn shutdown(self: *Self, deadline: Deadline) ExportError!void {
            self.mutex.lockUncancelable(self.io);
            const first = !self.stopping;
            self.stopping = true;
            const failures_before = self.failures;
            self.mutex.unlock(self.io);
            if (!first) {
                self.shutdown_done.waitTimeout(self.io, deadline_mod.timeout(deadline)) catch |err| switch (err) {
                    error.Timeout => return error.Timeout,
                    error.Canceled => return error.Canceled,
                };
                if (self.shutdown_result) |err| return err;
                return;
            }
            self.work.signal(self.io);
            var result: ?ExportError = null;
            if (self.worker_done.waitTimeout(self.io, deadline_mod.timeout(deadline))) |_| {
                self.worker.await(self.io);
            } else |err| {
                result = switch (err) {
                    error.Timeout => error.Timeout,
                    error.Canceled => error.Canceled,
                };
                self.giving_up.store(true, .release);
                self.worker.cancel(self.io);
            }
            // A canceled task can leave items behind.
            self.mutex.lockUncancelable(self.io);
            while (self.len > 0) {
                const item = self.ring[self.head];
                self.head = (self.head + 1) % self.ring.len;
                self.len -= 1;
                self.sink.releaseFn(self.sink.ptr, item);
            }
            // Wake any flusher; nothing more will be exported.
            self.flush_completed = self.flush_requested;
            if (result == null and self.failures != failures_before) result = self.last_failure;
            self.mutex.unlock(self.io);
            self.idle.broadcast(self.io);
            self.shutdown_result = result;
            self.shutdown_done.set(self.io);
            if (result) |err| return err;
        }

        fn run(self: *Self) void {
            defer self.worker_done.set(self.io);
            const io = self.io;
            var next_export = deadline_mod.after(io, self.config.schedule_delay);
            while (true) {
                self.mutex.lock(io) catch return;
                while (self.len < self.batch.len and self.flush_completed == self.flush_requested and !self.stopping) {
                    self.work.waitTimeout(io, &self.mutex, deadline_mod.timeout(next_export)) catch |err| switch (err) {
                        error.Timeout => break,
                        error.Canceled => {
                            self.mutex.unlock(io);
                            return;
                        },
                    };
                }
                const flushing = self.flush_completed != self.flush_requested;
                const flush_target = self.flush_requested;
                const n = @min(self.len, self.batch.len);
                for (self.batch[0..n]) |*slot| {
                    slot.* = self.ring[self.head];
                    self.head = (self.head + 1) % self.ring.len;
                }
                self.len -= n;
                self.mutex.unlock(io);

                var failure: ?ExportError = null;
                if (n > 0) {
                    const export_deadline = deadline_mod.after(io, self.config.export_timeout);
                    const outcome = self.sink.exportFn(self.sink.ptr, self.batch[0..n], export_deadline);
                    for (self.batch[0..n]) |item| self.sink.releaseFn(self.sink.ptr, item);
                    if (outcome) |_| {} else |err| {
                        // Shutdown cancels this task when it gives up
                        // waiting, and the export in progress then ends
                        // with Canceled. That is the one case to stop on.
                        if (err == error.Canceled and self.giving_up.load(.acquire)) return;
                        // Any other error, including a Canceled the
                        // exporter reports on its own, loses this batch
                        // only. The task goes on with the next one.
                        self.on_error.handle(self.component, err, "exporting a batch failed");
                        failure = if (err == error.Canceled) error.ExportFailed else err;
                    }
                }
                next_export = deadline_mod.after(io, self.config.schedule_delay);

                self.mutex.lockUncancelable(io);
                // Counted before a flusher is woken, so the flush that
                // waited on this batch sees the failure.
                if (failure) |err| {
                    self.failures += 1;
                    self.last_failure = err;
                }
                const empty = self.len == 0;
                const stop = self.stopping and empty;
                if (empty and flushing) {
                    self.flush_completed = flush_target;
                }
                self.mutex.unlock(io);
                if (empty and flushing) self.idle.broadcast(io);
                if (stop) return;
            }
        }
    };
}

/// Exports sampled spans in batches through an exporter, which it shuts
/// down with itself.
pub const BatchSpanProcessor = struct {
    batcher: *Batcher(*const SpanData),
    exporter: proc_mod.SpanExporter,
    gpa: Allocator,
    io: Io,
    is_shutdown: std.atomic.Value(bool) = .init(false),
    shutdown_done: Io.Event = .unset,
    shutdown_result: ?ExportError = null,

    pub const Options = struct {
        config: Config = .{},
        on_error: proc_mod.ErrorHandler = .ignore,
    };

    /// Starts the processor's background task.
    pub fn create(gpa: Allocator, io: Io, exporter: proc_mod.SpanExporter, options: Options) CreateError!*BatchSpanProcessor {
        const self = try gpa.create(BatchSpanProcessor);
        errdefer gpa.destroy(self);
        self.* = .{ .batcher = undefined, .exporter = exporter, .gpa = gpa, .io = io };
        self.batcher = try .create(gpa, io, options.config, .{
            .ptr = self,
            .exportFn = exportBatch,
            .releaseFn = releaseSpan,
        }, options.on_error, "batch span processor");
        return self;
    }

    /// Frees the processor, shutting it down first if needed.
    pub fn destroy(self: *BatchSpanProcessor) void {
        self.batcher.destroy();
        self.gpa.destroy(self);
    }

    /// The processor interface. The processor must outlive the provider.
    pub fn processor(self: *BatchSpanProcessor) proc_mod.SpanProcessor {
        return .{ .ptr = self, .vtable = &.{ .onStart = onStart, .onEnd = onEnd, .forceFlush = forceFlush, .shutdown = shutdown } };
    }

    /// The number of spans dropped because the queue was full.
    pub fn droppedCount(self: *const BatchSpanProcessor) u64 {
        return self.batcher.droppedCount();
    }

    fn onStart(_: *anyopaque, _: Context, _: *SpanData) void {}

    fn onEnd(ptr: *anyopaque, span: *const SpanData) void {
        const self: *BatchSpanProcessor = @ptrCast(@alignCast(ptr));
        if (!span.span_context.isSampled()) return;
        span.retain();
        self.batcher.enqueue(span);
    }

    fn forceFlush(ptr: *anyopaque, deadline: Deadline) ExportError!void {
        const self: *BatchSpanProcessor = @ptrCast(@alignCast(ptr));
        return self.batcher.forceFlush(deadline);
    }

    /// Exports everything queued, then shuts the exporter down, all under
    /// `deadline`. Concurrent and later callers wait for the first shutdown
    /// to finish and return its result, so the exporter is shut down once.
    fn shutdown(ptr: *anyopaque, deadline: Deadline) ExportError!void {
        const self: *BatchSpanProcessor = @ptrCast(@alignCast(ptr));
        if (self.is_shutdown.swap(true, .acq_rel)) {
            self.shutdown_done.waitTimeout(self.io, deadline_mod.timeout(deadline)) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
            if (self.shutdown_result) |err| return err;
            return;
        }
        const drained = self.batcher.shutdown(deadline);
        const closed = self.exporter.shutdown(deadline);
        var result: ?ExportError = null;
        drained catch |err| {
            result = err;
        };
        if (result == null) closed catch |err| {
            result = err;
        };
        self.shutdown_result = result;
        self.shutdown_done.set(self.io);
        if (result) |err| return err;
    }

    fn exportBatch(ptr: *anyopaque, spans: []const *const SpanData, deadline: Deadline) ExportError!void {
        const self: *BatchSpanProcessor = @ptrCast(@alignCast(ptr));
        return self.exporter.exportSpans(spans, deadline);
    }

    fn releaseSpan(_: *anyopaque, span: *const SpanData) void {
        span.release();
    }
};

test {
    _ = @import("batch_test.zig");
}
