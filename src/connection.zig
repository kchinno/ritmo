//! Per-connection state machine driven by libxev.
//!
//! Each connection is a `Conn` struct that owns all I/O completions and
//! pacing state. The state machine mirrors wrk2's callback structure
//! (socket_writeable / socket_readable / response_complete) but uses
//! libxev's typed high-level API in place of ae(1).
//!
//! Coordinated-omission correction and pacing math (`usecToNextSend`) are
//! preserved verbatim from wrk2's `usec_to_next_send`.
//!
//! Threading: every `Conn` lives on the worker OS thread that owns the
//! `xev.Loop`. All writes to `Worker` aggregate counters happen on that
//! thread; the worker coordinator (calibration / rate-sampling / timeout
//! timers) reads them on the same thread, so no atomics are required.
//!
//! `Worker` is defined here (not in worker.zig) to avoid a circular import:
//! worker.zig imports connection.zig for `Conn`, so `Worker` must live in
//! connection.zig for `Conn` to hold a `*Worker` back-pointer.
const std = @import("std");
const posix = std.posix;
const xev = @import("xev");
const http = @import("http.zig");
const iface = @import("iface.zig");
const request = @import("request.zig");
const body_source = @import("body_source.zig");
const Histogram = @import("histogram.zig").Histogram;
const RateStats = @import("stats.zig").RateStats;

pub const MAX_LATENCY_US: i64 = iface.MAX_LATENCY_US;
pub const Errors = iface.Errors;

/// Process-wide stop flag. Set by SIGINT handler in main; polled in callbacks.
pub const StopFlag = std.atomic.Value(bool);

/// Per-worker body cursor: advances through the worker's assigned slice of the
/// pre-loaded BodyPool index and wraps within [pool_start, pool_end).
/// Lives on the worker stack frame; all connections on the worker share one
/// instance (safe because the libxev loop is single-threaded per worker).
pub const BodyCursor = struct {
    pool: *const body_source.BodyPool,
    pool_start: usize,
    pool_end: usize,
    cursor: usize,

    pub fn next(self: *BodyCursor) []const u8 {
        const idx = self.cursor;
        self.cursor += 1;
        if (self.cursor >= self.pool_end) self.cursor = self.pool_start;
        return self.pool.get(idx);
    }
};

/// Per-worker aggregate statistics — written by connection callbacks on the
/// worker thread, read by main after all threads join. No synchronization
/// needed because all writes happen on a single thread (the libxev loop).
pub const Worker = struct {
    latency_hist: Histogram,
    rate_stats: RateStats,
    request_count: u64 = 0,
    bytes_read: u64 = 0,
    errors: Errors = .{},
    gpa: std.mem.Allocator,
    connections: u64,

    pub fn init(gpa: std.mem.Allocator, connections: u64) !Worker {
        var w: Worker = .{
            .latency_hist = try Histogram.init(1, MAX_LATENCY_US, 3),
            .rate_stats = undefined,
            .gpa = gpa,
            .connections = connections,
        };
        errdefer w.latency_hist.deinit();
        w.rate_stats = try RateStats.init();
        return w;
    }

    pub fn deinit(w: *Worker) void {
        w.latency_hist.deinit();
        w.rate_stats.deinit();
    }
};

/// Parameters shared across all connections in a worker; set once before the
/// loop starts.
pub const Params = struct {
    address: std.net.Address,
    /// Pre-built request bytes used in body-less mode. Empty slice when
    /// body_source is set.
    request_bytes: []const u8,
    /// Requests per microsecond for this single connection.
    throughput_per_usec: f64,
    /// Per-connection pacing anchor (wrk2: time_us() in delayed_initial_connect).
    thread_start_us: u64,
    /// Monotonic µs after which the connection must stop sending.
    stop_at_us: u64,
    stop_flag: *const StopFlag,
    // ── JSONL mode ──────────────────────────────────────────────────────────
    method: iface.Method = .get,
    url: iface.Url = .{ .scheme = .http, .host = "", .port = 80, .path = "/" },
    headers: []const []const u8 = &.{},
    /// Non-null in JSONL mode. Shared cursor into the pre-loaded BodyPool;
    /// safe because the libxev loop is single-threaded per worker.
    body_cursor: ?*BodyCursor = null,
};

/// Full per-connection state: libxev completions, TCP socket, pacing state,
/// read/write buffers, HTTP parser, statistics, and shared parameters.
///
/// Must be heap-allocated (or in a stable slice) before the loop starts —
/// libxev callbacks hold raw `*Conn` pointers.
pub const Conn = struct {
    // ── libxev completions (one per in-flight operation) ──────────────────
    c_connect: xev.Completion = .{},
    c_timer: xev.Completion = .{},
    c_write: xev.Completion = .{},
    c_read: xev.Completion = .{},
    c_close: xev.Completion = .{},

    // ── TCP socket ─────────────────────────────────────────────────────────
    tcp: xev.TCP = undefined, // valid after connect succeeds

    // ── CO-corrected pacing state (mirrors wrk2 connection fields) ─────────
    complete: u64 = 0,
    batch_start_complete: u64 = 0,
    caught_up: bool = true,
    catch_up_start_time: u64 = 0,
    complete_at_catch_up_start: u64 = 0,

    // ── Write state ────────────────────────────────────────────────────────
    written: usize = 0,
    /// Slice of bytes to send for the current request. Points into
    /// params.request_bytes (body-less mode) or send_buf (JSONL mode).
    current_send: []const u8 = &.{},
    /// Per-connection buffer for formatting JSONL requests. Allocated by the
    /// worker before the loop starts; empty in body-less mode.
    send_buf: []u8 = &.{},

    // ── Read / parse state ─────────────────────────────────────────────────
    read_buf: [8192]u8 = undefined,
    parser_scratch: [8192]u8 = undefined,
    parser: http.ResponseParser = undefined, // init'd in startConnect

    // ── Shared parameters ──────────────────────────────────────────────────
    params: Params,

    // ── Back-pointer to the owning worker (aggregates written here directly)
    worker: *Worker,

    /// Monotonic µs at which the most recent request write began.
    /// 0 until the first send; overwritten on each send (not reset).
    /// Read by the timeout sweep on the same thread — no atomic needed.
    last_send_us: u64 = 0,

    // ── Back-pointer to the running loop ──────────────────────────────────
    loop: *xev.Loop,

    // ── Internal flag: true between close and reconnect ───────────────────
    closing: bool = false,

    // ── Initiates the first (or a reconnect) TCP connect ──────────────────
    pub fn startConnect(self: *Conn) void {
        self.parser = http.ResponseParser.init(&self.parser_scratch);
        self.written = 0;
        self.closing = false;

        self.tcp = xev.TCP.init(self.params.address) catch {
            self.worker.errors.connect += 1;
            self.scheduleReconnect();
            return;
        };
        self.tcp.connect(
            self.loop,
            &self.c_connect,
            self.params.address,
            Conn,
            self,
            onConnect,
        );
    }

    fn onConnect(
        self_: ?*Conn,
        l: *xev.Loop,
        _: *xev.Completion,
        socket: xev.TCP,
        r: xev.ConnectError!void,
    ) xev.CallbackAction {
        const self = self_.?;
        _ = l;
        r catch {
            self.worker.errors.connect += 1;
            posix.close(socket.fd);
            self.scheduleReconnect();
            return .disarm;
        };
        enableNoDelay(socket.fd);
        self.tcp = socket;
        self.schedulePace();
        return .disarm;
    }

    // ── Pacing timer → send ────────────────────────────────────────────────

    fn schedulePace(self: *Conn) void {
        if (self.shouldStop()) {
            self.startClose();
            return;
        }
        const now = nowUs();
        const wait_us = usecToNextSend(
            now,
            self.params.thread_start_us,
            self.complete,
            self.params.throughput_per_usec,
            self.params.throughput_per_usec * 2.0,
            &self.caught_up,
            &self.catch_up_start_time,
            &self.complete_at_catch_up_start,
        );
        if (wait_us == 0) {
            self.startSend();
            return;
        }
        // Round up to milliseconds for the libxev timer.
        const wait_ms: u64 = (wait_us + 999) / 1000;
        var t = xev.Timer.init() catch {
            self.startSend();
            return;
        };
        t.run(self.loop, &self.c_timer, wait_ms, Conn, self, onPaceTimer);
    }

    fn onPaceTimer(
        self_: ?*Conn,
        _: *xev.Loop,
        _: *xev.Completion,
        r: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const self = self_.?;
        r catch {
            // Canceled — stop.
            self.startClose();
            return .disarm;
        };
        if (self.shouldStop()) {
            self.startClose();
            return .disarm;
        }
        self.startSend();
        return .disarm;
    }

    // ── Write the HTTP request ─────────────────────────────────────────────

    fn startSend(self: *Conn) void {
        self.batch_start_complete = self.complete;
        self.last_send_us = nowUs();
        self.written = 0;
        if (self.params.body_cursor) |cursor| {
            const body = cursor.next();
            var w: std.Io.Writer = .fixed(self.send_buf);
            request.format(&w, self.params.method, self.params.url, self.params.headers, body) catch {
                self.worker.errors.write += 1;
                self.startClose();
                return;
            };
            self.current_send = w.buffered();
        } else {
            self.current_send = self.params.request_bytes;
        }
        self.doWrite();
    }

    fn doWrite(self: *Conn) void {
        const remaining = self.current_send[self.written..];
        self.tcp.write(self.loop, &self.c_write, .{ .slice = remaining }, Conn, self, onWrite);
    }

    fn onWrite(
        self_: ?*Conn,
        _: *xev.Loop,
        _: *xev.Completion,
        socket: xev.TCP,
        _: xev.WriteBuffer,
        r: xev.WriteError!usize,
    ) xev.CallbackAction {
        const self = self_.?;
        _ = socket;
        const n = r catch {
            self.worker.errors.write += 1;
            self.startClose();
            return .disarm;
        };
        self.written += n;
        if (self.written < self.current_send.len) {
            self.doWrite();
            return .disarm;
        }
        // Fully sent — begin reading the response.
        self.parser.reset();
        self.startRead();
        return .disarm;
    }

    // ── Read and parse the HTTP response ──────────────────────────────────

    fn startRead(self: *Conn) void {
        self.tcp.read(self.loop, &self.c_read, .{ .slice = &self.read_buf }, Conn, self, onRead);
    }

    // Record CO-corrected latency and increment counters for one completed response.
    fn recordComplete(self: *Conn, info: iface.Complete) void {
        self.worker.bytes_read += info.bytes_consumed;
        if (info.status > 399) self.worker.errors.status += 1;
        const now_done = nowUs();
        const expected_start = self.params.thread_start_us +
            @as(u64, @intFromFloat(
            @as(f64, @floatFromInt(self.batch_start_complete)) /
                self.params.throughput_per_usec,
        ));
        if (now_done < expected_start) {
            std.debug.panic("negative latency: now_done={d} expected_start={d} batch_start_complete={d} throughput_per_usec={d}", .{
                now_done, expected_start, self.batch_start_complete, self.params.throughput_per_usec,
            });
        }
        _ = self.worker.latency_hist.recordValue(@intCast(@max(1, now_done - expected_start)));
        self.complete += 1;
        self.worker.request_count += 1;
    }

    fn onRead(
        self_: ?*Conn,
        _: *xev.Loop,
        _: *xev.Completion,
        socket: xev.TCP,
        buf: xev.ReadBuffer,
        r: xev.ReadError!usize,
    ) xev.CallbackAction {
        const self = self_.?;
        _ = socket;
        const n = r catch |err| switch (err) {
            error.EOF => {
                switch (self.parser.eof()) {
                    .complete => |info| {
                        // Body bytes were already counted by prior .needs_more chunks;
                        // eof() returns the total body, so pass 0 to avoid double-count.
                        self.recordComplete(.{ .status = info.status, .keep_alive = info.keep_alive, .bytes_consumed = 0 });
                        self.startClose();
                    },
                    .invalid => {
                        self.worker.errors.read += 1;
                        self.startClose();
                    },
                    .needs_more => unreachable,
                }
                return .disarm;
            },
            else => {
                self.worker.errors.read += 1;
                self.startClose();
                return .disarm;
            },
        };
        if (n == 0) {
            self.startClose();
            return .disarm;
        }

        const chunk = buf.slice[0..n];
        switch (self.parser.feed(chunk)) {
            .needs_more => {
                self.worker.bytes_read += n;
                self.startRead();
            },
            .complete => |info| {
                self.recordComplete(info);
                if (!info.keep_alive or self.shouldStop()) {
                    self.startClose();
                } else {
                    self.schedulePace();
                }
            },
            .invalid => {
                self.worker.errors.read += 1;
                self.startClose();
            },
        }
        return .disarm;
    }

    // ── Close and optionally reconnect ────────────────────────────────────

    fn startClose(self: *Conn) void {
        if (self.closing) return;
        self.closing = true;
        self.tcp.close(self.loop, &self.c_close, Conn, self, onClose);
    }

    fn onClose(
        self_: ?*Conn,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.TCP,
        _: xev.CloseError!void,
    ) xev.CallbackAction {
        const self = self_.?;
        self.closing = false;
        if (!self.shouldStop()) {
            self.startConnect();
        }
        // If stopped, nothing more is queued and the loop will drain.
        return .disarm;
    }

    fn scheduleReconnect(self: *Conn) void {
        if (self.shouldStop()) return;
        var t = xev.Timer.init() catch return;
        t.run(self.loop, &self.c_timer, 10, Conn, self, onReconnectTimer);
    }

    fn onReconnectTimer(
        self_: ?*Conn,
        _: *xev.Loop,
        _: *xev.Completion,
        _: xev.Timer.RunError!void,
    ) xev.CallbackAction {
        const self = self_.?;
        if (!self.shouldStop()) self.startConnect();
        return .disarm;
    }

    fn shouldStop(self: *const Conn) bool {
        return nowUs() >= self.params.stop_at_us or
            self.params.stop_flag.load(.monotonic);
    }
};

// ── Helpers ────────────────────────────────────────────────────────────────

/// Monotonic clock in microseconds. Uses POSIX clock_gettime (CLOCK_MONOTONIC).
pub fn nowUs() u64 {
    const ts = posix.clock_gettime(.MONOTONIC) catch return 0;
    const s: u64 = @intCast(ts.sec);
    const ns: u64 = @intCast(ts.nsec);
    return s * 1_000_000 + ns / 1_000;
}

fn enableNoDelay(fd: posix.socket_t) void {
    const enabled: c_int = 1;
    posix.setsockopt(
        fd,
        posix.IPPROTO.TCP,
        posix.TCP.NODELAY,
        std.mem.asBytes(&enabled),
    ) catch {};
}

/// CO-corrected pacing (verbatim from wrk2 usec_to_next_send).
/// Returns microseconds to wait before the next send; 0 means send now.
pub fn usecToNextSend(
    now: u64,
    thread_start_us: u64,
    complete: u64,
    throughput_per_usec: f64,
    catch_up_throughput: f64,
    caught_up: *bool,
    catch_up_start_time: *u64,
    complete_at_catch_up_start: *u64,
) u64 {
    const complete_f: f64 = @floatFromInt(complete);
    var next_start: u64 = thread_start_us +
        @as(u64, @intFromFloat(complete_f / throughput_per_usec));

    if (next_start > now) {
        caught_up.* = true;
        return next_start - now;
    }

    if (caught_up.*) {
        caught_up.* = false;
        catch_up_start_time.* = now;
        complete_at_catch_up_start.* = complete;
    }
    const csince: f64 = @floatFromInt(complete - complete_at_catch_up_start.*);
    next_start = catch_up_start_time.* +
        @as(u64, @intFromFloat(csince / catch_up_throughput));
    return if (next_start > now) next_start - now else 0;
}

test "usecToNextSend on-pace returns wait, behind returns 0" {
    var caught_up = true;
    var catch_up_start_time: u64 = 0;
    var complete_at_catch_up_start: u64 = 0;
    const tp: f64 = 0.001;

    // 0 complete, now > thread_start → behind → 0 wait
    try std.testing.expectEqual(@as(u64, 0), usecToNextSend(
        1_000_000, 500_000, 0, tp, tp * 2.0,
        &caught_up, &catch_up_start_time, &complete_at_catch_up_start,
    ));

    // 10 complete at 0.001 req/us → ideal next = thread_start + 10_000.
    // now = thread_start + 5_000 → wait 5_000.
    caught_up = true;
    try std.testing.expectEqual(@as(u64, 5_000), usecToNextSend(
        1_005_000, 1_000_000, 10, tp, tp * 2.0,
        &caught_up, &catch_up_start_time, &complete_at_catch_up_start,
    ));
}
