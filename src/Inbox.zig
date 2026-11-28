//! Receives, classifies, and queues messages from the X11 server.

const Inbox = @This();

const std = @import("std");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Reader = std.Io.Reader;

const header_size = 32;
const sequence_window: u64 = 1 << 16;
const synchronization_threshold: u64 = sequence_window - 1;

allocator: Allocator,
byte_order: Endian,

responses: std.ArrayList(Response) = .empty,
outstanding: std.ArrayList(u64) = .empty,
synchronizations: std.ArrayList(u64) = .empty,

last_request_sequence: u64 = 0,
last_response_sequence: u64 = 0,

/// Represents one complete message received from the X11 server.
///
/// The byte slices are owned by the Inbox. When a response is removed from
/// the queue, its storage must be returned with `Inbox.release`.
pub const Response = union(enum) {
    /// A reply to an X11 request.
    reply: Reply,

    /// An X11 protocol error.
    x11_error: X11Error,

    /// An X11 event.
    event: Event,

    pub const Reply = struct {
        /// Full client-side request sequence.
        sequence: u64,

        /// Complete reply, including its 32-byte header.
        bytes: []u8,
    };

    pub const X11Error = struct {
        /// Full client-side request sequence.
        sequence: u64,

        /// Complete 32-byte X11 error.
        bytes: [header_size]u8,
    };

    pub const Event = struct {
        /// Full client-side sequence, or null for KeymapNotify.
        sequence: ?u64,

        /// Complete event, including any GenericEvent data.
        bytes: []u8,
    };
};

/// An event received from the X11 server.
pub const Event = Response.Event;

/// Creates an inbox for a connection using the given byte order.
pub fn init(allocator: Allocator, byte_order: Endian) Inbox {
    return .{
        .allocator = allocator,
        .byte_order = byte_order,
    };
}

/// Releases all queued responses and internal storage.
pub fn deinit(self: *Inbox) void {
    for (self.responses.items) |response| {
        self.release(response);
    }

    self.responses.deinit(self.allocator);
    self.outstanding.deinit(self.allocator);
    self.synchronizations.deinit(self.allocator);
}

/// Records an application request's sequence number.
///
/// Requests must be registered in the same order in which they are written
/// to the connection. A synchronization request must use
/// `noteSynchronization` instead.
pub fn noteRequest(self: *Inbox, sequence: u64) !void {
    try self.validateNextRequest(sequence, false);
    try self.outstanding.append(self.allocator, sequence);
    self.last_request_sequence = sequence;
}

/// Records an internal GetInputFocus synchronization request.
///
/// The synchronization reply creates an unambiguous sequence anchor before
/// the 16-bit wire sequence number can wrap around.
pub fn noteSynchronization(self: *Inbox, sequence: u64) !void {
    try self.validateNextRequest(sequence, true);
    try self.synchronizations.append(self.allocator, sequence);
    self.last_request_sequence = sequence;
}

/// Returns whether the next request should be preceded by a synchronization
/// request.
pub fn needsSynchronization(self: *const Inbox, next_sequence: u64) bool {
    const anchor = self.latestSequenceAnchor();
    return next_sequence >= anchor and
        next_sequence - anchor >= synchronization_threshold;
}

/// Reads and queues one complete server message.
///
/// Returns false when the message was an internal synchronization reply and
/// was therefore consumed by the Inbox instead of being queued.
pub fn receive(self: *Inbox, reader: *Reader) !bool {
    const response = try self.readResponse(reader);

    switch (response) {
        .reply => |reply| {
            if (self.firstSynchronization()) |sequence| {
                if (reply.sequence == sequence) {
                    _ = self.synchronizations.orderedRemove(0);
                    self.release(response);
                    return false;
                }
            }

            if (!self.hasOutstanding(reply.sequence)) {
                self.release(response);
                return error.UnmatchedResponse;
            }
            if (self.hasQueuedResult(reply.sequence)) {
                self.release(response);
                return error.DuplicateResponse;
            }
        },
        .x11_error => |err| {
            if (self.firstSynchronization()) |sequence| {
                if (err.sequence == sequence) {
                    _ = self.synchronizations.orderedRemove(0);
                    self.release(response);
                    return error.SynchronizationFailed;
                }
            }

            if (!self.hasOutstanding(err.sequence)) {
                return error.UnmatchedResponse;
            }
            if (self.hasQueuedResult(err.sequence)) {
                return error.DuplicateResponse;
            }
        },
        .event => {},
    }

    self.responses.append(self.allocator, response) catch |err| {
        self.release(response);
        return err;
    };

    return true;
}

/// Waits until a reply or X11 error for the requested sequence is available.
///
/// Unrelated replies and events remain queued in arrival order. The returned
/// response's allocated storage must be released with `release`.
pub fn wait(self: *Inbox, reader: *Reader, sequence: u64) !Response {
    if (!self.hasOutstanding(sequence)) return error.UnknownRequest;

    while (true) {
        if (self.take(sequence)) |response| return response;
        _ = try self.receive(reader);
    }
}

/// Waits until an event is available.
///
/// Replies and errors remain queued. The returned event's storage must be
/// released with `release`.
pub fn waitEvent(self: *Inbox, reader: *Reader) !Response {
    while (true) {
        if (self.takeEvent()) |response| return response;
        _ = try self.receive(reader);
    }
}

/// Removes a reply or X11 error for the given full sequence, if already queued.
pub fn take(self: *Inbox, sequence: u64) ?Response {
    const outstanding_index = self.findOutstanding(sequence) orelse return null;

    for (self.responses.items, 0..) |response, index| {
        const matches = switch (response) {
            .reply => |reply| reply.sequence == sequence,
            .x11_error => |err| err.sequence == sequence,
            .event => false,
        };

        if (matches) {
            const removed = self.responses.orderedRemove(index);
            _ = self.outstanding.orderedRemove(outstanding_index);
            return removed;
        }
    }

    return null;
}

/// Removes the first queued event, if one is available.
pub fn takeEvent(self: *Inbox) ?Response {
    for (self.responses.items, 0..) |response, index| {
        if (response == .event) {
            return self.responses.orderedRemove(index);
        }
    }

    return null;
}

/// Releases storage belonging to a response removed from the Inbox.
pub fn release(self: *Inbox, response: Response) void {
    switch (response) {
        .reply => |reply| self.allocator.free(reply.bytes),
        .x11_error => {},
        .event => |event| self.allocator.free(event.bytes),
    }
}



fn hasQueuedResult(self: *const Inbox, sequence: u64) bool {
    for (self.responses.items) |response| {
        switch (response) {
            .reply => |reply| if (reply.sequence == sequence) return true,
            .x11_error => |err| if (err.sequence == sequence) return true,
            .event => {},
        }
    }

    return false;
}

fn hasOutstanding(self: *const Inbox, sequence: u64) bool {
    return self.findOutstanding(sequence) != null;
}

fn findOutstanding(self: *const Inbox, sequence: u64) ?usize {
    for (self.outstanding.items, 0..) |candidate, index| {
        if (candidate == sequence) return index;
    }

    return null;
}

fn validateNextRequest(self: *const Inbox, sequence: u64, synchronization: bool) !void {
    if (sequence <= self.last_request_sequence) {
        return error.OutOfOrderSequence;
    }

    const anchor = self.latestSequenceAnchor();
    if (sequence < anchor) return error.OutOfOrderSequence;

    const distance = sequence - anchor;
    if (synchronization) {
        if (distance >= sequence_window) return error.SequenceWindowExceeded;
    } else {
        if (distance >= synchronization_threshold) {
            return error.SynchronizationRequired;
        }
    }
}

fn latestSequenceAnchor(self: *const Inbox) u64 {
    if (self.synchronizations.items.len != 0) {
        return self.synchronizations.items[self.synchronizations.items.len - 1];
    }

    return self.last_response_sequence;
}

fn firstSynchronization(self: *const Inbox) ?u64 {
    if (self.synchronizations.items.len == 0) return null;
    return self.synchronizations.items[0];
}

fn responseSequenceLimit(self: *const Inbox) u64 {
    return self.firstSynchronization() orelse self.last_request_sequence;
}

fn extendSequence(self: *Inbox, wire_sequence: u16) !u64 {
    const limit = self.responseSequenceLimit();
    if (limit < self.last_response_sequence) return error.InvalidSequence;

    const distance = limit - self.last_response_sequence;
    if (distance >= sequence_window) return error.SequenceWindowExceeded;

    const previous_wire: u16 = @truncate(self.last_response_sequence);
    const delta: u16 = wire_sequence -% previous_wire;

    if (@as(u64, delta) > distance) return error.InvalidSequence;

    const sequence = self.last_response_sequence + @as(u64, delta);
    self.last_response_sequence = sequence;
    return sequence;
}

fn readResponse(self: *Inbox, reader: *Reader) !Response {
    var header: [header_size]u8 = undefined;
    try reader.readSliceAll(&header);

    const response_type = header[0];
    const event_type = response_type & 0x7f;

    if (response_type == 0) {
        const wire_sequence = std.mem.readInt(u16, header[2..4], self.byte_order);
        const sequence = try self.extendSequence(wire_sequence);

        return .{
            .x11_error = .{
                .sequence = sequence,
                .bytes = header,
            },
        };
    }

    if (response_type == 1) {
        const wire_sequence = std.mem.readInt(u16, header[2..4], self.byte_order);
        const bytes = try self.readVariableMessage(reader, header);

        errdefer self.allocator.free(bytes);

        const sequence = try self.extendSequence(wire_sequence);

        return .{
            .reply = .{
                .sequence = sequence,
                .bytes = bytes,
            },
        };
    }

    if (event_type < 2) return error.InvalidResponseType;

    const bytes = if (event_type == 35)
        try self.readVariableMessage(reader, header)
    else
        try self.copyHeader(header);
    errdefer self.allocator.free(bytes);

    const sequence: ?u64 = if (event_type == 11)
        null
    else
        try self.extendSequence(
            std.mem.readInt(u16, header[2..4], self.byte_order),
        );

    return .{
        .event = .{
            .sequence = sequence,
            .bytes = bytes,
        },
    };
}

fn copyHeader(self: *Inbox, header: [header_size]u8) ![]u8 {
    const bytes = try self.allocator.alloc(u8, header_size);
    @memcpy(bytes, &header);
    return bytes;
}

fn readVariableMessage(
    self: *Inbox,
    reader: *Reader,
    header: [header_size]u8,
) ![]u8 {
    const length_words = std.mem.readInt(u32, header[4..8], self.byte_order);

    const trailing_length = std.math.mul(
        usize,
        @as(usize, length_words),
        4,
    ) catch return error.MessageTooLarge;

    const total_length = std.math.add(
        usize,
        header_size,
        trailing_length,
    ) catch return error.MessageTooLarge;

    const bytes = try self.allocator.alloc(u8, total_length);
    errdefer self.allocator.free(bytes);

    @memcpy(bytes[0..header_size], &header);

    if (trailing_length != 0) {
        try reader.readSliceAll(bytes[header_size..]);
    }

    return bytes;
}

test "reads a reply and associates its full sequence" {
    const bytes = [_]u8{
        1, 0, 1, 0,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(1);
    try std.testing.expect(try inbox.receive(&reader));

    const response = inbox.take(1).?;
    defer inbox.release(response);

    try std.testing.expect(response == .reply);
    try std.testing.expectEqual(@as(u64, 1), response.reply.sequence);
    try std.testing.expectEqual(@as(usize, 32), response.reply.bytes.len);
    try std.testing.expect(inbox.take(1) == null);
    try std.testing.expectError(error.UnknownRequest, inbox.wait(&reader, 1));
}

test "reads a GenericEvent with its trailing data" {
    const header = [_]u8{
        35 | 0x80, 7, 1, 0,
        2, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const bytes = header ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(1);
    try std.testing.expect(try inbox.receive(&reader));

    const response = inbox.takeEvent().?;
    defer inbox.release(response);

    try std.testing.expect(response == .event);
    try std.testing.expectEqual(@as(?u64, 1), response.event.sequence);
    try std.testing.expectEqual(@as(usize, 40), response.event.bytes.len);
    try std.testing.expectEqual(@as(u8, 0x80 | 35), response.event.bytes[0]);
}

test "KeymapNotify has no sequence number" {
    const bytes = [_]u8{11} ++ ([_]u8{0} ** 31);

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try std.testing.expect(try inbox.receive(&reader));

    const response = inbox.takeEvent().?;
    defer inbox.release(response);

    try std.testing.expectEqual(@as(?u64, null), response.event.sequence);
}

test "extends the wire sequence across 16-bit wraparound" {
    const bytes = [_]u8{
        1, 0, 0, 0,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    inbox.last_request_sequence = 65535;
    inbox.last_response_sequence = 65535;
    try inbox.noteRequest(65536);

    try std.testing.expect(try inbox.receive(&reader));

    const response = inbox.take(65536).?;
    defer inbox.release(response);

    try std.testing.expectEqual(@as(u64, 65536), response.reply.sequence);
}

test "synchronization reply is consumed internally" {
    const old_reply = [_]u8{
        1, 0, 0xfe, 0xff,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const sync_reply = [_]u8{
        1, 0, 0xff, 0xff,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const bytes = old_reply ++ sync_reply;

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(65534);
    try inbox.noteSynchronization(65535);
    try inbox.noteRequest(65536);

    try std.testing.expect(try inbox.receive(&reader));
    try std.testing.expect(!try inbox.receive(&reader));
    try std.testing.expectEqual(@as(usize, 0), inbox.synchronizations.items.len);

    const response = inbox.take(65534).?;
    defer inbox.release(response);

    try std.testing.expectEqual(@as(u64, 65534), response.reply.sequence);
}

test "waits for replies out of request order" {
    const first = [_]u8{
        1, 0, 1, 0,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const second = [_]u8{
        1, 0, 2, 0,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const bytes = first ++ second;

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(1);
    try inbox.noteRequest(2);

    try std.testing.expect(try inbox.receive(&reader));
    try std.testing.expect(try inbox.receive(&reader));

    const response_two = try inbox.wait(&reader, 2);
    defer inbox.release(response_two);
    try std.testing.expectEqual(@as(u64, 2), response_two.reply.sequence);

    const response_one = try inbox.wait(&reader, 1);
    defer inbox.release(response_one);
    try std.testing.expectEqual(@as(u64, 1), response_one.reply.sequence);
}

test "classifies an X11 protocol error and associates its request" {
    const bytes = [_]u8{
        0, 3, 1, 0,
        0x78, 0x56, 0x34, 0x12,
        0xbc, 0x9a, 43,
    } ++ ([_]u8{0} ** 21);

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(1);
    try std.testing.expect(try inbox.receive(&reader));

    const response = try inbox.wait(&reader, 1);
    defer inbox.release(response);

    try std.testing.expect(response == .x11_error);
    try std.testing.expectEqual(@as(u64, 1), response.x11_error.sequence);
    try std.testing.expectEqual(@as(u8, 3), response.x11_error.bytes[1]);
}

test "rejects duplicate replies for one request" {
    const reply = [_]u8{
        1, 0, 1, 0,
        0, 0, 0, 0,
    } ++ ([_]u8{0} ** 24);
    const bytes = reply ++ reply;

    var reader = Reader.fixed(&bytes);
    var inbox = Inbox.init(std.testing.allocator, .little);
    defer inbox.deinit();

    try inbox.noteRequest(1);
    try std.testing.expect(try inbox.receive(&reader));
    try std.testing.expectError(error.DuplicateResponse, inbox.receive(&reader));

    const response = try inbox.wait(&reader, 1);
    defer inbox.release(response);
    try std.testing.expectEqual(@as(u64, 1), response.reply.sequence);
}
