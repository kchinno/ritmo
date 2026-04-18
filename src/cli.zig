//! CLI parsing via zig-clap. Flag names mirror wrk2; clap handles short/long
//! dispatch, clustering, and `=`/space separators.
const std = @import("std");
const clap = @import("clap");
const iface = @import("iface.zig");
const units = @import("units.zig");

pub const Scheme = iface.Scheme;
pub const Url = iface.Url;
pub const Config = iface.Config;

pub const Action = union(enum) {
    run: iface.Config,
    show_help,
    show_version,
};

pub const params = clap.parseParamsComptime(
    \\-h, --help                  Print this help and exit.
    \\-v, --version               Print version and exit.
    \\-c, --connections <NUM>     Connections to keep open (default: 10).
    \\-t, --threads <NUM>         Number of OS threads (default: 2).
    \\-d, --duration <TIME>       Test duration, e.g. 30s, 2m (default: 10s).
    \\-R, --rate <NUM>            Target throughput in req/sec (required).
    \\-H, --header <STR>...       Extra HTTP header (may repeat).
    \\-L, --latency               Print detailed latency distribution.
    \\    --timeout <TIME>        Per-request timeout (default: 2s).
    \\-m, --method <METHOD>       HTTP method: GET or POST (default: POST with --jsonl, GET otherwise).
    \\    --jsonl <STR>           JSONL file; each line sent verbatim as the request body.
    \\    --max-body-bytes <NUM>  Max body bytes per JSONL line (default: 1048576).
    \\<URL>
    \\
);

fn scanMetric(in: []const u8) !u64 {
    return units.scanMetric(in);
}
fn scanTimeSec(in: []const u8) !u64 {
    return units.scanTime(in);
}
fn parseMethod(in: []const u8) !iface.Method {
    if (std.ascii.eqlIgnoreCase(in, "GET")) return .get;
    if (std.ascii.eqlIgnoreCase(in, "POST")) return .post;
    return error.InvalidMethod;
}

pub const parsers = .{
    .NUM = scanMetric,
    .TIME = scanTimeSec,
    .STR = clap.parsers.string,
    .URL = clap.parsers.string,
    .METHOD = parseMethod,
};

pub fn parse(gpa: std.mem.Allocator, arg_iter: *std.process.ArgIterator) !Action {
    var arena = std.heap.ArenaAllocator.init(gpa);

    var diag: clap.Diagnostic = .{};
    const res = clap.parseEx(clap.Help, &params, parsers, arg_iter, .{
        .diagnostic = &diag,
        .allocator = arena.allocator(),
    }) catch |err| {
        arena.deinit();
        return err;
    };

    if (res.args.help != 0) {
        arena.deinit();
        return .show_help;
    }
    if (res.args.version != 0) {
        arena.deinit();
        return .show_version;
    }

    const url_raw = res.positionals.@"0" orelse {
        arena.deinit();
        return error.MissingUrl;
    };
    const rate = res.args.rate orelse {
        arena.deinit();
        return error.MissingRate;
    };
    const threads = res.args.threads orelse 2;
    const connections = res.args.connections orelse 10;
    const duration_s = res.args.duration orelse 10;
    const timeout_s = res.args.timeout orelse 2;
    const jsonl_path: ?[]const u8 = res.args.jsonl;
    const max_body_bytes: usize = if (res.args.@"max-body-bytes") |n| @intCast(n) else 1 << 20;
    const method: iface.Method = if (res.args.method) |m|
        m
    else if (jsonl_path != null)
        .post
    else
        .get;

    if (threads == 0) {
        arena.deinit();
        return error.InvalidThreads;
    }
    if (duration_s == 0) {
        arena.deinit();
        return error.InvalidDuration;
    }
    if (connections < threads or connections % threads != 0) {
        arena.deinit();
        return error.ConnectionsNotMultipleOfThreads;
    }
    if (rate == 0 or rate < threads) {
        arena.deinit();
        return error.InvalidRate;
    }

    const url = parseUrl(url_raw) catch {
        arena.deinit();
        return error.InvalidUrl;
    };

    // Config adopts the arena: headers/url_raw/url/jsonl_path slices all live inside it.
    return .{ .run = .{
        .threads = threads,
        .connections = connections,
        .duration_s = duration_s,
        .timeout_ms = timeout_s * 1000,
        .rate = rate,
        .latency = res.args.latency != 0,
        .headers = res.args.header,
        .url_raw = url_raw,
        .url = url,
        .method = method,
        .jsonl_path = jsonl_path,
        .max_body_bytes = max_body_bytes,
        .arena = arena,
    } };
}

pub fn printHelp(w: *std.Io.Writer) !void {
    return clap.help(w, clap.Help, &params, .{});
}

pub const UrlParseError = error{InvalidUrl};

/// http[s]://host[:port][/path]. Delegates to std.Uri.parse; no allocation.
pub fn parseUrl(raw: []const u8) UrlParseError!iface.Url {
    const uri = std.Uri.parse(raw) catch return error.InvalidUrl;

    const scheme: iface.Scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
        .http
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        .https
    else
        return error.InvalidUrl;

    var host: []const u8 = switch (uri.host orelse return error.InvalidUrl) {
        .raw, .percent_encoded => |s| s,
    };

    // std.Uri keeps enclosing brackets for IPv6 addresses; strip them.
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']')
        host = host[1 .. host.len - 1];

    const default_port: u16 = if (scheme == .http) 80 else 443;
    const port: u16 = uri.port orelse default_port;

    const path_component = uri.path;
    const path_raw: []const u8 = switch (path_component) {
        .raw, .percent_encoded => |s| s,
    };
    const path: []const u8 = if (path_raw.len == 0) "/" else path_raw;

    return .{ .scheme = scheme, .host = host, .port = port, .path = path };
}

test "parseUrl basic http" {
    const u = try parseUrl("http://127.0.0.1:8080/index.html");
    try std.testing.expectEqualStrings("127.0.0.1", u.host);
    try std.testing.expectEqual(@as(u16, 8080), u.port);
    try std.testing.expectEqualStrings("/index.html", u.path);
    try std.testing.expectEqual(iface.Scheme.http, u.scheme);
}

test "parseUrl https default port" {
    const u = try parseUrl("https://example.com/foo");
    try std.testing.expectEqual(iface.Scheme.https, u.scheme);
    try std.testing.expectEqual(@as(u16, 443), u.port);
    try std.testing.expectEqualStrings("/foo", u.path);
}

test "parseUrl no path" {
    const u = try parseUrl("http://example.com");
    try std.testing.expectEqualStrings("example.com", u.host);
    try std.testing.expectEqualStrings("/", u.path);
    try std.testing.expectEqual(@as(u16, 80), u.port);
}

test "parseUrl IPv6 strips brackets" {
    const u = try parseUrl("http://[::1]:8080/");
    try std.testing.expectEqualStrings("::1", u.host);
    try std.testing.expectEqual(@as(u16, 8080), u.port);
    try std.testing.expectEqual(iface.Scheme.http, u.scheme);
}
