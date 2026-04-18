//! Shared type contracts between ritmo's I/O layer (`worker`, `connection`)
//! and its data/format layer (`cli`, `http`, `request`, `report`, `stats`).
//! Both halves import this module. Nothing here performs I/O; the only
//! side-effecting resource is the CLI arena that backs string slices in
//! `Config`.
//!
//! Types in this module:
//!   - `Scheme`, `Url`, `Config` — produced by the CLI parser, consumed by
//!     the I/O layer.
//!   - `Errors` — per-connection counter shape; written by the connection
//!     state machine, read by the reporter at end-of-run.
//!   - `MAX_LATENCY_US` — upper bound for HdrHistogram tracking, used by
//!     both halves.
//!   - `ParseStep`, `Complete` — output of the incremental HTTP/1.1 response
//!     parser in `http.zig`; the I/O layer drives the parser via the
//!     contract documented on `ParseStep`.
const std = @import("std");

pub const Scheme = enum { http, https };

pub const Method = enum {
    get,
    post,

    pub fn name(self: Method) []const u8 {
        return switch (self) {
            .get => "GET",
            .post => "POST",
        };
    }
};

pub const Url = struct {
    scheme: Scheme,
    host: []const u8,
    port: u16,
    path: []const u8,
};

/// All slices in `Config` (including those reachable via `headers`, `url`,
/// and `url_raw`) point into `arena`. Caller must call `deinit` after the
/// run to free them.
pub const Config = struct {
    threads: u64,
    connections: u64,
    duration_s: u64,
    timeout_ms: u64,
    rate: u64,
    latency: bool,
    headers: []const []const u8,
    url_raw: []const u8,
    url: Url,
    arena: std.heap.ArenaAllocator,
    /// HTTP method. Defaults to `.get` when `jsonl_path` is null and `.post`
    /// when it is set.
    method: Method = .get,
    /// Path to a JSONL file. Each line is sent verbatim as the body of one
    /// request. Workers stream from the file independently, starting at
    /// staggered offsets and wrapping to the start on EOF. `null` means
    /// body-less requests (the original behaviour).
    jsonl_path: ?[]const u8 = null,
    /// Maximum size (in bytes) of a single JSONL line / request body. Lines
    /// larger than this fail at runtime when first encountered. Default 1 MiB.
    max_body_bytes: usize = 1 << 20,

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }
};

/// Per-connection error counters. Written by the connection state machine
/// (one worker OS thread per worker, one libxev loop per worker), read by
/// the reporter after all workers have joined. No synchronization needed
/// across writers — each connection has its own `Errors` value.
pub const Errors = struct {
    connect: u64 = 0,
    read: u64 = 0,
    write: u64 = 0,
    status: u64 = 0,
    timeout: u64 = 0,
};

/// Upper bound for HdrHistogram tracking, in microseconds. One day is well
/// above any realistic response time and matches wrk2's tracking range.
pub const MAX_LATENCY_US: i64 = 24 * 60 * 60 * 1_000_000;

/// Result of feeding a byte chunk to the incremental HTTP response parser.
///
/// Driver protocol:
///   1. Call `parser.feed(chunk)` after each completed read.
///   2. On `.needs_more`: the parser consumed all of `chunk`. Issue another
///      read and call `feed` again with the next chunk.
///   3. On `.complete`: one full response has been parsed. `bytes_consumed`
///      indicates how many bytes of *this* `chunk` belonged to the response;
///      remaining bytes (`chunk[bytes_consumed..]`) belong to whatever comes
///      next on the wire and must be carried into the next `feed` cycle
///      (after `parser.reset()`).
///   4. On `.invalid`: protocol error. Increment `Errors.read`, close the
///      connection. The parser is not reusable until `reset`.
///
/// EOF handling (HTTP/1.0 + Connection: close + no Content-Length):
///   When a socket read returns EOF, call `parser.eof()`. The result is:
///     - `.complete` if the parser was waiting for an EOF body terminator,
///       OR if the response was already finished (idempotent).
///       `bytes_consumed` is the total body bytes accumulated across all
///       prior `feed` calls in this response (NOT a per-chunk delta).
///     - `.invalid` if EOF arrived mid-head, mid-content-length-body, or
///       mid-chunked-body — the response is truncated.
pub const ParseStep = union(enum) {
    needs_more,
    complete: Complete,
    invalid,
};

pub const Complete = struct {
    /// HTTP status code from the response line.
    status: u16,
    /// Whether the connection may be reused per HTTP/1.x rules (HTTP/1.0
    /// default close, HTTP/1.1 default keep-alive, modulated by
    /// `Connection: close|keep-alive`).
    keep_alive: bool,
    /// Bytes of the most recent `feed` chunk that belong to this response
    /// (status line + headers + body + chunk framing + trailers). Caller
    /// adds this to its running per-connection byte counter.
    bytes_consumed: usize,
};
