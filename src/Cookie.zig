//! A typed handle identifying one request sent by a Client.

/// Identifies a request and its associated reply type.
///
/// The sequence number is an internal, monotonically increasing client
/// sequence. It is not the 16-bit value transmitted by the X11 protocol.
pub fn Cookie(comptime RequestType: type, comptime ReplyType: type) type {
    return struct {
        /// Internal sequence number assigned to this request.
        sequence: u64,

        /// Type of the request represented by this cookie.
        pub const Request = RequestType;

        /// Reply type associated with the request.
        pub const Reply = ReplyType;
    };
}

test "cookie retains its request and reply types" {
    const Request = struct {};
    const Reply = struct {};

    const RequestCookie = Cookie(Request, Reply);
    const cookie: RequestCookie = .{ .sequence = 42 };

    try @import("std").testing.expectEqual(@as(u64, 42), cookie.sequence);
    try @import("std").testing.expect(RequestCookie.Request == Request);
    try @import("std").testing.expect(RequestCookie.Reply == Reply);
}
