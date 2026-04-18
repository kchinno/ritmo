//! Thin Zig wrapper around the HdrHistogram C library (vendored from wrk2
//! at `wrk2/src/c/hdr_histogram.[ch]`). The C API is called directly — no
//! values are copied — and memory is owned by the C library (`malloc`/`free`).
const std = @import("std");

pub const c = @cImport({
    @cInclude("stdint.h");
    @cInclude("stdbool.h");
    @cInclude("stdio.h");
    @cInclude("errno.h");
    @cInclude("hdr_histogram.h");
});

pub const MAX_LATENCY_US: i64 = 24 * 60 * 60 * 1_000_000; // 1 day in microseconds

pub const Histogram = struct {
    raw: *c.struct_hdr_histogram,

    pub const InitError = error{ InvalidSignificantFigures, OutOfMemory };

    pub fn init(
        lowest_trackable_value: i64,
        highest_trackable_value: i64,
        significant_figures: c_int,
    ) InitError!Histogram {
        var raw: ?*c.struct_hdr_histogram = null;
        const rc = c.hdr_init(
            lowest_trackable_value,
            highest_trackable_value,
            significant_figures,
            &raw,
        );
        switch (rc) {
            0 => {},
            c.EINVAL => return error.InvalidSignificantFigures,
            c.ENOMEM => return error.OutOfMemory,
            else => return error.OutOfMemory,
        }
        return .{ .raw = raw.? };
    }

    pub fn deinit(h: *Histogram) void {
        // hdr_histogram is allocated with malloc(), free it directly.
        std.c.free(h.raw);
    }

    pub fn reset(h: *Histogram) void {
        c.hdr_reset(h.raw);
    }

    pub fn recordValue(h: *Histogram, value: i64) bool {
        return c.hdr_record_value(h.raw, value);
    }

    pub fn add(dst: *Histogram, src: *const Histogram) i64 {
        return c.hdr_add(dst.raw, src.raw);
    }

    pub fn min(h: *const Histogram) i64 {
        return c.hdr_min(h.raw);
    }

    pub fn max(h: *const Histogram) i64 {
        return c.hdr_max(h.raw);
    }

    pub fn valueAtPercentile(h: *const Histogram, percentile: f64) i64 {
        return c.hdr_value_at_percentile(h.raw, percentile);
    }

    pub fn mean(h: *const Histogram) f64 {
        return c.hdr_mean(h.raw);
    }

    pub fn stdev(h: *const Histogram) f64 {
        return c.hdr_stddev(h.raw);
    }

    pub fn totalCount(h: *const Histogram) i64 {
        return h.raw.total_count;
    }

    /// Delegates to hdr_percentiles_print, which writes to a FILE*. We can
    /// point it at stdout (or any fdopen'd FD).
    pub fn percentilesPrint(
        h: *const Histogram,
        stream: *c.FILE,
        ticks_per_half_distance: c_int,
        value_scale: f64,
    ) c_int {
        return c.hdr_percentiles_print(
            h.raw,
            stream,
            ticks_per_half_distance,
            value_scale,
            c.CLASSIC,
        );
    }

    /// Percentage of values within `n` std-deviations of `m`. Mirrors stats.c
    /// logic for histogram-backed stats.
    pub fn withinStdev(h: *const Histogram, m: f64, sd: f64, n: f64) f64 {
        const total_count = h.raw.total_count;
        if (total_count == 0) return 0;
        const upper_value: i64 = @intFromFloat(m + sd * n);
        const lower_value: i64 = @intFromFloat(m - sd * n);
        var iter: c.struct_hdr_iter = undefined;
        c.hdr_iter_init(&iter, h.raw);
        var lower_count: i64 = 0;
        var upper_count: i64 = 0;
        var found_upper = false;
        while (c.hdr_iter_next(&iter)) {
            if (lower_value > iter.value_from_index) {
                lower_count = iter.count_to_index;
            }
            if (upper_value < iter.highest_equivalent_value) {
                upper_count = iter.count_to_index;
                found_upper = true;
                break;
            }
        }
        if (!found_upper) upper_count = total_count;
        return 100.0 * @as(f64, @floatFromInt(upper_count - lower_count)) /
            @as(f64, @floatFromInt(total_count));
    }
};

test "record, percentile, mean, stdev" {
    var h = try Histogram.init(1, 1_000_000, 3);
    defer h.deinit();
    var i: i64 = 1;
    while (i <= 1000) : (i += 1) _ = h.recordValue(i);

    const p50 = h.valueAtPercentile(50.0);
    try std.testing.expect(p50 >= 495 and p50 <= 505);

    const p99 = h.valueAtPercentile(99.0);
    try std.testing.expect(p99 >= 985 and p99 <= 995);

    try std.testing.expectEqual(@as(i64, 1000), h.totalCount());

    const m = h.mean();
    try std.testing.expect(m > 499 and m < 502);
}

test "add merges" {
    var a = try Histogram.init(1, 1_000_000, 3);
    defer a.deinit();
    var b = try Histogram.init(1, 1_000_000, 3);
    defer b.deinit();
    _ = a.recordValue(10);
    _ = a.recordValue(20);
    _ = b.recordValue(30);
    _ = a.add(&b);
    try std.testing.expectEqual(@as(i64, 3), a.totalCount());
}
