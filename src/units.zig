//! Port of wrk2/src/units.c. Parses/formats numbers with SI suffixes
//! (k/M/G/...) and time suffixes (s/m/h), plus elapsed-time and binary
//! byte-count formatting.
const std = @import("std");

const Units = struct {
    scale: u64,
    base: []const u8,
    units: []const []const u8,
};

const time_units_us: Units = .{
    .scale = 1000,
    .base = "us",
    .units = &.{ "ms", "s" },
};

const time_units_s: Units = .{
    .scale = 60,
    .base = "s",
    .units = &.{ "m", "h" },
};

const binary_units: Units = .{
    .scale = 1024,
    .base = "",
    .units = &.{ "K", "M", "G", "T", "P" },
};

const metric_units: Units = .{
    .scale = 1000,
    .base = "",
    .units = &.{ "k", "M", "G", "T", "P" },
};

fn formatUnits(w: anytype, n: f64, m: Units, comptime precision: u8) !void {
    var amt = n;
    var unit: []const u8 = m.base;
    const scale: f64 = @as(f64, @floatFromInt(m.scale)) * 0.85;
    const scale_d: f64 = @floatFromInt(m.scale);

    // wrk2 stops at units[len-1] because the loop checks units[i+1]. We mirror
    // that by only stepping up while we have a next unit to advance to.
    var i: usize = 0;
    while (i + 1 < m.units.len and amt >= scale) : (i += 1) {
        amt /= scale_d;
        unit = m.units[i];
    }

    try w.print("{d:." ++ std.fmt.comptimePrint("{d}", .{precision}) ++ "}", .{amt});
    try w.writeAll(unit);
}

pub fn formatBinary(w: anytype, n: f64) !void {
    try formatUnits(w, n, binary_units, 2);
}

pub fn formatMetric(w: anytype, n: f64) !void {
    try formatUnits(w, n, metric_units, 2);
}

pub fn formatTimeUs(w: anytype, n: f64) !void {
    if (n >= 1_000_000.0) {
        try formatUnits(w, n / 1_000_000.0, time_units_s, 2);
    } else {
        try formatUnits(w, n, time_units_us, 2);
    }
}

pub fn formatTimeS(w: anytype, n: f64) !void {
    try formatUnits(w, n, time_units_s, 0);
}

pub const ScanError = error{InvalidUnit};

fn scanUnits(s: []const u8, m: Units) ScanError!u64 {
    // Parse leading digits.
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {}
    if (i == 0) return error.InvalidUnit;

    const base = std.fmt.parseInt(u64, s[0..i], 10) catch return error.InvalidUnit;
    const suffix = std.mem.trim(u8, s[i..], " \t\r\n");
    if (suffix.len == 0) return base;

    // suffix may match base unit (e.g. "s" for time) or a multiplier.
    if (std.ascii.eqlIgnoreCase(suffix, m.base)) return base;

    var scale: u64 = 1;
    for (m.units) |u| {
        scale *= m.scale;
        if (std.ascii.eqlIgnoreCase(suffix, u)) {
            return base * scale;
        }
    }
    return error.InvalidUnit;
}

pub fn scanMetric(s: []const u8) ScanError!u64 {
    return scanUnits(s, metric_units);
}

pub fn scanTime(s: []const u8) ScanError!u64 {
    return scanUnits(s, time_units_s);
}

test "scanMetric basic" {
    try std.testing.expectEqual(@as(u64, 1000), try scanMetric("1k"));
    try std.testing.expectEqual(@as(u64, 1_000_000), try scanMetric("1M"));
    try std.testing.expectEqual(@as(u64, 42), try scanMetric("42"));
    try std.testing.expectEqual(@as(u64, 2_000_000_000), try scanMetric("2G"));
    try std.testing.expectError(ScanError.InvalidUnit, scanMetric("bogus"));
}

test "scanTime basic" {
    try std.testing.expectEqual(@as(u64, 30), try scanTime("30s"));
    try std.testing.expectEqual(@as(u64, 30), try scanTime("30"));
    try std.testing.expectEqual(@as(u64, 120), try scanTime("2m"));
    try std.testing.expectEqual(@as(u64, 3600), try scanTime("1h"));
}

test "formatTimeUs roundtrip" {
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try formatTimeUs(&writer, 6_670);
    try std.testing.expectEqualStrings("6.67ms", writer.buffered());
}

test "formatBinary" {
    var buf: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try formatBinary(&writer, 1024 * 1024);
    try std.testing.expectEqualStrings("1.00M", writer.buffered());
}
