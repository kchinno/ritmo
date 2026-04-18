//! Formats the end-of-run report, aiming to match wrk2's output byte-for-byte
//! (modulo non-essential spacing). The sections, in order, are:
//!   1. "Thread Stats ... Avg Stdev Max +/- Stdev" header + rows for
//!      Latency (corrected) and Req/Sec.
//!   2. "Recorded Latency" distribution + HdrHistogram percentile spectrum
//!      when --latency.
//!   3. Totals: requests, duration, bytes, socket errors, non-2xx/3xx, then
//!      Requests/sec and Transfer/sec.
const std = @import("std");
const histogram = @import("histogram.zig");
const Histogram = histogram.Histogram;
const c = histogram.c;
const RateStats = @import("stats.zig").RateStats;
const iface = @import("iface.zig");
const units = @import("units.zig");

pub const Summary = struct {
    latency_hist: *Histogram,
    rate_stats: *RateStats,
    requests: u64,
    bytes: u64,
    runtime_us: u64,
    errors: iface.Errors,
    print_latency: bool,
};

fn printPadded(w: *std.Io.Writer, s: []const u8, width: usize) !void {
    var pad: usize = 2;
    if (s.len >= 1 and std.ascii.isAlphabetic(s[s.len - 1])) pad -= 1;
    if (s.len >= 2 and std.ascii.isAlphabetic(s[s.len - 2])) pad -= 1;
    const effective_width = if (width > pad) width - pad else 0;
    if (s.len < effective_width) {
        var i: usize = 0;
        while (i < effective_width - s.len) : (i += 1) try w.writeByte(' ');
    }
    try w.writeAll(s);
    var i: usize = 0;
    while (i < pad) : (i += 1) try w.writeByte(' ');
}

fn formatToBuf(buf: []u8, n: f64, kind: enum { time_us, metric, binary }) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (kind) {
        .time_us => try units.formatTimeUs(&w, n),
        .metric => try units.formatMetric(&w, n),
        .binary => try units.formatBinary(&w, n),
    }
    return w.buffered();
}

fn printStatsHeader(w: *std.Io.Writer) !void {
    try w.print("  Thread Stats{s:>6}{s:>11}{s:>8}{s:>12}\n", .{ "Avg", "Stdev", "Max", "+/- Stdev" });
}

fn printLatencyStats(
    w: *std.Io.Writer,
    name: []const u8,
    hist: *Histogram,
) !void {
    const mean = hist.mean();
    const stdev = hist.stdev();
    const max_val: f64 = @floatFromInt(hist.max());
    const within = hist.withinStdev(mean, stdev, 1);

    var buf: [64]u8 = undefined;
    try w.print("    {s:<10}", .{name});
    try printPadded(w, try formatToBuf(&buf, mean, .time_us), 8);
    try printPadded(w, try formatToBuf(&buf, stdev, .time_us), 10);
    try printPadded(w, try formatToBuf(&buf, max_val, .time_us), 9);
    try w.print("{d:>8.2}%\n", .{within});
}

fn printRateStats(w: *std.Io.Writer, name: []const u8, rs: *RateStats) !void {
    const mean = rs.mean();
    const stdev = rs.stdev();
    const max_val: f64 = @floatFromInt(rs.max);
    const within = rs.withinStdev(mean, stdev, 1);

    var buf: [64]u8 = undefined;
    try w.print("    {s:<10}", .{name});
    try printPadded(w, try formatToBuf(&buf, mean, .metric), 8);
    try printPadded(w, try formatToBuf(&buf, stdev, .metric), 10);
    try printPadded(w, try formatToBuf(&buf, max_val, .metric), 9);
    try w.print("{d:>8.2}%\n", .{within});
}

fn printHdrLatency(w: *std.Io.Writer, hist: *Histogram, description: []const u8) !void {
    const percentiles = [_]f64{ 50.0, 75.0, 90.0, 99.0, 99.9, 99.99, 99.999, 100.0 };
    try w.print("  Latency Distribution (HdrHistogram - {s})\n", .{description});
    var buf: [64]u8 = undefined;
    for (percentiles) |p| {
        const n_i = hist.valueAtPercentile(p);
        const n: f64 = @floatFromInt(n_i);
        try w.print("{d:>7.3}%", .{p});
        try printPadded(w, try formatToBuf(&buf, n, .time_us), 10);
        try w.writeByte('\n');
    }
    try w.writeAll("\n  Detailed Percentile spectrum:\n");
    try w.flush();
    // HdrHistogram's C printer takes a FILE*. Write to stdout by fdopen'ing
    // file descriptor 1.
    const stdout_file = c.fdopen(1, "w");
    if (stdout_file) |fp| {
        _ = hist.percentilesPrint(fp, 5, 1000.0);
        _ = c.fflush(fp);
    }
}

pub fn print(w: *std.Io.Writer, s: Summary) !void {
    try printStatsHeader(w);
    try printLatencyStats(w, "Latency", s.latency_hist);
    try printRateStats(w, "Req/Sec", s.rate_stats);

    if (s.print_latency) {
        try printHdrLatency(w, s.latency_hist, "Recorded Latency");
        try w.writeAll("----------------------------------------------------------\n");
    }

    var time_buf: [64]u8 = undefined;
    var bytes_buf: [64]u8 = undefined;
    const runtime_f: f64 = @floatFromInt(s.runtime_us);
    const bytes_f: f64 = @floatFromInt(s.bytes);
    try w.print("  {d} requests in {s}, {s}B read\n", .{
        s.requests,
        try formatToBuf(&time_buf, runtime_f, .time_us),
        try formatToBuf(&bytes_buf, bytes_f, .binary),
    });

    const e = s.errors;
    if (e.connect != 0 or e.read != 0 or e.write != 0 or e.timeout != 0) {
        try w.print("  Socket errors: connect {d}, read {d}, write {d}, timeout {d}\n", .{
            e.connect, e.read, e.write, e.timeout,
        });
    }
    if (e.status != 0) {
        try w.print("  Non-2xx or 3xx responses: {d}\n", .{e.status});
    }

    const runtime_s: f64 = runtime_f / 1_000_000.0;
    const req_per_s: f64 = if (runtime_s > 0) @as(f64, @floatFromInt(s.requests)) / runtime_s else 0;
    const bytes_per_s: f64 = if (runtime_s > 0) bytes_f / runtime_s else 0;
    try w.print("Requests/sec: {d:>9.2}\n", .{req_per_s});
    try w.writeAll("Transfer/sec: ");
    var bps_buf: [64]u8 = undefined;
    const bps_str = try formatToBuf(&bps_buf, bytes_per_s, .binary);
    if (bps_str.len < 10) {
        var i: usize = 0;
        while (i < 10 - bps_str.len) : (i += 1) try w.writeByte(' ');
    }
    try w.writeAll(bps_str);
    try w.writeAll("B\n");
}

test "print basic summary" {
    var hist = try Histogram.init(1, iface.MAX_LATENCY_US, 3);
    defer hist.deinit();
    _ = hist.recordValue(5_000);
    _ = hist.recordValue(10_000);
    _ = hist.recordValue(20_000);

    var rs = try RateStats.init();
    defer rs.deinit();
    rs.record(1000);
    rs.record(1200);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try print(&w, .{
        .latency_hist = &hist,
        .rate_stats = &rs,
        .requests = 100,
        .bytes = 512 * 1024,
        .runtime_us = 10_000_000,
        .errors = .{},
        .print_latency = false,
    });

    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "Thread Stats") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Latency") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Req/Sec") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Requests/sec:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Transfer/sec:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "100 requests") != null);
}

test "print with socket errors and non-2xx" {
    var hist = try Histogram.init(1, iface.MAX_LATENCY_US, 3);
    defer hist.deinit();
    _ = hist.recordValue(1_000);

    var rs = try RateStats.init();
    defer rs.deinit();
    rs.record(500);

    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try print(&w, .{
        .latency_hist = &hist,
        .rate_stats = &rs,
        .requests = 50,
        .bytes = 1024,
        .runtime_us = 5_000_000,
        .errors = .{ .connect = 3, .read = 1, .write = 0, .status = 7, .timeout = 2 },
        .print_latency = false,
    });

    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "Socket errors:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Non-2xx or 3xx") != null);
}
