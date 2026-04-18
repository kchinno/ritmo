//! Per-interval request-rate stats, backed by an HdrHistogram (mirrors the
//! histogram-backed path in wrk2's stats.c). Used to compute mean/stdev/max
//! of Req/Sec samples across all threads.
const std = @import("std");
const Histogram = @import("histogram.zig").Histogram;

pub const RateStats = struct {
    histogram: Histogram,
    min: u64 = std.math.maxInt(u64),
    max: u64 = 0,

    pub fn init() !RateStats {
        return .{
            .histogram = try Histogram.init(1, 24 * 60 * 60 * 1_000_000, 3),
        };
    }

    pub fn deinit(s: *RateStats) void {
        s.histogram.deinit();
    }

    /// Not thread-safe by itself. Each worker owns its own RateStats; the main
    /// thread merges them via `merge` after workers have joined.
    pub fn record(s: *RateStats, x: u64) void {
        if (x < s.min) s.min = x;
        if (x > s.max) s.max = x;
        _ = s.histogram.recordValue(@intCast(x));
    }

    pub fn merge(dst: *RateStats, src: *const RateStats) void {
        if (src.min < dst.min) dst.min = src.min;
        if (src.max > dst.max) dst.max = src.max;
        _ = dst.histogram.add(&src.histogram);
    }

    pub fn mean(s: *const RateStats) f64 {
        return s.histogram.mean();
    }

    pub fn stdev(s: *const RateStats) f64 {
        return s.histogram.stdev();
    }

    pub fn withinStdev(s: *const RateStats, m: f64, sd: f64, n: f64) f64 {
        return s.histogram.withinStdev(m, sd, n);
    }
};

test "rate stats record mean" {
    var s = try RateStats.init();
    defer s.deinit();
    s.record(100);
    s.record(200);
    s.record(300);
    const m = s.mean();
    try std.testing.expect(m > 195 and m < 205);
    try std.testing.expectEqual(@as(u64, 100), s.min);
    try std.testing.expectEqual(@as(u64, 300), s.max);
}
