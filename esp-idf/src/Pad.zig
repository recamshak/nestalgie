//! The BLE pad for controller 1, which `components/ble_pad` keeps connected.
const nestalgie = @import("nestalgie");
const idf = @import("idf.zig");
const PadLink = @import("PadLink.zig");
const PadModel = @import("pad_model.zig").PadModel;
const c = idf.c;

const enabled = @hasDecl(c, "CONFIG_BT_NIMBLE_ENABLED");

var link: PadLink = .{};

const callbacks: c.ble_pad_callbacks_t = .{
    .connected = onConnected,
    .report = onReport,
    .disconnected = onDisconnected,
};

/// Without Bluetooth in the build, no pad ever connects.
pub fn start() idf.Error!void {
    if (enabled) try idf.check(c.ble_pad_start(&callbacks));
}

/// See `PadLink.poll`.
pub fn poll() ?nestalgie.Controller.Status {
    return link.poll();
}

fn onConnected(vendor_id: u16, product_id: u16) callconv(.c) bool {
    const model = PadModel.identify(vendor_id, product_id) orelse return false;
    link.connect(model);
    return true;
}

fn onReport(report: [*c]const u8, length: usize) callconv(.c) void {
    link.receive(report[0..length]);
}

fn onDisconnected() callconv(.c) void {
    link.disconnect();
}
