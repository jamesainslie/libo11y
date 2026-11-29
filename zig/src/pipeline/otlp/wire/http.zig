//! A small HTTP/1.1 client for the OTLP/HTTP transport.
//!
//! `std.http.Client` cannot run over tls.zig, so this file has the pieces
//! the transport needs: endpoint parsing, request writing, response
//! reading, gzip, `Retry-After` parsing and a connection that carries the
//! bytes over plain TCP or tls.zig. It reuses std's HTTP head and body
//! parsers. The retry and deadline logic lives in transport.zig.

const std = @import("std");
const builtin = @import("builtin");
const tls = @import("tls");
const Io = std.Io;
const net = Io.net;
const posix = std.posix;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Deadline = Io.Clock.Timestamp;

/// One request header.
pub const Header = struct { name: []const u8, value: []const u8 };

/// A parsed `http://` or `https://` endpoint URL. Every slice points into
/// the URL passed to `parse`.
pub const Endpoint = struct {
    /// True for https.
    secure: bool,
    /// The host without IPv6 brackets, for DNS or an IP literal.
    host: []const u8,
    /// The port, 80 or 443 when the URL has none.
    port: u16,
    /// `host[:port]` as written in the URL, for the Host header.
    authority: []const u8,
    /// The path and query. It can be empty or start with `?`, in which
    /// case the request line gets a leading `/`.
    target: []const u8,

    /// The only parse error.
    pub const ParseError = error{InvalidEndpoint};

    /// Parses an absolute http or https URL. The scheme is case-insensitive,
    /// a fragment is dropped, and user information (`user@`) is rejected.
    pub fn parse(url: []const u8) ParseError!Endpoint {
        const sep = std.mem.indexOf(u8, url, "://") orelse return error.InvalidEndpoint;
        const scheme = url[0..sep];
        const secure = if (std.ascii.eqlIgnoreCase(scheme, "https"))
            true
        else if (std.ascii.eqlIgnoreCase(scheme, "http"))
            false
        else
            return error.InvalidEndpoint;

        const rest = url[sep + 3 ..];
        const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
        const authority = rest[0..authority_end];
        if (authority.len == 0) return error.InvalidEndpoint;
        if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidEndpoint;
        if (hasControlOrSpace(authority)) return error.InvalidEndpoint;

        var host: []const u8 = authority;
        var port_text: ?[]const u8 = null;
        if (authority[0] == '[') {
            const close = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidEndpoint;
            host = authority[1..close];
            const after = authority[close + 1 ..];
            if (after.len > 0) {
                if (after[0] != ':') return error.InvalidEndpoint;
                port_text = after[1..];
            }
            if (std.mem.indexOfScalar(u8, host, ':') == null) return error.InvalidEndpoint;
        } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon| {
            host = authority[0..colon];
            port_text = authority[colon + 1 ..];
        }
        if (host.len == 0) return error.InvalidEndpoint;
        if (authority[0] != '[') {
            if (std.mem.indexOfAny(u8, host, "[]") != null) return error.InvalidEndpoint;
            net.HostName.validate(host) catch return error.InvalidEndpoint;
        }

        var port: u16 = if (secure) 443 else 80;
        if (port_text) |text| if (text.len > 0) {
            for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidEndpoint;
            port = std.fmt.parseInt(u16, text, 10) catch return error.InvalidEndpoint;
            if (port == 0) return error.InvalidEndpoint;
        };

        var target = rest[authority_end..];
        if (std.mem.indexOfScalar(u8, target, '#')) |hash| target = target[0..hash];
        if (hasControlOrSpace(target)) return error.InvalidEndpoint;

        return .{
            .secure = secure,
            .host = host,
            .port = port,
            .authority = authority,
            .target = target,
        };
    }
};

fn hasControlOrSpace(text: []const u8) bool {
    for (text) |ch| if (ch <= ' ' or ch == 0x7f) return true;
    return false;
}

/// Reports whether `name` is a valid HTTP header name (an RFC 9110 token).
pub fn validHeaderName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| {
        const ok = std.ascii.isAlphanumeric(ch) or switch (ch) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
        if (!ok) return false;
    }
    return true;
}

/// Reports whether `value` can be sent as a header value: no CR, LF or NUL.
pub fn validHeaderValue(value: []const u8) bool {
    return std.mem.indexOfAny(u8, value, "\r\n\x00") == null;
}

/// What `writeRequest` sends.
pub const Request = struct {
    /// The parsed endpoint, for the request line and Host header.
    endpoint: *const Endpoint,
    /// The Content-Type header value.
    content_type: []const u8,
    /// Adds `Content-Encoding: gzip`. The body must already be compressed.
    gzip: bool,
    /// The default User-Agent header value.
    user_agent: []const u8,
    /// Extra headers. A `User-Agent` here replaces the default one, as in
    /// Go. Host, Content-Type, Content-Length, Transfer-Encoding and
    /// Connection are owned by the client and skipped, and so is
    /// Content-Encoding when the body is gzipped.
    headers: []const Header,
    /// The body, sent with Content-Length.
    body: []const u8,
};

/// Writes one POST request with a Content-Length body and flushes `w`.
pub fn writeRequest(w: *Io.Writer, req: Request) Io.Writer.Error!void {
    const slash = req.endpoint.target.len == 0 or req.endpoint.target[0] == '?';
    try w.print("POST {s}{s} HTTP/1.1\r\nHost: {s}\r\n", .{
        if (slash) "/" else "",
        req.endpoint.target,
        req.endpoint.authority,
    });
    var user_agent = req.user_agent;
    for (req.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "user-agent")) user_agent = h.value;
    }
    try w.print("User-Agent: {s}\r\n", .{user_agent});
    for (req.headers) |h| {
        if (reserved(h.name, req.gzip)) continue;
        try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    }
    try w.print("Content-Type: {s}\r\n", .{req.content_type});
    if (req.gzip) try w.writeAll("Content-Encoding: gzip\r\n");
    try w.print("Content-Length: {d}\r\n\r\n", .{req.body.len});
    try w.writeAll(req.body);
    try w.flush();
}

fn reserved(name: []const u8, gzip_body: bool) bool {
    const always = [_][]const u8{ "user-agent", "host", "content-type", "content-length", "transfer-encoding", "connection" };
    for (always) |r| if (std.ascii.eqlIgnoreCase(name, r)) return true;
    return gzip_body and std.ascii.eqlIgnoreCase(name, "content-encoding");
}

/// A response read by `readResponse`.
pub const Response = struct {
    status: u16,
    /// Whether the connection can carry another request.
    keep_alive: bool,
    /// The parsed `Retry-After` header, if present and valid.
    retry_after: ?Io.Duration,
    /// The response Content-Type, empty when absent, owned like `body`.
    content_type: []u8,
    /// The decoded body, owned by the allocator passed to `readResponse`.
    body: []u8,

    /// Frees the content type and the body.
    pub fn deinit(r: *Response, gpa: Allocator) void {
        gpa.free(r.content_type);
        gpa.free(r.body);
        r.* = undefined;
    }
};

/// Errors from `readResponse`.
pub const ReadError = error{
    /// The connection ended before the first byte of the response.
    ConnectionClosing,
    /// The connection failed or ended inside the response. The stream's
    /// reader or writer holds the cause.
    ReadFailed,
    /// The response is not valid HTTP/1.1, or uses an encoding this client
    /// cannot decode.
    InvalidResponse,
    /// The body is longer than the limit.
    ResponseTooLarge,
    OutOfMemory,
};

/// Options for `readResponse`.
pub const ReadOptions = struct {
    /// The longest body accepted.
    max_body: usize,
    /// The current real time in seconds since the epoch, for an HTTP-date
    /// `Retry-After`.
    now_seconds: i64,
    /// The buffer of the body reader. It must hold at least 16 bytes.
    transfer_buffer: []u8,
};

/// Reads one response from `r`, skipping 1xx interim responses, and
/// decodes a chunked or gzip body. A body that runs until the connection
/// closes clears `keep_alive`.
pub fn readResponse(r: *std.http.Reader, gpa: Allocator, options: ReadOptions) ReadError!Response {
    while (true) {
        r.state = .ready;
        const head_bytes = r.receiveHead() catch |err| return switch (err) {
            error.HttpConnectionClosing => error.ConnectionClosing,
            error.HttpRequestTruncated, error.ReadFailed => error.ReadFailed,
            error.HttpHeadersOversize => error.InvalidResponse,
        };
        if (head_bytes.len < 12) return error.InvalidResponse;
        for (head_bytes[9..12]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidResponse;
        const head = std.http.Client.Response.Head.parse(head_bytes) catch return error.InvalidResponse;
        const code: u16 = @backingInt(head.status);
        if (code < 100) return error.InvalidResponse;
        if (code < 200) {
            if (code == 101) return error.InvalidResponse;
            continue;
        }

        var retry_after: ?Io.Duration = null;
        var it = std.http.HeaderIterator.init(head_bytes);
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) retry_after = parseRetryAfter(h.value, options.now_seconds);
        }

        const content_type = try gpa.dupe(u8, head.content_type orelse "");
        errdefer gpa.free(content_type);

        var keep_alive = head.keep_alive;
        if (code == 204 or code == 304) {
            r.state = .ready;
            return .{ .status = code, .keep_alive = keep_alive, .retry_after = retry_after, .content_type = content_type, .body = &.{} };
        }
        if (head.transfer_encoding == .none and head.content_length == null) keep_alive = false;

        const body = switch (head.content_encoding) {
            .identity => try readAll(r.bodyReader(options.transfer_buffer, head.transfer_encoding, head.content_length), r, gpa, options.max_body),
            .gzip, .deflate => body: {
                const window = try gpa.alloc(u8, flate.max_window_len);
                defer gpa.free(window);
                var decompress: std.http.Decompress = undefined;
                const reader = r.bodyReaderDecompressing(
                    options.transfer_buffer,
                    head.transfer_encoding,
                    head.content_length,
                    head.content_encoding,
                    &decompress,
                    window,
                );
                break :body try readAll(reader, r, gpa, options.max_body);
            },
            .zstd, .compress => return error.InvalidResponse,
        };
        return .{ .status = code, .keep_alive = keep_alive, .retry_after = retry_after, .content_type = content_type, .body = body };
    }
}

fn readAll(reader: *Io.Reader, r: *std.http.Reader, gpa: Allocator, max: usize) ReadError![]u8 {
    return reader.allocRemaining(gpa, .limited(max)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.ResponseTooLarge,
        error.ReadFailed => if (r.body_err != null) error.InvalidResponse else error.ReadFailed,
    };
}

/// Parses a `Retry-After` value: a number of seconds, or an IMF-fixdate
/// such as `Sun, 06 Nov 1994 08:49:37 GMT`, relative to `now_seconds`.
/// A date in the past gives zero. Anything else gives null, which Go
/// treats as no throttle. The obsolete RFC 850 and asctime date forms are
/// not supported.
pub fn parseRetryAfter(value: []const u8, now_seconds: i64) ?Io.Duration {
    const text = std.mem.trim(u8, value, " \t");
    if (text.len == 0) return null;
    if (allDigits(text)) {
        const max_seconds = std.math.maxInt(i64) / std.time.ns_per_s;
        const seconds = std.fmt.parseInt(i64, text, 10) catch max_seconds;
        return .fromSeconds(@min(seconds, max_seconds));
    }
    const at = parseImfFixdate(text) orelse return null;
    return .fromSeconds(@max(at - now_seconds, 0));
}

fn allDigits(text: []const u8) bool {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// Parses `Sun, 06 Nov 1994 08:49:37 GMT` into seconds since the epoch.
fn parseImfFixdate(text: []const u8) ?i64 {
    if (text.len != 29) return null;
    if (text[3] != ',' or text[4] != ' ' or text[7] != ' ' or text[11] != ' ' or
        text[16] != ' ' or text[19] != ':' or text[22] != ':' or !std.mem.eql(u8, text[25..], " GMT"))
        return null;
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    var month: ?u32 = null;
    for (months, 1..) |m, i| {
        if (std.mem.eql(u8, text[8..11], m)) month = @intCast(i);
    }
    const day = digits(text[5..7]) orelse return null;
    const year = digits(text[12..16]) orelse return null;
    const hour = digits(text[17..19]) orelse return null;
    const minute = digits(text[20..22]) orelse return null;
    const second = digits(text[23..25]) orelse return null;
    const mon = month orelse return null;
    if (day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    return daysFromCivil(year, mon, day) * 86400 + hour * 3600 + minute * 60 + second;
}

fn digits(text: []const u8) ?i64 {
    if (!allDigits(text)) return null;
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's
/// days_from_civil).
fn daysFromCivil(year_in: i64, month: u32, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Compresses `data` into a new gzip stream owned by the caller.
pub fn gzip(gpa: Allocator, data: []const u8) error{OutOfMemory}![]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 64 + data.len / 2);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const compress = try gpa.create(flate.Compress);
    defer gpa.destroy(compress);
    compress.* = flate.Compress.init(&out.writer, window, .gzip, .default) catch return error.OutOfMemory;
    compress.writer.writeAll(data) catch return error.OutOfMemory;
    compress.finish() catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Decompresses a whole gzip stream into memory owned by the caller.
pub fn gunzip(gpa: Allocator, data: []const u8, max: usize) error{ OutOfMemory, InvalidData }![]u8 {
    var in: Io.Reader = .fixed(data);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var decompress: flate.Decompress = .init(&in, .gzip, window);
    return decompress.reader.allocRemaining(gpa, .limited(max)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong, error.ReadFailed => error.InvalidData,
    };
}

/// The TLS settings of a connection.
pub const TlsConfig = struct {
    /// Verifies the server certificate.
    root_ca: tls.config.cert.Bundle,
    /// The client certificate and key, for mutual TLS.
    auth: ?*tls.config.CertKeyPair = null,
};

/// How a connection failed, for retry decisions and messages.
pub const Failure = struct {
    kind: Kind,
    /// The name of the underlying error, or a short phrase.
    name: []const u8,

    /// The class of a failure.
    pub const Kind = enum {
        /// The task was canceled.
        canceled,
        /// A temporary condition that Go's `Temporary()` would report, such
        /// as a timeout or a file descriptor limit. Worth a retry.
        temporary,
        /// The peer closed or reset the connection. On a reused connection
        /// this means it went stale while idle, and a redial is safe.
        closed,
        /// Anything else, such as a refused connection, an unknown host or
        /// a TLS failure.
        fatal,
    };
};

/// One TCP connection, with TLS when the endpoint is https. It owns every
/// buffer, so it lives on the heap and never moves.
pub const Connection = struct {
    io: Io,
    stream: net.Stream,
    secure: bool,
    /// Set once the TLS reader and writer exist.
    handshaken: bool = false,
    /// Set after the first complete response, so a later failure before
    /// any response byte can be taken as a stale keep-alive connection.
    reused: bool = false,
    tcp_reader: net.Stream.Reader,
    tcp_writer: net.Stream.Writer,
    tls_conn: tls.Connection,
    tls_reader: tls.Connection.Reader,
    tls_writer: tls.Connection.Writer,
    /// The response parser over `reader()`.
    http_reader: std.http.Reader,
    rng_source: std.Random.IoSource,
    tcp_in: [tls.input_buffer_len]u8,
    tcp_out: [tls.output_buffer_len]u8,
    clear_in: [16 * 1024]u8,
    clear_out: [16 * 1024]u8,
    /// The buffer for `ReadOptions.transfer_buffer`.
    transfer: [4096]u8,

    /// Errors from `open`. `failure` describes the cause.
    pub const OpenError = error{ Canceled, Timeout, OutOfMemory, ConnectFailed, HandshakeFailed };

    /// Dials the endpoint and runs the TLS handshake when it is https.
    pub fn open(
        gpa: Allocator,
        io: Io,
        endpoint: *const Endpoint,
        tls_config: ?*const TlsConfig,
        limit: ?Deadline,
        failure: *Failure,
    ) OpenError!*Connection {
        const stream = connect(gpa, io, endpoint, limit) catch |err| {
            if (err == error.DeadlineExpired) {
                failure.* = .{ .kind = .temporary, .name = "DeadlineExpired" };
                return error.Timeout;
            }
            failure.* = classifyConnect(err);
            return if (failure.kind == .canceled) error.Canceled else error.ConnectFailed;
        };
        errdefer stream.close(io);
        const c = try gpa.create(Connection);
        errdefer gpa.destroy(c);
        c.* = .{
            .io = io,
            .stream = stream,
            .secure = endpoint.secure,
            .tcp_reader = undefined,
            .tcp_writer = undefined,
            .tls_conn = undefined,
            .tls_reader = undefined,
            .tls_writer = undefined,
            .http_reader = undefined,
            .rng_source = .{ .io = io },
            .tcp_in = undefined,
            .tcp_out = undefined,
            .clear_in = undefined,
            .clear_out = undefined,
            .transfer = undefined,
        };
        c.tcp_reader = stream.reader(io, &c.tcp_in);
        c.tcp_writer = stream.writer(io, &c.tcp_out);
        if (endpoint.secure) {
            const config = tls_config orelse {
                failure.* = .{ .kind = .fatal, .name = "no TLS configuration" };
                return error.HandshakeFailed;
            };
            c.tls_conn = tls.client(&c.tcp_reader.interface, &c.tcp_writer.interface, .{
                .host = endpoint.host,
                .root_ca = config.root_ca,
                .auth = config.auth,
                .alpn_protocols = &.{"http/1.1"},
                .now = Io.Clock.real.now(io),
                .rng = c.rng_source.interface(),
            }) catch |err| {
                failure.* = c.lastFailure() orelse .{ .kind = .fatal, .name = @errorName(err) };
                return if (failure.kind == .canceled) error.Canceled else error.HandshakeFailed;
            };
            c.tls_reader = c.tls_conn.reader(&c.clear_in);
            c.tls_writer = c.tls_conn.writer(&c.clear_out);
            c.handshaken = true;
        }
        const in = c.reader();
        c.http_reader = .{
            .in = in,
            .interface = undefined,
            .state = .ready,
            .max_head_len = in.buffer.len,
            .side = .response,
        };
        return c;
    }

    /// Closes the connection and frees it. With `graceful`, a TLS
    /// connection first sends close_notify.
    pub fn close(c: *Connection, gpa: Allocator, graceful: bool) void {
        if (c.handshaken and graceful) c.tls_conn.close() catch {};
        c.stream.close(c.io);
        gpa.destroy(c);
    }

    /// The cleartext reader: the TLS reader or the TCP reader.
    pub fn reader(c: *Connection) *Io.Reader {
        return if (c.secure) &c.tls_reader.interface else &c.tcp_reader.interface;
    }

    /// The cleartext writer: the TLS writer or the TCP writer.
    pub fn writer(c: *Connection) *Io.Writer {
        return if (c.secure) &c.tls_writer.interface else &c.tcp_writer.interface;
    }

    /// Describes why the last read or write failed, from the TCP stream's
    /// recorded error, then the TLS layer's. Null when neither recorded one.
    pub fn lastFailure(c: *Connection) ?Failure {
        if (c.tcp_reader.err) |err| return classifyRead(err);
        if (c.tcp_writer.err) |err| return classifyWrite(err);
        if (c.handshaken) {
            if (c.tls_reader.err) |err| return .{ .kind = .fatal, .name = @errorName(err) };
            if (c.tls_writer.err) |err| return .{ .kind = .fatal, .name = @errorName(err) };
        }
        return null;
    }
};

/// Errors returned by `connect`. `error.DeadlineExpired` means the caller's
/// `limit` expired during DNS resolution or connect readiness, distinct from
/// kernel `SO_ERROR == ETIMEDOUT` (`error.Timeout`).
pub const ConnectError = net.HostName.ConnectError || error{DeadlineExpired};

const IpConnectError = net.IpAddress.ConnectError || error{DeadlineExpired};

/// Connects to `endpoint`, and tries once more on a new socket when the
/// first connect was interrupted. Shared with the HTTP/2 connection.
pub fn connect(gpa: Allocator, io: Io, endpoint: *const Endpoint, limit: ?Deadline) ConnectError!net.Stream {
    return connectOnce(gpa, io, endpoint, limit) catch |err| {
        if (!interruptedConnect(err)) return err;
        return connectOnce(gpa, io, endpoint, limit);
    };
}

/// Reports whether `err` is what an interrupted connect looks like. When a
/// signal interrupts `connect`, std 0.17.1 calls it again on the same
/// socket. Linux resumes the connect. BSD and macOS answer EALREADY or
/// EISCONN, which std reports as `ConnectionPending` and, in a release
/// build, `Unexpected`. `std.Io.Threaded` cancels a blocked task with such
/// a signal, and one that arrives late can land on another task's connect.
/// Nothing is wrong with the peer, so a new socket is worth one try.
fn interruptedConnect(err: ConnectError) bool {
    return switch (err) {
        error.ConnectionPending, error.Unexpected => true,
        else => false,
    };
}

const is_bsd_posix = builtin.os.tag.isDarwin() or
    builtin.os.tag == .freebsd or
    builtin.os.tag == .openbsd or
    builtin.os.tag == .netbsd;

fn connectOnce(gpa: Allocator, io: Io, endpoint: *const Endpoint, limit: ?Deadline) ConnectError!net.Stream {
    try io.checkCancel();
    if (limit) |dl| {
        if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
    }
    if (is_bsd_posix) {
        return connectPosix(gpa, io, endpoint, limit);
    }
    if (net.IpAddress.parse(endpoint.host, endpoint.port)) |address| {
        return address.connect(io, .{ .mode = .stream });
    } else |_| {}
    const host = net.HostName.init(endpoint.host) catch return error.UnknownHostName;
    return host.connect(io, endpoint.port, .{ .mode = .stream });
}

const LookupResolverFn = *const fn (*LookupJob) void;

/// Process-lifetime allocator for detached DNS lookup jobs so a worker that
/// outlives `Telemetry.deinit()` never touches a caller-scoped allocator.
const lookup_allocator: Allocator = if (builtin.link_libc) std.heap.c_allocator else std.heap.page_allocator;

/// Caps concurrent detached DNS lookup threads so repeated stalled dials cannot
/// spawn unbounded OS threads.
const max_lookup_threads: u32 = 16;
var active_lookup_threads: std.atomic.Value(u32) = .init(0);

fn acquireLookupSlot() bool {
    var cur = active_lookup_threads.load(.acquire);
    while (cur < max_lookup_threads) {
        if (active_lookup_threads.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire)) |updated| {
            cur = updated;
        } else {
            return true;
        }
    }
    return false;
}

/// Heap-allocated, refcounted state for a detached DNS resolution thread so a
/// stalled libc `getaddrinfo` cannot block `connectPosix` past `limit`.
/// Allocated from `lookup_allocator` (process lifetime) so an abandoned worker
/// can finish and free itself safely even after the caller destroys its SDK
/// and allocator.
const LookupJob = struct {
    gpa: Allocator,
    host_buf: [net.HostName.max_len + 1]u8 = undefined,
    host_len: usize,
    port: u16,
    resolver: LookupResolverFn,
    /// Starts at 2 (caller + worker); whichever side drops it to 0 frees it.
    refs: std.atomic.Value(u32) = .init(2),
    abandoned: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    err: ?net.HostName.LookupError = null,
    addrs: std.ArrayList(net.IpAddress) = .empty,

    fn hostName(self: *const LookupJob) []const u8 {
        return self.host_buf[0..self.host_len];
    }

    fn hostNameZ(self: *const LookupJob) [:0]const u8 {
        return self.host_buf[0..self.host_len :0];
    }

    fn release(self: *LookupJob) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.gpa;
        self.addrs.deinit(gpa);
        gpa.destroy(self);
    }
};

fn lookupWorkerMain(job: *LookupJob) void {
    defer _ = active_lookup_threads.fetchSub(1, .acq_rel);
    defer job.release();
    job.resolver(job);
    job.done.store(true, .release);
}

fn defaultResolvePosix(job: *LookupJob) void {
    if (builtin.link_libc and builtin.os.tag != .windows) {
        var port_buf: [8]u8 = undefined;
        const port_c = std.mem.printSentinel(&port_buf, "{d}", .{job.port}, 0) catch {
            job.err = error.Unexpected;
            return;
        };
        const hints: posix.addrinfo = .{
            .flags = .{ .NUMERICSERV = true },
            .family = posix.AF.UNSPEC,
            .socktype = posix.SOCK.STREAM,
            .protocol = posix.IPPROTO.TCP,
            .canonname = null,
            .addr = null,
            .addrlen = 0,
            .next = null,
        };
        var res: ?*posix.addrinfo = null;
        while (true) {
            const rc = posix.system.getaddrinfo(job.hostNameZ().ptr, port_c.ptr, &hints, &res);
            if (rc == @as(posix.system.EAI, @fromBackingInt(@intCast(0)))) break;
            if (rc == .SYSTEM and posix.errno(-1) == .INTR) {
                if (job.abandoned.load(.acquire)) return;
                continue;
            }
            job.err = switch (rc) {
                .ADDRFAMILY, .FAMILY => error.AddressFamilyUnsupported,
                .AGAIN, .FAIL => error.NameServerFailure,
                .MEMORY => error.SystemResources,
                .NODATA, .NONAME => error.UnknownHostName,
                else => error.Unexpected,
            };
            return;
        }
        defer if (res) |some| posix.system.freeaddrinfo(some);

        var it = res;
        while (it) |info| : (it = info.next) {
            if (job.abandoned.load(.acquire)) return;
            const raw_addr = info.addr orelse continue;
            const ip = addressFromPosixSockaddr(raw_addr) orelse continue;
            job.addrs.append(job.gpa, ip) catch {
                job.err = error.SystemResources;
                return;
            };
        }
        return;
    }

    const host = net.HostName.init(job.hostName()) catch {
        job.err = error.UnknownHostName;
        return;
    };
    var threaded: Io.Threaded = .init_single_threaded;
    const worker_io = threaded.io();
    var resolved_buf: [256]net.HostName.LookupResult = undefined;
    var resolved: Io.Queue(net.HostName.LookupResult) = .init(&resolved_buf);
    host.lookup(worker_io, &resolved, .{ .port = job.port }) catch |err| {
        job.err = err;
        return;
    };
    while (resolved.getOne(worker_io)) |item| {
        if (job.abandoned.load(.acquire)) return;
        switch (item) {
            .address => |addr| {
                job.addrs.append(job.gpa, addr) catch {
                    job.err = error.SystemResources;
                    return;
                };
            },
            .canonical_name => {},
        }
    } else |_| {}
}

fn addressFromPosixSockaddr(raw_addr: *const posix.sockaddr) ?net.IpAddress {
    switch (raw_addr.family) {
        posix.AF.INET => {
            var in: posix.sockaddr.in = undefined;
            @memcpy(std.mem.asBytes(&in), @as([*]const u8, @ptrCast(raw_addr))[0..@sizeOf(posix.sockaddr.in)]);
            const addr_bytes: *const [4]u8 = @ptrCast(&in.addr);
            return .{ .ip4 = .{
                .port = std.mem.bigToNative(u16, in.port),
                .bytes = addr_bytes.*,
            } };
        },
        posix.AF.INET6 => {
            var in6: posix.sockaddr.in6 = undefined;
            @memcpy(std.mem.asBytes(&in6), @as([*]const u8, @ptrCast(raw_addr))[0..@sizeOf(posix.sockaddr.in6)]);
            return .{ .ip6 = .{
                .port = std.mem.bigToNative(u16, in6.port),
                .bytes = in6.addr,
                .flow = in6.flowinfo,
                .interface = .{ .index = in6.scope_id },
            } };
        },
        else => return null,
    }
}

/// Connects on Darwin/BSD via a detached DNS worker + non-blocking POSIX socket
/// + cancellation-aware readiness wait + `SO_ERROR` so an `EINTR` during
/// `connect` never retries `connect` on the same socket (which returns
/// `EISCONN` and triggers `Threaded.errnoBug` panic in Debug builds of Zig
/// 0.17.1) and a stalled `getaddrinfo` never holds the caller past `limit`.
fn connectPosix(gpa: Allocator, io: Io, endpoint: *const Endpoint, limit: ?Deadline) ConnectError!net.Stream {
    return connectPosixWithResolver(gpa, io, endpoint, limit, defaultResolvePosix);
}

fn connectPosixWithResolver(
    gpa: Allocator,
    io: Io,
    endpoint: *const Endpoint,
    limit: ?Deadline,
    resolver: LookupResolverFn,
) ConnectError!net.Stream {
    try io.checkCancel();
    if (limit) |dl| {
        if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
    }
    if (net.IpAddress.parse(endpoint.host, endpoint.port)) |address| {
        return connectIpPosix(io, address, limit);
    } else |_| {}
    _ = net.HostName.init(endpoint.host) catch return error.UnknownHostName;
    _ = gpa;
    if (!acquireLookupSlot()) return error.SystemResources;

    const job = lookup_allocator.create(LookupJob) catch {
        _ = active_lookup_threads.fetchSub(1, .acq_rel);
        return error.SystemResources;
    };
    job.* = .{
        .gpa = lookup_allocator,
        .host_len = endpoint.host.len,
        .port = endpoint.port,
        .resolver = resolver,
    };
    @memcpy(job.host_buf[0..endpoint.host.len], endpoint.host);
    job.host_buf[endpoint.host.len] = 0;

    const thread = std.Thread.spawn(.{}, lookupWorkerMain, .{job}) catch {
        lookup_allocator.destroy(job);
        _ = active_lookup_threads.fetchSub(1, .acq_rel);
        return error.SystemResources;
    };
    thread.detach();

    defer {
        job.abandoned.store(true, .release);
        job.release();
    }

    var wait_ns: i96 = 100 * std.time.ns_per_us;
    const max_wait_ns: i96 = 5 * std.time.ns_per_ms;
    while (!job.done.load(.acquire)) {
        try io.checkCancel();
        var step_ns = wait_ns;
        if (limit) |dl| {
            const rem = dl.durationFromNow(io).raw.nanoseconds;
            if (rem <= 0) return error.DeadlineExpired;
            step_ns = @min(step_ns, rem);
        }
        try io.sleep(.fromNanoseconds(step_ns), .awake);
        wait_ns = @min(wait_ns * 2, max_wait_ns);
    }
    if (limit) |dl| {
        if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
    }
    if (job.err) |err| return err;

    var last_err: ?IpConnectError = null;
    for (job.addrs.items) |addr| {
        if (limit) |dl| {
            if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
        }
        return connectIpPosix(io, addr, limit) catch |err| {
            if (err == error.Canceled or err == error.DeadlineExpired) return err;
            last_err = err;
            continue;
        };
    }
    return last_err orelse error.UnknownHostName;
}

fn connectIpPosix(io: Io, address: net.IpAddress, limit: ?Deadline) IpConnectError!net.Stream {
    if (builtin.os.tag == .windows) return address.connect(io, .{ .mode = .stream });

    const PosixAddr = extern union {
        any: posix.sockaddr,
        in: posix.sockaddr.in,
        in6: posix.sockaddr.in6,
    };
    var storage: PosixAddr = undefined;
    const family: u32 = switch (address) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
    const addr_len: posix.socklen_t = switch (address) {
        .ip4 => |ip4| blk: {
            storage.in = .{
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = @bitCast(ip4.bytes),
            };
            break :blk @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |ip6| blk: {
            storage.in6 = .{
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            };
            break :blk @sizeOf(posix.sockaddr.in6);
        },
    };

    try io.checkCancel();
    if (limit) |dl| {
        if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
    }

    const sock_rc = posix.system.socket(family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    switch (posix.errno(sock_rc)) {
        .SUCCESS => {},
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .NOBUFS, .NOMEM => return error.SystemResources,
        .ACCES => return error.AccessDenied,
        else => return error.Unexpected,
    }
    const fd: posix.socket_t = @intCast(sock_rc);
    errdefer _ = posix.system.close(fd);

    _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
    if (@hasDecl(posix.SO, "NOSIGPIPE")) {
        const one: c_int = 1;
        _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, std.mem.asBytes(&one), @sizeOf(c_int));
    }

    const orig_flags = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(orig_flags) != .SUCCESS) return error.Unexpected;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(orig_flags)) | nonblock)) != .SUCCESS) {
        return error.Unexpected;
    }

    const connect_rc = posix.system.connect(fd, &storage.any, addr_len);
    switch (posix.errno(connect_rc)) {
        .SUCCESS, .ISCONN => {},
        .INPROGRESS, .INTR, .ALREADY, .AGAIN => {
            try waitConnectWritable(io, fd, limit);
            var so_err: c_int = 0;
            var opt_len: posix.socklen_t = @sizeOf(c_int);
            const opt_rc = posix.system.getsockopt(
                fd,
                posix.SOL.SOCKET,
                posix.SO.ERROR,
                std.mem.asBytes(&so_err),
                &opt_len,
            );
            if (posix.errno(opt_rc) != .SUCCESS) return error.Unexpected;
            if (so_err != 0) return mapPosixConnectErrno(@fromBackingInt(@intCast(so_err)));
        },
        else => |e| return mapPosixConnectErrno(e),
    }

    // Restore blocking mode so std.Io.net.Stream operates identically to
    // IpAddress.connect.
    if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(orig_flags)))) != .SUCCESS) {
        return error.Unexpected;
    }
    return .{ .socket = .{ .handle = fd, .address = address } };
}

/// Waits for `fd` to become writable using non-blocking `poll(..., 0)` probes
/// separated by cancellation-aware `io.sleep` intervals clamped to `limit`.
/// Unlike a raw blocking `poll`, `io.sleep` registers with `std.Io` so
/// cancellation wakes the task immediately and `limit` is never exceeded.
fn waitConnectWritable(io: Io, fd: posix.fd_t, limit: ?Deadline) error{ Canceled, DeadlineExpired, Unexpected }!void {
    var wait_ns: i96 = 100 * std.time.ns_per_us;
    const max_wait_ns: i96 = 5 * std.time.ns_per_ms;
    while (true) {
        try io.checkCancel();
        if (limit) |dl| {
            if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
        }
        var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        const poll_rc = posix.system.poll(&pfd, 1, 0);
        switch (posix.errno(poll_rc)) {
            .SUCCESS => {
                if (poll_rc > 0) {
                    if (limit) |dl| {
                        if (dl.durationFromNow(io).raw.nanoseconds <= 0) return error.DeadlineExpired;
                    }
                    return;
                }
            },
            .INTR => continue,
            else => return error.Unexpected,
        }
        var step_ns = wait_ns;
        if (limit) |dl| {
            const rem = dl.durationFromNow(io).raw.nanoseconds;
            if (rem <= 0) return error.DeadlineExpired;
            step_ns = @min(step_ns, rem);
        }
        try io.sleep(.fromNanoseconds(step_ns), .awake);
        wait_ns = @min(wait_ns * 2, max_wait_ns);
    }
}

fn mapPosixConnectErrno(err: posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .ALREADY => error.ConnectionPending,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        else => error.Unexpected,
    };
}

fn classifyConnect(err: ConnectError) Failure {
    return .{ .name = @errorName(err), .kind = switch (err) {
        error.Canceled => .canceled,
        error.DeadlineExpired,
        error.Timeout,
        error.WouldBlock,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => .temporary,
        else => .fatal,
    } };
}

fn classifyRead(err: net.Stream.Reader.Error) Failure {
    return .{ .name = @errorName(err), .kind = switch (err) {
        error.Canceled => .canceled,
        error.ConnectionTimedOut => .temporary,
        error.ConnectionResetByPeer, error.SocketUnconnected => .closed,
        else => .fatal,
    } };
}

fn classifyWrite(err: net.Stream.Writer.Error) Failure {
    return .{ .name = @errorName(err), .kind = switch (err) {
        error.Canceled => .canceled,
        error.ConnectionTimedOut => .temporary,
        error.ConnectionResetByPeer, error.SocketUnconnected => .closed,
        else => .fatal,
    } };
}

const testing = std.testing;

test "Endpoint.parse splits scheme, host, port and target" {
    const e = try Endpoint.parse("http://localhost:4318/v1/traces");
    try testing.expect(!e.secure);
    try testing.expectEqualStrings("localhost", e.host);
    try testing.expectEqual(4318, e.port);
    try testing.expectEqualStrings("localhost:4318", e.authority);
    try testing.expectEqualStrings("/v1/traces", e.target);

    const s = try Endpoint.parse("HTTPS://collector.example/v1/logs?x=1#frag");
    try testing.expect(s.secure);
    try testing.expectEqual(443, s.port);
    try testing.expectEqualStrings("collector.example", s.authority);
    try testing.expectEqualStrings("/v1/logs?x=1", s.target);

    const v6 = try Endpoint.parse("http://[::1]:9000");
    try testing.expectEqualStrings("::1", v6.host);
    try testing.expectEqual(9000, v6.port);
    try testing.expectEqualStrings("[::1]:9000", v6.authority);
    try testing.expectEqualStrings("", v6.target);

    const ip = try Endpoint.parse("http://127.0.0.1:/x");
    try testing.expectEqualStrings("127.0.0.1", ip.host);
    try testing.expectEqual(80, ip.port);
}

test "Endpoint.parse rejects malformed URLs" {
    const bad = [_][]const u8{
        "localhost:4318",
        "ftp://host/",
        "http://",
        "http:///v1/traces",
        "http://user@host/",
        "http://host:0/",
        "http://host:70000/",
        "http://host:12a/",
        "http://host:+1/",
        "http://[::1/",
        "http://[::1]x/",
        "http://ho st/",
        "http://host/a b",
        "http://host/\r\nX: y",
    };
    for (bad) |url| {
        try testing.expectError(error.InvalidEndpoint, Endpoint.parse(url));
    }
}

test "writeRequest writes the head, the user headers and the body" {
    const e = try Endpoint.parse("http://localhost:4318?q=1");
    var buf: [1024]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeRequest(&w, .{
        .endpoint = &e,
        .content_type = "application/x-protobuf",
        .gzip = true,
        .user_agent = "libo11y-zig/0.0.0",
        .headers = &.{
            .{ .name = "api-key", .value = "secret" },
            .{ .name = "Host", .value = "evil" },
            .{ .name = "content-encoding", .value = "br" },
            .{ .name = "content-length", .value = "1" },
        },
        .body = "abc",
    });
    try testing.expectEqualStrings("POST /?q=1 HTTP/1.1\r\n" ++
        "Host: localhost:4318\r\n" ++
        "User-Agent: libo11y-zig/0.0.0\r\n" ++
        "api-key: secret\r\n" ++
        "Content-Type: application/x-protobuf\r\n" ++
        "Content-Encoding: gzip\r\n" ++
        "Content-Length: 3\r\n\r\nabc", w.buffered());
}

test "writeRequest lets a user header replace the User-Agent" {
    const e = try Endpoint.parse("http://h/p");
    var buf: [512]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeRequest(&w, .{
        .endpoint = &e,
        .content_type = "application/json",
        .gzip = false,
        .user_agent = "default",
        .headers = &.{.{ .name = "user-agent", .value = "mine" }},
        .body = "",
    });
    try testing.expectEqualStrings("POST /p HTTP/1.1\r\nHost: h\r\nUser-Agent: mine\r\n" ++
        "Content-Type: application/json\r\nContent-Length: 0\r\n\r\n", w.buffered());
}

fn testRead(bytes: []const u8) ReadError!Response {
    var in: Io.Reader = .fixed(bytes);
    var r: std.http.Reader = .{
        .in = &in,
        .interface = undefined,
        .state = .ready,
        .max_head_len = 4096,
        .side = .response,
    };
    var transfer: [64]u8 = undefined;
    return readResponse(&r, testing.allocator, .{ .max_body = 64, .now_seconds = 0, .transfer_buffer = &transfer });
}

test "readResponse reads content-length and chunked bodies" {
    {
        var resp = try testRead("HTTP/1.1 200 OK\r\nContent-Type: application/x-protobuf\r\nContent-Length: 5\r\n\r\nhello");
        defer resp.deinit(testing.allocator);
        try testing.expectEqual(200, resp.status);
        try testing.expectEqualStrings("application/x-protobuf", resp.content_type);
        try testing.expect(resp.keep_alive);
        try testing.expectEqualStrings("hello", resp.body);
    }
    {
        var resp = try testRead("HTTP/1.1 100 Continue\r\n\r\n" ++
            "HTTP/1.1 503 Service Unavailable\r\nTransfer-Encoding: chunked\r\nRetry-After: 7\r\n\r\n" ++
            "3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n");
        defer resp.deinit(testing.allocator);
        try testing.expectEqual(503, resp.status);
        try testing.expectEqualStrings("abcde", resp.body);
        try testing.expectEqual(Io.Duration.fromSeconds(7), resp.retry_after.?);
    }
    {
        var resp = try testRead("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nuntil-eof");
        defer resp.deinit(testing.allocator);
        try testing.expect(!resp.keep_alive);
        try testing.expectEqualStrings("until-eof", resp.body);
    }
    {
        var resp = try testRead("HTTP/1.1 204 No Content\r\n\r\n");
        defer resp.deinit(testing.allocator);
        try testing.expectEqual(204, resp.status);
        try testing.expect(resp.keep_alive);
        try testing.expectEqual(0, resp.body.len);
    }
}

test "readResponse decodes a gzip body" {
    const zipped = try gzip(testing.allocator, "compressed reply");
    defer testing.allocator.free(zipped);
    const head = try std.fmt.allocPrint(testing.allocator, "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: {d}\r\n\r\n", .{zipped.len});
    defer testing.allocator.free(head);
    const bytes = try std.mem.concat(testing.allocator, u8, &.{ head, zipped });
    defer testing.allocator.free(bytes);
    var resp = try testRead(bytes);
    defer resp.deinit(testing.allocator);
    try testing.expectEqualStrings("compressed reply", resp.body);
}

test "readResponse reports closed, invalid and oversized responses" {
    try testing.expectError(error.ConnectionClosing, testRead(""));
    try testing.expectError(error.ReadFailed, testRead("HTTP/1.1 200 OK\r\n"));
    try testing.expectError(error.InvalidResponse, testRead("HTTP/1.1 2x0 OK\r\n\r\n"));
    try testing.expectError(error.InvalidResponse, testRead("garbage garbage\r\n\r\n"));
    try testing.expectError(error.InvalidResponse, testRead("HTTP/1.1 200 OK\r\nContent-Encoding: zstd\r\nContent-Length: 1\r\n\r\nx"));
    try testing.expectError(error.InvalidResponse, testRead("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"));
    try testing.expectError(error.ResponseTooLarge, testRead("HTTP/1.1 200 OK\r\nContent-Length: 65\r\n\r\n" ++ @as([65]u8, @splat('x'))));
}

test "parseRetryAfter reads seconds and IMF-fixdate" {
    try testing.expectEqual(Io.Duration.fromSeconds(120), parseRetryAfter(" 120 ", 0).?);
    try testing.expectEqual(Io.Duration.fromSeconds(0), parseRetryAfter("0", 0).?);
    // 784111777 is Sun, 06 Nov 1994 08:49:37 GMT.
    try testing.expectEqual(Io.Duration.fromSeconds(10), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111767).?);
    try testing.expectEqual(Io.Duration.fromSeconds(0), parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111800).?);
    try testing.expectEqual(null, parseRetryAfter("-5", 0));
    try testing.expectEqual(null, parseRetryAfter("soon", 0));
    try testing.expectEqual(null, parseRetryAfter("Sun, 06 Foo 1994 08:49:37 GMT", 0));
    try testing.expect(parseRetryAfter("99999999999999999999", 0) != null);
}

test "gzip and gunzip round-trip" {
    const data: []const u8 = &@as([1000]u8, @splat('q'));
    const zipped = try gzip(testing.allocator, data);
    defer testing.allocator.free(zipped);
    try testing.expect(zipped.len < data.len);
    const plain = try gunzip(testing.allocator, zipped, 1 << 20);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings(data, plain);
    try testing.expectError(error.InvalidData, gunzip(testing.allocator, "not gzip at all", 1 << 20));
}

test "validHeaderName and validHeaderValue" {
    try testing.expect(validHeaderName("x-api-key"));
    try testing.expect(!validHeaderName(""));
    try testing.expect(!validHeaderName("bad name"));
    try testing.expect(!validHeaderName("a:b"));
    try testing.expect(validHeaderValue("ok value"));
    try testing.expect(!validHeaderValue("a\r\nb"));
}

test "an interrupted connect is tried once more, and a refused one is not" {
    try testing.expect(interruptedConnect(error.ConnectionPending));
    try testing.expect(interruptedConnect(error.Unexpected));
    try testing.expect(!interruptedConnect(error.ConnectionRefused));
    try testing.expect(!interruptedConnect(error.Timeout));
    try testing.expect(!interruptedConnect(error.Canceled));
}

test "connectIpPosix connects to a loopback listener and reports ConnectionRefused" {
    if (builtin.os.tag == .windows) return;

    const listen_addr = net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var server = try listen_addr.listen(testing.io, .{});
    const bound = server.socket.address;

    var accept_task = try testing.io.concurrent(struct {
        fn run(srv: *net.Server, io: Io) void {
            const conn = srv.accept(io) catch return;
            conn.close(io);
        }
    }.run, .{ &server, testing.io });

    const stream = try connectIpPosix(testing.io, bound, null);
    stream.close(testing.io);
    accept_task.await(testing.io);
    server.deinit(testing.io);

    // After closing the listener, connecting to the closed port fails with ConnectionRefused.
    try testing.expectError(error.ConnectionRefused, connectIpPosix(testing.io, bound, null));
}

test "waitConnectWritable honors a short deadline and task cancellation" {
    if (builtin.os.tag == .windows) return;

    // Create a pipe and fill its buffer in non-blocking mode so POLLOUT stays
    // unset, reproducing a pending connect deterministically without network I/O.
    var fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.pipe(&fds)));
    defer {
        _ = posix.system.close(fds[0]);
        _ = posix.system.close(fds[1]);
    }
    const orig_flags = posix.system.fcntl(fds[1], posix.F.GETFL, @as(usize, 0));
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(orig_flags));
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    try testing.expectEqual(
        posix.E.SUCCESS,
        posix.errno(posix.system.fcntl(fds[1], posix.F.SETFL, @as(usize, @intCast(orig_flags)) | nonblock)),
    );
    const fill: [4096]u8 = @splat(0x5a);
    while (true) {
        const w = posix.system.write(fds[1], &fill, fill.len);
        if (posix.errno(w) == .AGAIN) break;
        try testing.expectEqual(posix.E.SUCCESS, posix.errno(w));
    }

    // An already-expired deadline fails immediately even if fd is writable.
    var ready_fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(posix.E.SUCCESS, posix.errno(posix.system.pipe(&ready_fds)));
    defer {
        _ = posix.system.close(ready_fds[0]);
        _ = posix.system.close(ready_fds[1]);
    }
    const past_dl = Deadline.fromNow(testing.io, .{ .raw = .zero, .clock = .awake });
    try testing.expectError(error.DeadlineExpired, waitConnectWritable(testing.io, ready_fds[1], past_dl));

    // A 5 ms deadline expires without waiting for a 50 ms poll interval.
    const t0 = Io.Clock.awake.now(testing.io);
    const short_dl = Deadline.fromNow(testing.io, .{ .raw = .fromMilliseconds(5), .clock = .awake });
    try testing.expectError(error.DeadlineExpired, waitConnectWritable(testing.io, fds[1], short_dl));
    const elapsed_ns = t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(elapsed_ns < 150 * std.time.ns_per_ms);

    // Canceling a pending wait wakes promptly via std.Io without waiting for the 5 s deadline.
    const t1 = Io.Clock.awake.now(testing.io);
    var future = try testing.io.concurrent(waitConnectWritable, .{
        testing.io,
        fds[1],
        Deadline.fromNow(testing.io, .{ .raw = .fromSeconds(5), .clock = .awake }),
    });
    try testing.io.sleep(.fromMilliseconds(5), .awake);
    try testing.expectError(error.Canceled, future.cancel(testing.io));
    const cancel_ns = t1.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(cancel_ns < 500 * std.time.ns_per_ms);
}

test "connectPosix resolves localhost asynchronously and connects" {
    if (builtin.os.tag == .windows) return;

    const listen_addr = net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var server = try listen_addr.listen(testing.io, .{});
    defer server.deinit(testing.io);
    const port = server.socket.address.getPort();

    var accept_task = try testing.io.concurrent(struct {
        fn run(srv: *net.Server, io: Io) void {
            const conn = srv.accept(io) catch return;
            conn.close(io);
        }
    }.run, .{ &server, testing.io });

    const ep: Endpoint = .{
        .secure = false,
        .host = "localhost",
        .port = port,
        .authority = "localhost",
        .target = "",
    };
    const stream = try connectPosix(
        testing.allocator,
        testing.io,
        &ep,
        Deadline.fromNow(testing.io, .{ .raw = .fromSeconds(5), .clock = .awake }),
    );
    stream.close(testing.io);
    accept_task.await(testing.io);
}

test "connectPosix returns DeadlineExpired promptly when resolver stalls past limit" {
    if (builtin.os.tag == .windows) return;

    const Stall = struct {
        var release: std.atomic.Value(bool) = .init(false);
        var worker_exited: std.atomic.Value(bool) = .init(false);

        fn resolve(job: *LookupJob) void {
            defer worker_exited.store(true, .release);
            while (!release.load(.acquire)) {
                var ts = posix.timespec{ .sec = 0, .nsec = 1 * std.time.ns_per_ms };
                _ = posix.system.nanosleep(&ts, null);
            }
            job.err = error.UnknownHostName;
        }
    };
    Stall.release.store(false, .release);
    Stall.worker_exited.store(false, .release);

    const ep: Endpoint = .{
        .secure = false,
        .host = "stalled.example",
        .port = 4318,
        .authority = "stalled.example:4318",
        .target = "",
    };

    const t0 = Io.Clock.awake.now(testing.io);
    const short_dl = Deadline.fromNow(testing.io, .{ .raw = .fromMilliseconds(5), .clock = .awake });
    const res = connectPosixWithResolver(testing.allocator, testing.io, &ep, short_dl, Stall.resolve);
    const elapsed_ns = t0.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;

    try testing.expectError(error.DeadlineExpired, res);
    try testing.expect(elapsed_ns < 200 * std.time.ns_per_ms);
    try testing.expect(!Stall.worker_exited.load(.acquire));

    // Unblock the detached worker and wait until its lookup slot is released
    // (which runs after job.release() in lookupWorkerMain).
    Stall.release.store(true, .release);
    while (active_lookup_threads.load(.acquire) != 0) {
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "connectPosix drains more than 32 resolved addresses without deadlocking" {
    if (builtin.os.tag == .windows) return;

    const listen_addr = net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var server = try listen_addr.listen(testing.io, .{});
    defer server.deinit(testing.io);
    const live_port = server.socket.address.getPort();

    // Reserve a closed loopback port so the first 39 addresses fail cleanly.
    var closed_srv = try listen_addr.listen(testing.io, .{});
    const closed_port = closed_srv.socket.address.getPort();
    closed_srv.deinit(testing.io);

    const Many = struct {
        var dead_port: u16 = 0;
        var ok_port: u16 = 0;

        fn resolve(job: *LookupJob) void {
            for (0..39) |_| {
                job.addrs.append(job.gpa, .{ .ip4 = .loopback(dead_port) }) catch {
                    job.err = error.SystemResources;
                    return;
                };
            }
            job.addrs.append(job.gpa, .{ .ip4 = .loopback(ok_port) }) catch {
                job.err = error.SystemResources;
                return;
            };
        }
    };
    Many.dead_port = closed_port;
    Many.ok_port = live_port;

    var accept_task = try testing.io.concurrent(struct {
        fn run(srv: *net.Server, io: Io) void {
            const conn = srv.accept(io) catch return;
            conn.close(io);
        }
    }.run, .{ &server, testing.io });

    const ep: Endpoint = .{
        .secure = false,
        .host = "many-addrs.example",
        .port = live_port,
        .authority = "many-addrs.example",
        .target = "",
    };
    const stream = try connectPosixWithResolver(
        testing.allocator,
        testing.io,
        &ep,
        Deadline.fromNow(testing.io, .{ .raw = .fromSeconds(5), .clock = .awake }),
        Many.resolve,
    );
    stream.close(testing.io);
    accept_task.await(testing.io);
}

test "Connection.open maps expired dial deadline to error.Timeout" {
    const ep = try Endpoint.parse("http://127.0.0.1:4318/v1/traces");
    const past_dl = Deadline.fromNow(testing.io, .{ .raw = .zero, .clock = .awake });
    var failure: Failure = undefined;
    try testing.expectError(
        error.Timeout,
        Connection.open(testing.allocator, testing.io, &ep, null, past_dl, &failure),
    );
    try testing.expectEqual(Failure.Kind.temporary, failure.kind);
}
