//! Per-OS-thread worker. Creates one `xev.Loop`, spawns all connections, and
//! runs three housekeeping timers (calibration, rate sampling, timeout sweep)
//! that mirror wrk2's time-event callbacks.
//!
//! Architecture: one OS thread per worker, one xev.Loop per OS thread.
//! All per-connection state lives on that thread — no cross-thread sharing.
//! Connection callbacks write directly to the worker's aggregate fields
//! (`latency_hist`, `request_count`, `bytes_read`, `errors`) on the worker
//! thread. `main` reads them safely after `std.Thread.join` — no `collect()`
//! step needed.
const std = @import("std");
const xev = @import("xev");
const connection = @import("connection.zig");
const Conn = connection.Conn;
const iface = @import("iface.zig");
const body_source = @import("body_source.zig");

pub const CALIBRATE_DELAY_MS: u64 = 10_000;
pub const CONNECT_STAGGER_MS: u64 = 5;
pub const TIMEOUT_INTERVAL_MS: u64 = 2_000;

// ── Worker aggregate struct ────────────────────────────────────────────────
// Defined in connection.zig to avoid a circular import; re-exported here so
// callers that only import worker.zig can still reference `worker.Worker`.

pub const Worker = connection.Worker;

// ── Run parameters ────────────────────────────────────────────────────────

pub const RunParams = struct {
    gpa: std.mem.Allocator,
    address: std.net.Address,
    /// Pre-built request bytes used in body-less mode. Pass &.{} in JSONL mode.
    request_bytes: []const u8,
    rate_per_sec: f64,
    timeout_ms: u64,
    stop_at_us: u64,
    stop_flag: *const connection.StopFlag,
    thread_start_us: u64,
    stdout_mutex: *std.Thread.Mutex,
    stdout_fd: std.posix.fd_t,
    // ── JSONL mode ──────────────────────────────────────────────────────────
    method: iface.Method = .get,
    url: iface.Url = .{ .scheme = .http, .host = "", .port = 80, .path = "/" },
    headers: []const []const u8 = &.{},
    /// Pre-loaded body pool shared (read-only) across all workers.
    pool: ?*const body_source.BodyPool = null,
    /// Index range assigned to this worker: [pool_start, pool_end).
    pool_start: usize = 0,
    pool_end: usize = 0,
    max_body_bytes: usize = 0,
};

// ── Worker-level timer context ────────────────────────────────────────────

const WorkerCtx = struct {
    loop: *xev.Loop,
    worker: *Worker,

    // Timer completions
    c_calib: xev.Completion = .{},
    c_rate: xev.Completion = .{},
    c_timeout: xev.Completion = .{},
    c_calib_cancel: xev.Completion = .{},

    // Calibration
    calibrate_at_us: u64,
    calibrated: bool = false,

    // Rate sampling
    interval_ms: u64 = 0,
    count_at_last_sample: u64 = 0,
    sample_start_us: u64 = 0,

    // Timeout sweep
    timeout_ms: u64,
    conns: []Conn,

    // Stop
    stop_at_us: u64,
    stop_flag: *const connection.StopFlag,

    // Output (for the calibration message)
    stdout_mutex: *std.Thread.Mutex,
    stdout_fd: std.posix.fd_t,
    mean_us: u64 = 0,

    fn shouldStop(ctx: *const WorkerCtx) bool {
        return connection.nowUs() >= ctx.stop_at_us or
            ctx.stop_flag.load(.monotonic);
    }
};

// ── Main run function ──────────────────────────────────────────────────────

pub fn run(w: *Worker, rp: RunParams) void {
    runInner(w, rp) catch {};
}

fn runInner(w: *Worker, rp: RunParams) !void {
    const per_conn_throughput: f64 =
        rp.rate_per_sec / 1_000_000.0 / @as(f64, @floatFromInt(w.connections));

    // Create the event loop for this worker thread.
    var loop = try xev.Loop.init(.{
        .entries = @as(u32, @intCast(w.connections * 16 + 64)),
    });
    defer loop.deinit();

    // Allocate per-connection Conn structs on the heap (stable addresses needed
    // because callbacks hold raw *Conn pointers).
    const conns = try rp.gpa.alloc(Conn, w.connections);
    defer rp.gpa.free(conns);

    // JSONL mode: one BodyCursor per worker (into the shared pre-loaded pool)
    // and a per-connection send buffer slab for request formatting.
    var body_cursor_val: connection.BodyCursor = undefined;
    const body_cursor_ptr: ?*connection.BodyCursor = if (rp.pool) |pool| blk: {
        body_cursor_val = .{
            .pool = pool,
            .pool_start = rp.pool_start,
            .pool_end = rp.pool_end,
            .cursor = rp.pool_start,
        };
        break :blk &body_cursor_val;
    } else null;

    const send_buf_size: usize = if (rp.pool != null) rp.max_body_bytes + 8192 else 0;
    const send_slab: []u8 = if (send_buf_size > 0)
        try rp.gpa.alloc(u8, w.connections * send_buf_size)
    else
        &.{};
    defer if (send_slab.len > 0) rp.gpa.free(send_slab);

    const thread_start_us = rp.thread_start_us;

    // Initialize and start each connection with a staggered connect.
    for (conns, 0..) |*c, i| {
        const conn_thread_start = thread_start_us + i * CONNECT_STAGGER_MS * 1_000;
        c.* = Conn{
            .params = .{
                .address = rp.address,
                .request_bytes = rp.request_bytes,
                .throughput_per_usec = per_conn_throughput,
                .thread_start_us = conn_thread_start,
                .stop_at_us = rp.stop_at_us,
                .stop_flag = rp.stop_flag,
                .method = rp.method,
                .url = rp.url,
                .headers = rp.headers,
                .body_cursor = body_cursor_ptr,
            },
            .send_buf = if (send_buf_size > 0)
                send_slab[i * send_buf_size ..][0..send_buf_size]
            else
                &.{},
            .worker = w,
            .loop = &loop,
        };
        // Stagger connects: schedule via a one-shot timer.
        const stagger_ms = i * CONNECT_STAGGER_MS;
        scheduleStaggeredConnect(c, &loop, stagger_ms);
    }

    // Worker-level context for calibration / rate-sampling / timeout timers.
    const calibrate_delay_ms = CALIBRATE_DELAY_MS + w.connections * CONNECT_STAGGER_MS;
    var ctx = WorkerCtx{
        .loop = &loop,
        .worker = w,
        .calibrate_at_us = thread_start_us + calibrate_delay_ms * 1_000,
        .timeout_ms = rp.timeout_ms,
        .conns = conns,
        .stop_at_us = rp.stop_at_us,
        .stop_flag = rp.stop_flag,
        .stdout_mutex = rp.stdout_mutex,
        .stdout_fd = rp.stdout_fd,
    };

    // Start calibration timer.
    startCalibTimer(&ctx);

    // Start timeout checker timer (initial delay = TIMEOUT_INTERVAL_MS + stagger budget).
    const timeout_initial_ms = TIMEOUT_INTERVAL_MS + w.connections * CONNECT_STAGGER_MS;
    startTimeoutTimer(&ctx, timeout_initial_ms);

    // Run until all connections finish and all timers disarm.
    try loop.run(.until_done);
}

// ── Staggered connect ──────────────────────────────────────────────────────

const StaggerCtx = struct {
    conn: *Conn,
    c: xev.Completion = .{},
};

fn scheduleStaggeredConnect(conn: *Conn, loop: *xev.Loop, delay_ms: u64) void {
    if (delay_ms == 0) {
        conn.startConnect();
        return;
    }
    // Use the connection's c_timer for the stagger — it won't be used again
    // until after connect completes.
    var t = xev.Timer.init() catch {
        conn.startConnect();
        return;
    };
    t.run(loop, &conn.c_timer, delay_ms, Conn, conn, onStaggerTimer);
}

fn onStaggerTimer(
    conn_: ?*Conn,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Timer.RunError!void,
) xev.CallbackAction {
    const conn = conn_.?;
    conn.startConnect();
    return .disarm;
}

// ── Calibration timer ─────────────────────────────────────────────────────

fn startCalibTimer(ctx: *WorkerCtx) void {
    const now = connection.nowUs();
    const delay_ms = blk: {
        if (ctx.calibrate_at_us > now) {
            const diff_us = ctx.calibrate_at_us - now;
            break :blk (diff_us + 999) / 1_000;
        }
        break :blk @as(u64, 1);
    };
    var t = xev.Timer.init() catch return;
    t.run(ctx.loop, &ctx.c_calib, delay_ms, WorkerCtx, ctx, onCalibTimer);
}

fn onCalibTimer(
    ctx_: ?*WorkerCtx,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    const ctx = ctx_.?;
    r catch return .disarm;
    if (ctx.shouldStop()) return .disarm;

    const w = ctx.worker;

    // Check for data — if no responses yet, defer another CALIBRATE_DELAY_MS.
    if (w.latency_hist.totalCount() == 0) {
        ctx.calibrate_at_us += CALIBRATE_DELAY_MS * 1_000;
        startCalibTimer(ctx);
        return .disarm;
    }

    const mean = w.latency_hist.mean();
    const p90_us = w.latency_hist.valueAtPercentile(90.0);
    const p90_ms: u64 = @intCast(@divTrunc(p90_us, 1_000));
    const interval_ms = @max(2 * p90_ms, 10);
    ctx.interval_ms = interval_ms;
    ctx.mean_us = if (mean > 0) @intFromFloat(mean) else 0;

    // Reset — report shows only steady-state data.
    w.latency_hist.reset();

    // Print calibration line (wrk2-compatible).
    {
        ctx.stdout_mutex.lock();
        defer ctx.stdout_mutex.unlock();
        var buf: [128]u8 = undefined;
        const msg = std.fmt.bufPrint(
            &buf,
            "  Thread calibration: mean lat.: {d:.3}ms, rate sampling interval: {d}ms\n",
            .{ @as(f64, @floatFromInt(ctx.mean_us)) / 1_000.0, interval_ms },
        ) catch return .disarm;
        _ = std.posix.write(ctx.stdout_fd, msg) catch {};
    }

    // Start rate-sampling timer.
    ctx.count_at_last_sample = ctx.worker.request_count;
    ctx.sample_start_us = connection.nowUs();
    startRateTimer(ctx);

    return .disarm;
}

// ── Rate-sampling timer ───────────────────────────────────────────────────

fn startRateTimer(ctx: *WorkerCtx) void {
    if (ctx.shouldStop()) return;
    var t = xev.Timer.init() catch return;
    t.run(ctx.loop, &ctx.c_rate, ctx.interval_ms, WorkerCtx, ctx, onRateTimer);
}

fn onRateTimer(
    ctx_: ?*WorkerCtx,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    const ctx = ctx_.?;
    r catch return .disarm;
    if (ctx.shouldStop()) return .disarm;

    const now = connection.nowUs();
    const elapsed_ms = (now - ctx.sample_start_us) / 1_000;
    if (elapsed_ms > 0) {
        const count_now = ctx.worker.request_count;
        const delta = count_now - ctx.count_at_last_sample;
        // Match wrk2: f64 division, then truncate (no rounding).
        const rps_f: f64 = @as(f64, @floatFromInt(delta)) /
            @as(f64, @floatFromInt(elapsed_ms)) * 1_000.0;
        const rps: u64 = @intFromFloat(rps_f);
        ctx.worker.rate_stats.record(rps);
        ctx.count_at_last_sample = count_now;
        ctx.sample_start_us = now;
    }

    startRateTimer(ctx);
    return .disarm;
}

// ── Timeout sweep timer ───────────────────────────────────────────────────

fn startTimeoutTimer(ctx: *WorkerCtx, delay_ms: u64) void {
    if (ctx.shouldStop()) return;
    var t = xev.Timer.init() catch return;
    t.run(ctx.loop, &ctx.c_timeout, delay_ms, WorkerCtx, ctx, onTimeoutTimer);
}

fn onTimeoutTimer(
    ctx_: ?*WorkerCtx,
    _: *xev.Loop,
    _: *xev.Completion,
    r: xev.Timer.RunError!void,
) xev.CallbackAction {
    const ctx = ctx_.?;
    r catch return .disarm;
    if (ctx.shouldStop()) return .disarm;

    const now = connection.nowUs();
    const max_age_us = ctx.timeout_ms * 1_000;
    for (ctx.conns) |*c| {
        const sent = c.last_send_us;
        if (sent != 0 and now > sent and (now - sent) > max_age_us) {
            c.worker.errors.timeout += 1;
        }
    }

    startTimeoutTimer(ctx, TIMEOUT_INTERVAL_MS);
    return .disarm;
}
