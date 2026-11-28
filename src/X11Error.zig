//! A decoded X11 protocol error.

const Endian = @import("std").builtin.Endian;

/// Describes an error reported by the X11 server.
pub const X11Error = struct {
    /// X11 error code. Extension errors may use values 128 through 255.
    code: u8,

    /// Full client-side sequence number of the failed request.
    sequence: u64,

    /// Resource ID, atom, or value associated with the error.
    bad_value: u32,

    /// Minor opcode of the failed request.
    minor_opcode: u16,

    /// Major opcode of the failed request.
    major_opcode: u8,

    /// Decodes the fixed 32-byte X11 error payload.
    pub fn decode(
        bytes: []const u8,
        sequence: u64,
        byte_order: Endian,
    ) !X11Error {
        if (bytes.len != 32) return error.InvalidMessageLength;
        if (bytes[0] != 0) return error.InvalidResponseType;

        const wire_sequence = @as(u16, @truncate(sequence));
        if (@as(u16, std.mem.readInt(u16, bytes[2..4], byte_order)) != wire_sequence) {
            return error.SequenceMismatch;
        }

        return .{
            .code = bytes[1],
            .sequence = sequence,
            .bad_value = std.mem.readInt(u32, bytes[4..8], byte_order),
            .minor_opcode = std.mem.readInt(u16, bytes[8..10], byte_order),
            .major_opcode = bytes[10],
        };
    }
};

const std = @import("std");

test "decodes an X11 protocol error" {
    const bytes = [_]u8{
        0, 3, 0x34, 0x12,
        0x78, 0x56, 0x34, 0x12,
        0xbc, 0x9a, 43,
    } ++ ([_]u8{0} ** 21);

    const err = try X11Error.decode(&bytes, 0x1234, .little);

    try std.testing.expectEqual(@as(u8, 3), err.code);
    try std.testing.expectEqual(@as(u64, 0x1234), err.sequence);
    try std.testing.expectEqual(@as(u32, 0x12345678), err.bad_value);
    try std.testing.expectEqual(@as(u16, 0x9abc), err.minor_opcode);
    try std.testing.expectEqual(@as(u8, 43), err.major_opcode);
}
