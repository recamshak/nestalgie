//! Decodes the BLE HID input reports of the supported pads. The byte offsets exclude the report ID, which a BLE
//! notification does not carry.
const std = @import("std");
const nestalgie = @import("nestalgie");

const Buttons = nestalgie.Controller.Status;

pub const PadModel = enum(u8) {
    @"8bitdo_ultimate_3c_plus",

    /// Returns null for an unsupported pad.
    pub fn identify(vendor_id: u16, product_id: u16) ?PadModel {
        return if (vendor_id == 0x2dc8 and product_id == 0x2067) .@"8bitdo_ultimate_3c_plus" else null;
    }

    /// Returns null if the report is too short.
    pub fn decode(self: PadModel, report: []const u8) ?Buttons {
        return switch (self) {
            .@"8bitdo_ultimate_3c_plus" => decodeUltimate3cPlus(report),
        };
    }
};

const Ultimate3cPlusReport = extern struct {
    /// Counts clockwise from 0 for up to 7 for up and left. Other values mean released.
    dpad: u8,
    left_stick_x: u8,
    left_stick_y: u8,
    unused: [4]u8,
    face_buttons: packed struct(u8) { a: bool, b: bool, unused_2: u1, x: bool, y: bool, unused_5: u3 },
    menu_buttons: packed struct(u8) { unused_0: u2, minus: bool, plus: bool, unused_4: u4 },
};

fn decodeUltimate3cPlus(bytes: []const u8) ?Buttons {
    if (bytes.len < @sizeOf(Ultimate3cPlusReport)) return null;
    const report = std.mem.bytesToValue(Ultimate3cPlusReport, bytes[0..@sizeOf(Ultimate3cPlusReport)]);
    var buttons = dpadDirections(report.dpad) orelse stickDirections(report.left_stick_x, report.left_stick_y);
    buttons.a = @intFromBool(report.face_buttons.a or report.face_buttons.y);
    buttons.b = @intFromBool(report.face_buttons.b or report.face_buttons.x);
    buttons.select = @intFromBool(report.menu_buttons.minus);
    buttons.start = @intFromBool(report.menu_buttons.plus);
    return buttons;
}

/// Returns null while the D-pad is released.
fn dpadDirections(dpad: u8) ?Buttons {
    return switch (dpad) {
        0 => .{ .up = 1 },
        1 => .{ .up = 1, .right = 1 },
        2 => .{ .right = 1 },
        3 => .{ .down = 1, .right = 1 },
        4 => .{ .down = 1 },
        5 => .{ .down = 1, .left = 1 },
        6 => .{ .left = 1 },
        7 => .{ .up = 1, .left = 1 },
        else => null,
    };
}

/// The stick rests at 0x80 on both axes. A direction is pressed past half the distance to the end of its axis.
fn stickDirections(x: u8, y: u8) Buttons {
    const low = 0x40;
    const high = 0xc0;
    return .{
        .left = @intFromBool(x < low),
        .right = @intFromBool(x > high),
        .up = @intFromBool(y < low),
        .down = @intFromBool(y > high),
    };
}

fn expectDecoded(expected: ?Buttons, comptime report_hex: []const u8) !void {
    var buffer: [report_hex.len / 2]u8 = undefined;
    const report = try std.fmt.hexToBytes(&buffer, report_hex);
    try std.testing.expectEqual(expected, PadModel.@"8bitdo_ultimate_3c_plus".decode(report));
}

test "only the 8BitDo Ultimate 3C+ is supported" {
    try std.testing.expectEqual(.@"8bitdo_ultimate_3c_plus", PadModel.identify(0x2dc8, 0x2067));
    try std.testing.expectEqual(null, PadModel.identify(0x2dc8, 0x301b));
    try std.testing.expectEqual(null, PadModel.identify(0x057e, 0x2067));
}

test "captured resting report presses nothing" {
    try expectDecoded(.{}, "0f80808080000000000000680f5900000000000000000000000000005a7913df");
}

test "captured D-pad reports press one or two directions" {
    try expectDecoded(.{ .up = 1 }, "0080808080000000000000680f58000000000000000000000000b0933414d2");
    try expectDecoded(.{ .up = 1, .right = 1 }, "0180808080000000000000640f5800000000000000000000000090803915da");
    try expectDecoded(.{ .right = 1 }, "0280808080000000000000680f58000000000000000000000000b0c9a215da");
    try expectDecoded(.{ .down = 1, .right = 1 }, "0380808080000000000000680f5800000000000000000000000050621e16dc");
    try expectDecoded(.{ .down = 1 }, "0480808080000000000000640f58000000000000000000000000f00f5816db");
    try expectDecoded(.{ .down = 1, .left = 1 }, "0580808080000000000000680f5800000000000000000000000090d4a216de");
    try expectDecoded(.{ .left = 1 }, "0680808080000000000000680f58000000000000000000000000d05be516d9");
    try expectDecoded(.{ .up = 1, .left = 1 }, "0780808080000000000000680f5800000000000000000000000080fd6517d3");
}

test "captured button reports press the mapped NES buttons" {
    try expectDecoded(.{ .a = 1 }, "0f80808080000001000000640f580000000000000000000000003088d517dd");
    try expectDecoded(.{ .b = 1 }, "0f80808080000002000000680f580000000000000000000000005001b418e2");
    try expectDecoded(.{ .b = 1 }, "0f80808080000008000000640f5800000000000000000000000010952819db");
    try expectDecoded(.{ .a = 1 }, "0f80808080000010000000640f5800000000000000000000000090f46119d5");
    try expectDecoded(.{ .select = 1 }, "0f80808080000000040000680f5800000000000000000000000030d0bd19da");
    try expectDecoded(.{ .start = 1 }, "0f80808080000000080000640f58000000000000000000000000b0562f1ade");
}

test "captured left stick reports press one direction" {
    try expectDecoded(.{ .left = 1 }, "0f00888080000000000000680f580000000000000000000000003050f61ad8");
    try expectDecoded(.{ .right = 1 }, "0fff9a8080000000000000640f580000000000000000000000007015821bdc");
    try expectDecoded(.{ .up = 1 }, "0f8a008080000000000000680f58000000000000000000000000803ed51bcb");
    try expectDecoded(.{ .down = 1 }, "0f60ff8080000000000000680f580000000000000000000000002003201cde");
}

test "the stick presses a direction past half its range" {
    try expectDecoded(.{}, "0f4040808000000000");
    try expectDecoded(.{}, "0fc0c0808000000000");
    try expectDecoded(.{ .left = 1, .up = 1 }, "0f3f3f808000000000");
    try expectDecoded(.{ .right = 1, .down = 1 }, "0fc1c1808000000000");
}

test "the stick is ignored on both axes while the D-pad is pressed" {
    try expectDecoded(.{ .left = 1 }, "06ffff808000000000");
}

test "unknown button bits are ignored" {
    try expectDecoded(.{ .start = 1 }, "0f808080800000e4f8ff");
}

test "a report without the last button byte is rejected" {
    try expectDecoded(null, "0f80808080000001");
    try expectDecoded(null, "");
}
