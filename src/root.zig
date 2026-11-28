//! A modern Zig-native X11 client library.

pub const Client = @import("Client.zig");
pub const Cookie = @import("Cookie.zig").Cookie;
pub const Connection = @import("Connection.zig");
pub const Display = @import("Display.zig").Display;
pub const GetInputFocus = @import("requests/GetInputFocus.zig").GetInputFocus;
pub const Handshake = @import("Handshake.zig");
pub const X11Error = @import("X11Error.zig").X11Error;
