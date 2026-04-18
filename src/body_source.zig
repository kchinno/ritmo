//! Pre-loads a JSONL file into a single heap buffer and indexes line boundaries.
//! After init, BodyPool is fully read-only and may be shared across workers
//! without synchronization. No I/O occurs after init returns.
const std = @import("std");

pub const BodyPool = struct {
    data: []u8,
    offsets: []u32,
    lengths: []u32,

    /// Load `path` into RAM and index all non-empty lines.
    /// Returns `error.LineTooLarge` for any line exceeding `max_line_bytes`.
    /// Returns `error.EmptyFile` if the file is empty or contains only empty lines.
    pub fn init(gpa: std.mem.Allocator, path: []const u8, max_line_bytes: usize) !BodyPool {
        const file = try std.fs.cwd().openFile(path, .{});
        defer file.close();

        const stat = try file.stat();
        if (stat.size == 0) return error.EmptyFile;

        const data = try gpa.alloc(u8, stat.size);
        errdefer gpa.free(data);

        // Read entire file; loop handles short reads.
        var total: usize = 0;
        while (total < data.len) {
            const n = try file.read(data[total..]);
            if (n == 0) break;
            total += n;
        }
        const content = data[0..total];

        // First pass: count non-empty lines and validate lengths.
        var line_count: usize = 0;
        {
            var it = std.mem.splitScalar(u8, content, '\n');
            while (it.next()) |raw| {
                const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
                if (line.len == 0) continue;
                if (line.len > max_line_bytes) return error.LineTooLarge;
                line_count += 1;
            }
        }

        if (line_count == 0) return error.EmptyFile;

        const offsets = try gpa.alloc(u32, line_count);
        errdefer gpa.free(offsets);
        const lengths = try gpa.alloc(u32, line_count);
        errdefer gpa.free(lengths);

        // Second pass: fill the index. Offset is derived from the slice pointer
        // within content so the \r-trimmed length stays correct.
        var idx: usize = 0;
        {
            var it = std.mem.splitScalar(u8, content, '\n');
            while (it.next()) |raw| {
                const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
                if (line.len == 0) continue;
                offsets[idx] = @intCast(@intFromPtr(raw.ptr) - @intFromPtr(content.ptr));
                lengths[idx] = @intCast(line.len);
                idx += 1;
            }
        }

        return .{ .data = data, .offsets = offsets, .lengths = lengths };
    }

    pub fn deinit(self: *BodyPool, gpa: std.mem.Allocator) void {
        gpa.free(self.data);
        gpa.free(self.offsets);
        gpa.free(self.lengths);
    }

    /// Return the body at `idx`, wrapping with modulo so callers may
    /// pass a monotonically-increasing counter without bounds checks.
    pub fn get(self: *const BodyPool, idx: usize) []const u8 {
        const i = idx % self.offsets.len;
        return self.data[self.offsets[i]..][0..self.lengths[i]];
    }

    pub fn count(self: *const BodyPool) usize {
        return self.offsets.len;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn writeTmpFile(dir: std.fs.Dir, name: []const u8, content: []const u8) !void {
    const f = try dir.createFile(name, .{});
    defer f.close();
    try f.writeAll(content);
}

test "happy path: lines returned in order" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "a.jsonl", "{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("a.jsonl", &path_buf);

    var pool = try BodyPool.init(std.testing.allocator, path, 4096);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 3), pool.count());
    try std.testing.expectEqualStrings("{\"a\":1}", pool.get(0));
    try std.testing.expectEqualStrings("{\"b\":2}", pool.get(1));
    try std.testing.expectEqualStrings("{\"c\":3}", pool.get(2));
}

test "get wraps with modulo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "wrap.jsonl", "{\"x\":1}\n{\"y\":2}\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("wrap.jsonl", &path_buf);

    var pool = try BodyPool.init(std.testing.allocator, path, 4096);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("{\"x\":1}", pool.get(0));
    try std.testing.expectEqualStrings("{\"y\":2}", pool.get(1));
    try std.testing.expectEqualStrings("{\"x\":1}", pool.get(2));
    try std.testing.expectEqualStrings("{\"y\":2}", pool.get(3));
}

test "CRLF lines have \\r stripped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "crlf.jsonl", "{\"a\":1}\r\n{\"b\":2}\r\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("crlf.jsonl", &path_buf);

    var pool = try BodyPool.init(std.testing.allocator, path, 4096);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), pool.count());
    try std.testing.expectEqualStrings("{\"a\":1}", pool.get(0));
    try std.testing.expectEqualStrings("{\"b\":2}", pool.get(1));
}

test "empty lines are skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "empty_lines.jsonl", "\n\n{\"ok\":true}\n\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("empty_lines.jsonl", &path_buf);

    var pool = try BodyPool.init(std.testing.allocator, path, 4096);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), pool.count());
    try std.testing.expectEqualStrings("{\"ok\":true}", pool.get(0));
}

test "line-too-large error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "big.jsonl", "abcdefghij\n");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("big.jsonl", &path_buf);

    try std.testing.expectError(error.LineTooLarge, BodyPool.init(std.testing.allocator, path, 5));
}

test "empty file error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(tmp.dir, "empty.jsonl", "");

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("empty.jsonl", &path_buf);

    try std.testing.expectError(error.EmptyFile, BodyPool.init(std.testing.allocator, path, 4096));
}

test "large file (>4 KB) loads correctly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 100 lines of 60 'x' bytes each = 6100 bytes total (> 4096).
    const n_lines: usize = 100;
    const line_len: usize = 60;
    const content = try std.testing.allocator.alloc(u8, n_lines * (line_len + 1));
    defer std.testing.allocator.free(content);
    for (0..n_lines) |i| {
        @memset(content[i * (line_len + 1) ..][0..line_len], 'x');
        content[i * (line_len + 1) + line_len] = '\n';
    }

    try writeTmpFile(tmp.dir, "large.jsonl", content);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try tmp.dir.realpath("large.jsonl", &path_buf);

    var pool = try BodyPool.init(std.testing.allocator, path, 4096);
    defer pool.deinit(std.testing.allocator);

    try std.testing.expectEqual(n_lines, pool.count());
    for (0..n_lines) |i| {
        const body = pool.get(i);
        try std.testing.expectEqual(@as(usize, 60), body.len);
        for (body) |b| try std.testing.expectEqual(@as(u8, 'x'), b);
    }
}
