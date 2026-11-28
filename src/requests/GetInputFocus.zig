//! Implements the core GetInputFocus request.

const std = @import("std");
const X11Error = @import("../X11Error.zig").X11Error;

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Writer = std.Io.Writer;

/// Requests the server's current input focus.
pub const GetInputFocus = struct {
    /// Result returned by the server.
    pub const Reply = union(enum) {
        /// The request succeeded.
        success: Success,

        /// The server rejected the request.
        x11_error: X11Error,
    };

    /// Successful GetInputFocus reply data.
    pub const Success = struct {
        /// Revert-to behavior associated with the current focus.
        revert_to: RevertTo,

        /// Current focus window. Zero represents None.
        focus: u32,
    };

    /// Revert-to behavior returned by the X server.
    pub const RevertTo = enum(u8) {
        none = 0,
        pointer_root = 1,
        parent = 2,
    };

    /// Encodes the four-byte GetInputFocus request.
    pub fn encode(
        _: GetInputFocus,
        writer: *Writer,
        byte_order: Endian,
    ) !void {
        try writer.writeByte(43);
        try writer.writeByte(0);
        try writer.writeInt(u16, 1, byte_order);
    }

    /// Decodes a successful GetInputFocus reply.
    pub fn decodeReply(
        _: Allocator,
        bytes: []const u8,
        byte_order: Endian,
    ) !Reply {
        if (bytes.len != 32) return error.InvalidMessageLength;
        if (bytes[0] != 1) return error.InvalidResponseType;

        const length = std.mem.readInt(u32, bytes[4..8], byte_order);
        if (length != 0) return error.InvalidMessageLength;

        const revert_to: RevertTo = switch (bytes[1]) {
            0 => .none,
            1 => .pointer_root,
            2 => .parent,
            else => return error.InvalidReply,
        };

        return .{
            .success = .{
                .revert_to = revert_to,
                .focus = std.mem.readInt(u32, bytes[8..12], byte_order),
            },
        };
    }
};

test "encodes GetInputFocus" {
    var bytes: [4]u8 = undefined;
    var writer = Writer.fixed(&bytes);

    try GetInputFocus.encode(.{}, &writer, .little);

    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 43, 0, 1, 0 },
        writer.buffered(),
    );
}

test "decodes GetInputFocus reply" {
    const bytes = [_]u8{
        1, 2, 7, 0,
        0, 0, 0, 0,
        0x78, 0x56, 0x34, 0x12,
    } ++ ([_]u8{0} ** 20);

    const reply = try GetInputFocus.decodeReply(
        std.testing.allocator,
        &bytes,
        .little,
    );

    try std.testing.expect(reply == .success);
    try std.testing.expectEqual(GetInputFocus.RevertTo.parent, reply.success.revert_to);
    try std.testing.expectEqual(@as(u32, 0x12345678), reply.success.focus);
}
