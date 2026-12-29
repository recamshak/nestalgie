//! Byte encoding of the emulated state. A component lists its fields once in `transferState`, for both directions.
const std = @import("std");

pub const Encoder = StateStream(.encode);
pub const Decoder = StateStream(.decode);

/// Integers are little-endian and take whole bytes. `bytes` must be long enough for every transferred value.
fn StateStream(comptime direction: enum { encode, decode }) type {
    return struct {
        const Self = @This();

        pub const is_decoder = direction == .decode;
        pub const Error = if (is_decoder) error{Damaged} else error{};

        bytes: if (is_decoder) []const u8 else []u8,
        position: usize = 0,

        /// Transfers the values that a tuple of pointers points to, in order. A pointer to an unpacked struct needs the
        /// method `transferState`.
        pub fn values(self: *Self, pointers: anytype) Error!void {
            inline for (pointers) |pointer| try self.value(pointer);
        }

        fn value(self: *Self, pointer: anytype) Error!void {
            const T = @typeInfo(@TypeOf(pointer)).pointer.child;
            switch (@typeInfo(T)) {
                .int => if (is_decoder) {
                    pointer.* = try self.readInt(T);
                } else self.writeInt(T, pointer.*),
                .bool => if (is_decoder) {
                    pointer.* = try self.readInt(u1) == 1;
                } else self.writeInt(u1, @intFromBool(pointer.*)),
                .@"enum" => |info| if (is_decoder) {
                    pointer.* = std.enums.fromInt(T, try self.readInt(info.tag_type)) orelse return error.Damaged;
                } else self.writeInt(info.tag_type, @backingInt(pointer.*)),
                .@"struct" => |info| if (info.layout == .@"packed") {
                    const Bits = @Int(.unsigned, @bitSizeOf(T));
                    if (is_decoder) {
                        pointer.* = @bitCast(try self.readInt(Bits));
                    } else self.writeInt(Bits, @bitCast(pointer.*));
                } else try pointer.transferState(self),
                .optional => |info| {
                    var has_value: bool = if (is_decoder) undefined else pointer.* != null;
                    try self.value(&has_value);
                    var payload: info.child = if (is_decoder) undefined else pointer.* orelse std.mem.zeroes(info.child);
                    try self.value(&payload);
                    if (is_decoder) pointer.* = if (has_value) payload else null;
                },
                .array => for (pointer) |*element| try self.value(element),
                else => comptime unreachable,
            }
        }

        /// Copies a memory whose bytes are all valid.
        pub fn memory(self: *Self, contents: []u8) void {
            const encoded = self.take(contents.len);
            if (is_decoder) @memcpy(contents, encoded) else @memcpy(encoded, contents);
        }

        /// Leaves the next `len` bytes unused.
        pub fn skip(self: *Self, len: usize) void {
            _ = self.take(len);
        }

        /// Checks an invariant of the transferred values that the emulator relies on.
        pub fn require(_: *Self, holds: bool) Error!void {
            if (is_decoder) {
                if (!holds) return error.Damaged;
            } else std.debug.assert(holds);
        }

        fn readInt(self: *Self, comptime T: type) Error!T {
            const Encoded = std.math.ByteAlignedInt(T);
            const len = @divExact(@bitSizeOf(Encoded), 8);
            const encoded = std.mem.readInt(Encoded, self.take(len)[0..len], .little);
            return std.math.cast(T, encoded) orelse error.Damaged;
        }

        fn writeInt(self: *Self, comptime T: type, integer: T) void {
            const Encoded = std.math.ByteAlignedInt(T);
            const len = @divExact(@bitSizeOf(Encoded), 8);
            std.mem.writeInt(Encoded, self.take(len)[0..len], integer, .little);
        }

        fn take(self: *Self, len: usize) @FieldType(Self, "bytes") {
            defer self.position += len;
            return self.bytes[self.position..][0..len];
        }
    };
}
