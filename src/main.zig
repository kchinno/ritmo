//! Process entry point. Parses the CLI, resolves the target address,
//! optionally pre-loads a JSONL body pool, then spawns one OS thread per
//! worker — each with its own `xev.Loop`. After all threads join, merges
//! per-worker histograms and prints the report.
const std = @import("std");

const units = @import("units.zig");
const histogram = @import("histogram.zig");
const cli = @import("cli.zig");
const stats = @import("stats.zig");
const request = @import("request.zig");
const http = @import("http.zig");
const connection = @import("connection.zig");
const worker = @import("worker.zig");
const report = @import("report.zig");
const iface = @import("iface.zig");
const body_source = @import("body_source.zig");
const Histogram = histogram.Histogram;

test {
    _ = units;
    _ = histogram;
    _ = cli;
    _ = stats;
    _ = request;
    _ = http;
    _ = connection;
    _ = worker;
    _ = body_source;
    _ = report;
}

// ── SIGINT handler ────────────────────────────────────────────────────────

var stop_flag: connection.StopFlag = .init(false);

fn handleSigint(_: c_int) callconv(.c) void {
    stop_flag.store(true, .monotonic);
}

fn installSigintHandler() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSigint },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

// ── Worker thread ─────────────────────────────────────────────────────────

const WorkerSpec = struct {
    w: *worker.Worker,
    gpa: std.mem.Allocator,
    address: std.net.Address,
    request_bytes: []const u8,
    rate_per_sec: f64,
    timeout_ms: u64,
    stop_at_us: u64,
    thread_start_us: u64,
    stop_flag: *const connection.StopFlag,
    stdout_mutex: *std.Thread.Mutex,
    stdout_fd: std.posix.fd_t,
    method: iface.Method,
    url: iface.Url,
    headers: []const []const u8,
    pool: ?*const body_source.BodyPool,
    pool_start: usize,
    pool_end: usize,
    max_body_bytes: usize,
};

fn workerThreadMain(spec: *const WorkerSpec) void {
    worker.run(spec.w, .{
        .gpa = spec.gpa,
        .address = spec.address,
        .request_bytes = spec.request_bytes,
        .rate_per_sec = spec.rate_per_sec,
        .timeout_ms = spec.timeout_ms,
        .stop_at_us = spec.stop_at_us,
        .stop_flag = spec.stop_flag,
        .thread_start_us = spec.thread_start_us,
        .stdout_mutex = spec.stdout_mutex,
        .stdout_fd = spec.stdout_fd,
        .method = spec.method,
        .url = spec.url,
        .headers = spec.headers,
        .pool = spec.pool,
        .pool_start = spec.pool_start,
        .pool_end = spec.pool_end,
        .max_body_bytes = spec.max_body_bytes,
    });
}

// ── DNS resolution ────────────────────────────────────────────────────────

fn resolveAddress(gpa: std.mem.Allocator, host: []const u8, port: u16) !std.net.Address {
    // Try parsing as a numeric IP first (no allocation needed).
    if (std.net.Address.parseIp(host, port)) |a| return a else |_| {}

    const list = try std.net.getAddressList(gpa, host, port);
    defer list.deinit();
    if (list.addrs.len == 0) return error.UnknownHostName;
    // Prefer IPv4 to match wrk2 behaviour; fall back to whatever we have.
    for (list.addrs) |a| {
        if (a.any.family == std.posix.AF.INET) return a;
    }
    return list.addrs[0];
}

// ── main ──────────────────────────────────────────────────────────────────

pub fn main() !void {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = std.fs.File.stdout().writer(&stdout_buf);
    const stdout: *std.Io.Writer = &stdout_w.interface;
    defer stdout.flush() catch {};

    var stderr_buf: [256]u8 = undefined;
    var stderr_w = std.fs.File.stderr().writer(&stderr_buf);
    const stderr: *std.Io.Writer = &stderr_w.interface;
    defer stderr.flush() catch {};

    // Raw fd for the worker calibration line (written under mutex from worker threads).
    const stdout_fd = std.fs.File.stdout().handle;
    var stdout_mutex: std.Thread.Mutex = .{};

    // Parse CLI arguments.
    var arg_iter = try std.process.argsWithAllocator(gpa);
    defer arg_iter.deinit();
    const action = cli.parse(gpa, &arg_iter) catch |err| {
        stderr.print("ritmo: {s}\n", .{@errorName(err)}) catch {};
        cli.printHelp(stderr) catch {};
        return err;
    };
    var cfg: iface.Config = switch (action) {
        .show_help => {
            cli.printHelp(stdout) catch {};
            return;
        },
        .show_version => {
            stdout.print("ritmo {s}\n", .{request.version}) catch {};
            return;
        },
        .run => |c| c,
    };
    defer cfg.deinit();

    if (cfg.url.scheme == .https) {
        stderr.writeAll("ritmo: HTTPS is not supported yet\n") catch {};
        return error.Unsupported;
    }

    installSigintHandler();

    const address = try resolveAddress(gpa, cfg.url.host, cfg.url.port);

    // Body-less mode: pre-build the shared request bytes once.
    // JSONL mode: each connection formats its own request per body line.
    const request_bytes: []const u8 = if (cfg.jsonl_path == null)
        try request.build(gpa, cfg.url, cfg.headers)
    else
        &.{};
    defer if (cfg.jsonl_path == null) gpa.free(request_bytes);

    // Pre-load the JSONL file into RAM before spawning workers so no I/O
    // occurs inside the event loop hot path.
    var body_pool_val: body_source.BodyPool = undefined;
    var has_pool = false;
    if (cfg.jsonl_path) |path| {
        body_pool_val = try body_source.BodyPool.init(gpa, path, cfg.max_body_bytes);
        has_pool = true;
    }
    defer if (has_pool) body_pool_val.deinit(gpa);
    const body_pool: ?*const body_source.BodyPool = if (has_pool) &body_pool_val else null;

    if (body_pool) |pool| {
        if (pool.count() < cfg.threads) {
            stderr.print(
                "ritmo: JSONL file has {d} {s} but {d} threads requested; need at least one body per thread\n",
                .{ pool.count(), if (pool.count() == 1) "body" else "bodies", cfg.threads },
            ) catch {};
            return error.TooFewBodies;
        }
    }

    // Banner.
    {
        var time_buf: [32]u8 = undefined;
        var tw: std.Io.Writer = .fixed(&time_buf);
        units.formatTimeS(&tw, @floatFromInt(cfg.duration_s)) catch {};
        stdout.print("Running {s} test @ {s}\n", .{ tw.buffered(), cfg.url_raw }) catch {};
        stdout.print("  {d} threads and {d} connections\n", .{ cfg.threads, cfg.connections }) catch {};
    }

    // Allocate and initialise workers.
    const workers = try gpa.alloc(worker.Worker, cfg.threads);
    defer gpa.free(workers);
    var initialized: usize = 0;
    defer {
        var i: usize = 0;
        while (i < initialized) : (i += 1) workers[i].deinit();
    }
    const conns_per_worker = cfg.connections / cfg.threads;
    {
        var i: usize = 0;
        while (i < cfg.threads) : (i += 1) {
            workers[i] = try worker.Worker.init(gpa, conns_per_worker);
            initialized += 1;
        }
    }

    // Compute timing.
    const start_us = connection.nowUs();
    const stop_at_us = start_us +
        cfg.duration_s * 1_000_000 +
        worker.CALIBRATE_DELAY_MS * 1_000;

    const per_worker_rate: f64 =
        @as(f64, @floatFromInt(cfg.rate)) / @as(f64, @floatFromInt(cfg.threads));

    // Spawn one OS thread per worker.
    const specs = try gpa.alloc(WorkerSpec, cfg.threads);
    defer gpa.free(specs);
    const os_threads = try gpa.alloc(std.Thread, cfg.threads);
    defer gpa.free(os_threads);

    var spawned: usize = 0;
    defer {
        var i: usize = 0;
        while (i < spawned) : (i += 1) os_threads[i].join();
    }

    for (workers, specs, 0..) |*w, *spec, i| {
        const pool_start: usize = if (body_pool) |pool| pool.count() * i / cfg.threads else 0;
        const pool_end: usize = if (body_pool) |pool| pool.count() * (i + 1) / cfg.threads else 0;
        spec.* = .{
            .w = w,
            .gpa = gpa,
            .address = address,
            .request_bytes = request_bytes,
            .rate_per_sec = per_worker_rate,
            .timeout_ms = cfg.timeout_ms,
            .stop_at_us = stop_at_us,
            .thread_start_us = start_us,
            .stop_flag = &stop_flag,
            .stdout_mutex = &stdout_mutex,
            .stdout_fd = stdout_fd,
            .method = cfg.method,
            .url = cfg.url,
            .headers = cfg.headers,
            .pool = body_pool,
            .pool_start = pool_start,
            .pool_end = pool_end,
            .max_body_bytes = cfg.max_body_bytes,
        };
        os_threads[i] = try std.Thread.spawn(
            .{ .allocator = gpa, .stack_size = 1 * 1024 * 1024 },
            workerThreadMain,
            .{spec},
        );
        spawned += 1;
    }

    while (spawned > 0) : (spawned -= 1) os_threads[spawned - 1].join();

    const runtime_us = connection.nowUs() - start_us;

    // Merge per-worker results.
    var merged_latency = try Histogram.init(1, 24 * 60 * 60 * 1_000_000, 3);
    defer merged_latency.deinit();
    var merged_rate = try stats.RateStats.init();
    defer merged_rate.deinit();

    var total_requests: u64 = 0;
    var total_bytes: u64 = 0;
    var errors: iface.Errors = .{};

    for (workers) |*w| {
        total_requests += w.request_count;
        total_bytes += w.bytes_read;
        errors.connect += w.errors.connect;
        errors.read += w.errors.read;
        errors.write += w.errors.write;
        errors.timeout += w.errors.timeout;
        errors.status += w.errors.status;
        _ = merged_latency.add(&w.latency_hist);
        merged_rate.merge(&w.rate_stats);
    }

    try report.print(stdout, .{
        .latency_hist = &merged_latency,
        .rate_stats = &merged_rate,
        .requests = total_requests,
        .bytes = total_bytes,
        .runtime_us = runtime_us,
        .errors = errors,
        .print_latency = cfg.latency,
    });
}
