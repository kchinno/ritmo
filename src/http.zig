//! Incremental HTTP/1.1 response parser. Pure byte-in / state-out — see
//! `iface.ParseStep` for the driver protocol. Status line and headers go
//! through `std.http.HeadParser` / `std.http.HeaderIterator`; bodies
//! (Content-Length, chunked, EOF-terminated) run through a hand-rolled
//! fed-bytes state machine because the std chunked decoders require an
//! `std.io.Reader` rather than a sequence of caller-supplied byte chunks.
const std = @import("std");
const iface = @import("iface.zig");

const State = enum {
    head,
    body_none,
    body_fixed,
    body_chunked,
    body_eof,
};

const ChunkPhase = enum {
    size_line,
    data,
    data_crlf,
    trailers,
};

pub const ResponseParser = struct {
    scratch: []u8,
    state: State,
    head_parser: std.http.HeadParser,
    head_len: usize,

    status: u16,
    keep_alive: bool,

    fixed_remaining: u64,

    chunk_phase: ChunkPhase,
    chunk_size: u64,
    chunk_data_remaining: u64,
    chunk_crlf_remaining: u8,
    chunk_skip_to_lf: bool,

    trail_last_was_lf: bool,
    trail_cr_after_lf: bool,

    body_eof_consumed: usize,

    pub fn init(scratch: []u8) ResponseParser {
        return .{
            .scratch = scratch,
            .state = .head,
            .head_parser = .{},
            .head_len = 0,
            .status = 0,
            .keep_alive = false,
            .fixed_remaining = 0,
            .chunk_phase = .size_line,
            .chunk_size = 0,
            .chunk_data_remaining = 0,
            .chunk_crlf_remaining = 0,
            .chunk_skip_to_lf = false,
            .trail_last_was_lf = true,
            .trail_cr_after_lf = false,
            .body_eof_consumed = 0,
        };
    }

    pub fn reset(self: *ResponseParser) void {
        self.* = init(self.scratch);
    }

    /// Call when the underlying socket signals EOF.
    ///   body_eof  → .complete (EOF is the body terminator; bytes_consumed = total body bytes).
    ///   body_none → .complete (idempotent; response already finished via feed).
    ///   head / body_fixed / body_chunked → .invalid (truncated response).
    pub fn eof(self: *ResponseParser) iface.ParseStep {
        return switch (self.state) {
            .body_eof => .{ .complete = .{
                .status = self.status,
                .keep_alive = false,
                .bytes_consumed = self.body_eof_consumed,
            } },
            .body_none => .{ .complete = .{
                .status = self.status,
                .keep_alive = self.keep_alive,
                .bytes_consumed = 0,
            } },
            .head, .body_fixed, .body_chunked => .invalid,
        };
    }

    fn parseHead(self: *ResponseParser, head: []const u8) bool {
        const first_line_end = std.mem.indexOf(u8, head, "\r\n") orelse return false;
        const status_line = head[0..first_line_end];

        var parts = std.mem.splitScalar(u8, status_line, ' ');
        const version = parts.next() orelse return false;
        const status_str = parts.next() orelse return false;
        self.status = std.fmt.parseInt(u16, status_str, 10) catch return false;

        const is_http10 = std.mem.eql(u8, version, "HTTP/1.0");
        self.keep_alive = !is_http10;

        var content_length: ?u64 = null;
        var chunked = false;

        var hdr_it = std.http.HeaderIterator.init(head);
        while (hdr_it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
                content_length = std.fmt.parseInt(
                    u64,
                    std.mem.trim(u8, h.value, " \t"),
                    10,
                ) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "transfer-encoding")) {
                var it = std.mem.splitScalar(u8, h.value, ',');
                while (it.next()) |tok| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, tok, " \t"), "chunked"))
                        chunked = true;
                }
            } else if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
                const v = std.mem.trim(u8, h.value, " \t");
                if (std.ascii.eqlIgnoreCase(v, "close")) {
                    self.keep_alive = false;
                } else if (std.ascii.eqlIgnoreCase(v, "keep-alive")) {
                    self.keep_alive = true;
                }
            }
        }

        const no_body = self.status == 204 or self.status == 304 or
            (self.status >= 100 and self.status < 200);

        if (no_body) {
            self.state = .body_none;
        } else if (chunked) {
            self.state = .body_chunked;
            self.chunk_phase = .size_line;
            self.chunk_size = 0;
            self.chunk_skip_to_lf = false;
        } else if (content_length) |cl| {
            if (cl == 0) {
                self.state = .body_none;
            } else {
                self.state = .body_fixed;
                self.fixed_remaining = cl;
            }
        } else if (!self.keep_alive) {
            self.state = .body_eof;
        } else {
            self.state = .body_none;
        }

        return true;
    }

    pub fn feed(self: *ResponseParser, chunk: []const u8) iface.ParseStep {
        var pos: usize = 0;

        if (self.state == .head) {
            const consumed = self.head_parser.feed(chunk);
            if (self.head_len + consumed > self.scratch.len) return .invalid;
            @memcpy(self.scratch[self.head_len..][0..consumed], chunk[0..consumed]);
            self.head_len += consumed;
            pos = consumed;

            if (self.head_parser.state != .finished) return .needs_more;
            if (!self.parseHead(self.scratch[0..self.head_len])) return .invalid;
        }

        switch (self.state) {
            .head => unreachable,
            .body_none => return .{ .complete = .{
                .status = self.status,
                .keep_alive = self.keep_alive,
                .bytes_consumed = pos,
            } },
            .body_fixed => {
                const available = chunk.len - pos;
                const to_consume = @min(available, self.fixed_remaining);
                pos += to_consume;
                self.fixed_remaining -= @intCast(to_consume);
                if (self.fixed_remaining == 0) return .{ .complete = .{
                    .status = self.status,
                    .keep_alive = self.keep_alive,
                    .bytes_consumed = pos,
                } };
                return .needs_more;
            },
            .body_eof => {
                // No Content-Length + Connection: close. Consume all bytes;
                // completion is signalled by the caller via eof().
                self.body_eof_consumed += chunk.len - pos;
                return .needs_more;
            },
            .body_chunked => {
                while (pos < chunk.len) {
                    switch (self.chunk_phase) {
                        .size_line => {
                            const b = chunk[pos];
                            pos += 1;
                            if (self.chunk_skip_to_lf) {
                                if (b == '\n') {
                                    self.chunk_skip_to_lf = false;
                                    if (self.chunk_size == 0) {
                                        self.chunk_phase = .trailers;
                                        self.trail_last_was_lf = true;
                                        self.trail_cr_after_lf = false;
                                    } else {
                                        self.chunk_data_remaining = self.chunk_size;
                                        self.chunk_size = 0;
                                        self.chunk_phase = .data;
                                    }
                                }
                            } else switch (b) {
                                '0'...'9' => self.chunk_size = self.chunk_size * 16 + (b - '0'),
                                'a'...'f' => self.chunk_size = self.chunk_size * 16 + (b - 'a' + 10),
                                'A'...'F' => self.chunk_size = self.chunk_size * 16 + (b - 'A' + 10),
                                '\r' => {},
                                '\n' => if (self.chunk_size == 0) {
                                    self.chunk_phase = .trailers;
                                    self.trail_last_was_lf = true;
                                    self.trail_cr_after_lf = false;
                                } else {
                                    self.chunk_data_remaining = self.chunk_size;
                                    self.chunk_size = 0;
                                    self.chunk_phase = .data;
                                },
                                ';', ' ', '\t' => self.chunk_skip_to_lf = true,
                                else => return .invalid,
                            }
                        },
                        .data => {
                            const available = chunk.len - pos;
                            const to_consume = @min(available, self.chunk_data_remaining);
                            pos += to_consume;
                            self.chunk_data_remaining -= @intCast(to_consume);
                            if (self.chunk_data_remaining == 0) {
                                self.chunk_phase = .data_crlf;
                                self.chunk_crlf_remaining = 2;
                            }
                        },
                        .data_crlf => {
                            const available = chunk.len - pos;
                            const to_consume = @min(available, @as(usize, self.chunk_crlf_remaining));
                            pos += to_consume;
                            self.chunk_crlf_remaining -= @intCast(to_consume);
                            if (self.chunk_crlf_remaining == 0) {
                                self.chunk_phase = .size_line;
                                self.chunk_size = 0;
                                self.chunk_skip_to_lf = false;
                            }
                        },
                        .trailers => {
                            const b = chunk[pos];
                            pos += 1;
                            if (b == '\r') {
                                if (self.trail_last_was_lf) self.trail_cr_after_lf = true;
                                self.trail_last_was_lf = false;
                            } else if (b == '\n') {
                                if (self.trail_cr_after_lf) {
                                    return .{ .complete = .{
                                        .status = self.status,
                                        .keep_alive = self.keep_alive,
                                        .bytes_consumed = pos,
                                    } };
                                }
                                self.trail_last_was_lf = true;
                                self.trail_cr_after_lf = false;
                            } else {
                                self.trail_last_was_lf = false;
                                self.trail_cr_after_lf = false;
                            }
                        },
                    }
                }
                return .needs_more;
            },
        }
    }
};

fn feedAll(parser: *ResponseParser, data: []const u8) iface.ParseStep {
    var offset: usize = 0;
    while (offset < data.len) {
        const chunk_size = @min(data.len - offset, 16); // small chunks to stress state machine
        const result = parser.feed(data[offset..][0..chunk_size]);
        switch (result) {
            .needs_more => offset += chunk_size,
            .complete => |c| {
                _ = c;
                return result;
            },
            .invalid => return result,
        }
    }
    return .needs_more;
}

test "parse simple response with content-length" {
    const src = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
            try std.testing.expectEqual(src.len, c.bytes_consumed);
            try std.testing.expect(c.keep_alive);
        },
        else => return error.UnexpectedResult,
    }
}

test "parse chunked response" {
    const src = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n3\r\nabc\r\n0\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
            try std.testing.expectEqual(src.len, c.bytes_consumed);
            try std.testing.expect(c.keep_alive);
        },
        else => return error.UnexpectedResult,
    }
}

test "parse chunked response with trailers" {
    const src = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nExpires: 0\r\nX-Foo: bar\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
            try std.testing.expectEqual(src.len, c.bytes_consumed);
        },
        else => return error.UnexpectedResult,
    }
}

test "parse connection close" {
    const src = "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 3\r\n\r\nabc";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expect(!c.keep_alive);
            try std.testing.expectEqual(src.len, c.bytes_consumed);
        },
        else => return error.UnexpectedResult,
    }
}

test "parse http 1.0 defaults to close" {
    const src = "HTTP/1.0 404 Not Found\r\nContent-Length: 0\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 404), c.status);
            try std.testing.expect(!c.keep_alive);
        },
        else => return error.UnexpectedResult,
    }
}

test "incremental feed across small chunks" {
    const src = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = feedAll(&p, src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
            try std.testing.expect(c.keep_alive);
        },
        else => return error.UnexpectedResult,
    }
}

test "bytes_consumed stops before next response" {
    const src = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabcHTTP/1.1 200 OK\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            const expected = "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc".len;
            try std.testing.expectEqual(expected, c.bytes_consumed);
        },
        else => return error.UnexpectedResult,
    }
}

test "204 no body" {
    const src = "HTTP/1.1 204 No Content\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 204), c.status);
            try std.testing.expectEqual(src.len, c.bytes_consumed);
        },
        else => return error.UnexpectedResult,
    }
}

test "chunked incremental" {
    const src = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n3\r\nabc\r\n0\r\n\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const result = feedAll(&p, src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
        },
        else => return error.UnexpectedResult,
    }
}

test "reset and reuse" {
    const src = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    _ = p.feed(src);
    p.reset();
    const result = p.feed(src);
    switch (result) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
        },
        else => return error.UnexpectedResult,
    }
}

test "body_eof: eof() signals completion with byte count" {
    const src = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nsome body data";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    const r1 = p.feed(src);
    try std.testing.expectEqual(iface.ParseStep.needs_more, r1);
    const r2 = p.eof();
    switch (r2) {
        .complete => |c| {
            try std.testing.expectEqual(@as(u16, 200), c.status);
            try std.testing.expect(!c.keep_alive);
            // bytes_consumed = length of body ("some body data")
            try std.testing.expectEqual(@as(usize, "some body data".len), c.bytes_consumed);
        },
        else => return error.UnexpectedResult,
    }
}

test "body_eof: eof() on truncated head is invalid" {
    const src = "HTTP/1.1 200 OK\r\n";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    _ = p.feed(src);
    const r = p.eof();
    try std.testing.expectEqual(iface.ParseStep.invalid, r);
}

test "body_eof: eof() on truncated content-length is invalid" {
    const src = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nshort";
    var scratch: [4096]u8 = undefined;
    var p = ResponseParser.init(&scratch);
    _ = p.feed(src);
    const r = p.eof();
    try std.testing.expectEqual(iface.ParseStep.invalid, r);
}
