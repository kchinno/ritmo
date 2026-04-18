//! Formats HTTP/1.1 request lines. `format` writes directly to a caller-
//! supplied writer; `build` is a convenience wrapper that allocates.
const std = @import("std");
const iface = @import("iface.zig");

pub const version = "0.1.0";

/// Write a complete HTTP/1.1 request into `w`.
/// When `body` is non-null, injects `Content-Type: application/json` and
/// `Content-Length: <body.len>` unless the caller supplied those headers
/// explicitly. The body bytes are written verbatim after the blank line.
pub fn format(
    w: *std.Io.Writer,
    method: iface.Method,
    url: iface.Url,
    headers: []const []const u8,
    body: ?[]const u8,
) !void {
    try w.print("{s} {s} HTTP/1.1\r\n", .{ method.name(), url.path });

    var host_set = false;
    var ua_set = false;
    var accept_set = false;
    var ct_set = false;
    var cl_set = false;

    for (headers) |h| {
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse continue;
        const hname = std.mem.trim(u8, h[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(hname, "host")) {
            host_set = true;
        } else if (std.ascii.eqlIgnoreCase(hname, "user-agent")) {
            ua_set = true;
        } else if (std.ascii.eqlIgnoreCase(hname, "accept")) {
            accept_set = true;
        } else if (std.ascii.eqlIgnoreCase(hname, "content-type")) {
            ct_set = true;
        } else if (std.ascii.eqlIgnoreCase(hname, "content-length")) {
            cl_set = true;
        }
        try w.print("{s}\r\n", .{h});
    }

    if (!host_set) {
        const default_port: u16 = if (url.scheme == .http) 80 else 443;
        const ipv6 = std.mem.indexOfScalar(u8, url.host, ':') != null;
        if (url.port == default_port) {
            if (ipv6) {
                try w.print("Host: [{s}]\r\n", .{url.host});
            } else {
                try w.print("Host: {s}\r\n", .{url.host});
            }
        } else {
            if (ipv6) {
                try w.print("Host: [{s}]:{d}\r\n", .{ url.host, url.port });
            } else {
                try w.print("Host: {s}:{d}\r\n", .{ url.host, url.port });
            }
        }
    }
    if (!ua_set) try w.writeAll("User-Agent: ritmo/" ++ version ++ "\r\n");
    if (!accept_set) try w.writeAll("Accept: */*\r\n");

    if (body) |b| {
        if (!ct_set) try w.writeAll("Content-Type: application/json\r\n");
        if (!cl_set) try w.print("Content-Length: {d}\r\n", .{b.len});
        try w.writeAll("\r\n");
        try w.writeAll(b);
    } else {
        try w.writeAll("\r\n");
    }
}

/// Convenience wrapper: build a body-less GET request into an owned slice.
pub fn build(
    allocator: std.mem.Allocator,
    url: iface.Url,
    headers: []const []const u8,
) ![]u8 {
    var w: std.Io.Writer.Allocating = .init(allocator);
    errdefer w.deinit();
    try format(&w.writer, .get, url, headers, null);
    return try w.toOwnedSlice();
}

test "build default GET" {
    const url: iface.Url = .{ .scheme = .http, .host = "example.com", .port = 80, .path = "/foo" };
    const req = try build(std.testing.allocator, url, &.{});
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.startsWith(u8, req, "GET /foo HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: example.com\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nUser-Agent: ritmo/") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nAccept: */*\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, req, "\r\n\r\n"));
}

test "build non-default port includes port in Host" {
    const url: iface.Url = .{ .scheme = .http, .host = "127.0.0.1", .port = 8080, .path = "/" };
    const req = try build(std.testing.allocator, url, &.{});
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: 127.0.0.1:8080\r\n") != null);
}

test "user header overrides default" {
    const url: iface.Url = .{ .scheme = .http, .host = "x", .port = 80, .path = "/" };
    const req = try build(std.testing.allocator, url, &.{"Host: override.example"});
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: override.example\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: x\r\n") == null);
}

test "ipv6 host gets brackets" {
    const url: iface.Url = .{ .scheme = .http, .host = "::1", .port = 8080, .path = "/" };
    const req = try build(std.testing.allocator, url, &.{});
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: [::1]:8080\r\n") != null);
}

test "user header with leading space still suppresses default" {
    const url: iface.Url = .{ .scheme = .http, .host = "x", .port = 80, .path = "/" };
    const req = try build(std.testing.allocator, url, &.{" Host : override.example"});
    defer std.testing.allocator.free(req);
    try std.testing.expect(std.mem.indexOf(u8, req, "\r\nHost: x\r\n") == null);
}

test "format POST with body injects Content-Type and Content-Length" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const url: iface.Url = .{ .scheme = .http, .host = "api.example.com", .port = 80, .path = "/submit" };
    const body = "{\"key\":\"value\"}";
    try format(&w, .post, url, &.{}, body);
    const out = w.buffered();
    try std.testing.expect(std.mem.startsWith(u8, out, "POST /submit HTTP/1.1\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\r\nContent-Type: application/json\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\r\nContent-Length: 15\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\r\n" ++ body));
}

test "format: user-supplied Content-Type suppresses auto-inject" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const url: iface.Url = .{ .scheme = .http, .host = "x", .port = 80, .path = "/" };
    try format(&w, .post, url, &.{"Content-Type: text/plain"}, "hello");
    const out = w.buffered();
    // Only one Content-Type line
    const first = std.mem.indexOf(u8, out, "Content-Type:").?;
    try std.testing.expect(std.mem.indexOf(u8, out[first + 1 ..], "Content-Type:") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "text/plain") != null);
}

test "format GET with null body has no Content headers" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const url: iface.Url = .{ .scheme = .http, .host = "x", .port = 80, .path = "/" };
    try format(&w, .get, url, &.{}, null);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "Content-") == null);
    try std.testing.expect(std.mem.endsWith(u8, out, "\r\n\r\n"));
}
