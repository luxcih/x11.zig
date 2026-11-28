//! Represents an initialized X11 client session.

const Client = @This();

const std = @import("std");
const Connection = @import("Connection.zig");
const Cookie = @import("Cookie.zig").Cookie;
const Display = @import("Display.zig").Display;
const Handshake = @import("Handshake.zig");
const Inbox = @import("Inbox.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Io = std.Io;

allocator: Allocator,
connection: Connection,
setup: Handshake.Response,

_inbox: Inbox,
_byte_order: Endian,
_next_sequence: u64 = 1,
_failed: bool = false,

/// Opens and initializes an X11 client session.
pub fn open(allocator: Allocator, io: Io, display: Display) !Client {
    var connection = try Connection.open(
        allocator,
        io,
        display,
    );
    errdefer connection.close();

    const byte_order: Endian = .native;
    const setup = try Handshake.perform(
        allocator,
        .{ .byte_order = byte_order },
        &connection,
    );
    errdefer {
        var response = setup;
        response.deinit();
    }

    return .{
        .allocator = allocator,
        .connection = connection,
        .setup = setup,
        ._inbox = Inbox.init(allocator, byte_order),
        ._byte_order = byte_order,
    };
}

/// Queues an X11 request and returns its typed cookie.
///
/// A request type must provide:
/// - `pub const Reply`: its reply type;
/// - `pub fn encode(request, writer, byte_order) !void`: writes the complete
///   four-byte-aligned X11 request, including its protocol header;
/// - `pub fn decodeReply(allocator, bytes, byte_order) !Reply`;
/// - `pub fn decodeError(allocator, bytes, byte_order) !Reply`.
///
/// Encoding is completed before the connection writer is modified. The
/// request is queued but not flushed.
pub fn send(
    self: *Client,
    request: anytype,
) !Cookie(@TypeOf(request), @TypeOf(request).Reply) {
    try self.ensureUsable();
    try self.synchronizeIfNeeded();

    const Request = @TypeOf(request);

    var encoded: Io.Writer.Allocating = .init(self.allocator);
    defer encoded.deinit();

    try Request.encode(request, &encoded.writer, self._byte_order);

    const bytes = try encoded.toOwnedSlice();
    defer self.allocator.free(bytes);

    if (bytes.len < 4 or bytes.len % 4 != 0) {
        return error.InvalidRequestLength;
    }

    const sequence = self._next_sequence;
    const next_sequence = std.math.add(u64, sequence, 1) catch
        return error.SequenceExhausted;

    try self._inbox.noteRequest(sequence);
    self._next_sequence = next_sequence;

    self.connection.writer().writeAll(bytes) catch |err| {
        self._failed = true;
        return err;
    };

    return .{ .sequence = sequence };
}

/// Flushes all queued requests to the X server.
pub fn flush(self: *Client) !void {
    try self.ensureUsable();

    self.connection.writer().flush() catch |err| {
        self._failed = true;
        return err;
    };
}

/// Waits for the reply or X11 error associated with a cookie.
pub fn wait(self: *Client, cookie: anytype) !@TypeOf(cookie).Reply {
    try self.ensureUsable();

    if (cookie.sequence == 0 or cookie.sequence >= self._next_sequence) {
        return error.InvalidCookie;
    }

    const Request = @TypeOf(cookie).Request;
    const response = try self._inbox.wait(
        self.connection.reader(),
        cookie.sequence,
    );
    defer self._inbox.release(response);

    return switch (response) {
        .reply => |reply| try Request.decodeReply(
            self.allocator,
            reply.bytes,
            self._byte_order,
        ),
        .x11_error => |err| try Request.decodeError(
            self.allocator,
            err.bytes[0..],
            self._byte_order,
        ),
        .event => unreachable,
    };
}

/// Sends a request, flushes it, and waits for its result.
pub fn request(
    self: *Client,
    request_value: anytype,
) !@TypeOf(request_value).Reply {
    const cookie = try self.send(request_value);
    try self.flush();
    return self.wait(cookie);
}

/// Closes the client session and releases all resources owned by it.
pub fn close(self: *Client) void {
    self._inbox.deinit();
    self.setup.deinit();
    self.connection.close();
}

fn ensureUsable(self: *const Client) !void {
    if (self._failed) return error.ConnectionFailed;
}

fn synchronizeIfNeeded(self: *Client) !void {
    if (!self._inbox.needsSynchronization(self._next_sequence)) return;

    const sequence = self._next_sequence;
    const next_sequence = std.math.add(u64, sequence, 1) catch
        return error.SequenceExhausted;

    try self._inbox.noteSynchronization(sequence);

    const request_bytes = switch (self._byte_order) {
        .little => [_]u8{ 43, 0, 1, 0 },
        .big => [_]u8{ 43, 0, 0, 1 },
    };

    self._next_sequence = next_sequence;

    self.connection.writer().writeAll(&request_bytes) catch |err| {
        self._failed = true;
        return err;
    };
}
