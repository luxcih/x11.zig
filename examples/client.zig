const std = @import("std");
const x11 = @import("x11");

pub fn main(init: std.process.Init) !void {
    const tmpdir = init.environ_map.get("TMPDIR") orelse
        return error.MissingTmpDir;

    var socket_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const socket_path = try std.fmt.bufPrint(
        &socket_path_buffer,
        "{s}/.X11-unix/X0",
        .{tmpdir},
    );

    var client = try x11.Client.open(
        init.gpa,
        init.io,
        .{ .unix = socket_path },
    );
    defer client.close();

    const reply = try client.request(x11.GetInputFocus{});

    switch (reply.status) {
        .success => std.debug.print(
            "Current input focus: 0x{x}\n",
            .{reply.focus.?},
        ),
        .protocol_error => |*| std.debug.print(
            "GetInputFocus failed with X11 error {}.\n",
            .{reply.protocol_error.?.code},
        ),
    }
}
