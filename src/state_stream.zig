//! Byte encoding of the emulated state. A component lists its fields once in `transferState`, for both directions and for
//! the layout.
const std = @import("std");

pub const Encoder = StateStream(.encode);
pub const Decoder = StateStream(.decode);
/// Advances `position` like the encoder does, and writes nothing.
pub const LengthCounter = StateStream(.count);

/// Integers are little-endian and take whole bytes. `bytes` must be long enough for every transferred value.
fn StateStream(comptime mode: enum { encode, decode, count }) type {
    return struct {
        const Self = @This();

        pub const is_decoder = mode == .decode;
        pub const Error = if (is_decoder) error{Damaged} else error{};

        bytes: switch (mode) {
            .encode => []u8,
            .decode => []const u8,
            .count => void,
        },
        position: usize = 0,

        /// Transfers the fields of the struct at `parent` that a tuple of enum literals names, in order. An unpacked struct
        /// needs the method `transferState`. A tagged union needs it for every payload. Only the active payload is
        /// transferred, so the decoder needs the union with the same payload already active.
        pub fn fields(self: *Self, parent: anytype, comptime names: anytype) Error!void {
            inline for (names) |name| try self.value(&@field(parent, @tagName(name)));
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
                .@"struct" => if (comptime hasOwnFieldList(T)) {
                    try pointer.transferState(self);
                } else {
                    const Bits = @Int(.unsigned, @bitSizeOf(T));
                    if (is_decoder) {
                        pointer.* = @bitCast(try self.readInt(Bits));
                    } else self.writeInt(Bits, @bitCast(pointer.*));
                },
                .@"union" => switch (pointer.*) {
                    inline else => |*payload| try payload.transferState(self),
                },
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

        /// Copies a memory whose bytes are all valid. Without `contents`, its bytes stay unused.
        pub fn memory(self: *Self, comptime _: []const u8, comptime len: usize, contents: ?*[len]u8) void {
            if (mode == .count) return self.advance(len);
            const encoded = self.take(len);
            const present = contents orelse return;
            if (is_decoder) @memcpy(present, encoded) else @memcpy(encoded, present);
        }

        /// Checks an invariant of the transferred values that the emulator relies on.
        pub fn require(_: *Self, holds: bool) Error!void {
            if (is_decoder) {
                if (!holds) return error.Damaged;
            } else std.debug.assert(holds);
        }

        fn readInt(self: *Self, comptime T: type) Error!T {
            const Encoded = std.math.ByteAlignedInt(T);
            const len = comptime encodedLen(T);
            const encoded = std.mem.readInt(Encoded, self.take(len)[0..len], .little);
            return std.math.cast(T, encoded) orelse error.Damaged;
        }

        fn writeInt(self: *Self, comptime T: type, integer: T) void {
            const Encoded = std.math.ByteAlignedInt(T);
            const len = comptime encodedLen(T);
            if (mode == .count) return self.advance(len);
            std.mem.writeInt(Encoded, self.take(len)[0..len], integer, .little);
        }

        fn take(self: *Self, len: usize) @FieldType(Self, "bytes") {
            defer self.advance(len);
            return self.bytes[self.position..][0..len];
        }

        fn advance(self: *Self, len: usize) void {
            self.position += len;
        }
    };
}

/// Writes one line per value with its name, its encoded length and the numbers of an enum. The names are part of the layout,
/// so that two values of the same length cannot be swapped unnoticed. The layout does not depend on the recorded values,
/// except on which payload of the tagged union is active.
pub const LayoutRecorder = struct {
    pub const is_decoder = false;
    pub const Error = error{};
    const max_depth = 8;

    /// Holds only the place of the tagged union.
    shared_layout: std.Io.Writer,
    /// Layout of the active payload of the tagged union.
    payload_layout: std.Io.Writer,
    is_in_payload: bool = false,
    path: [max_depth][]const u8 = undefined,
    depth: usize = 0,

    /// The buffers must be long enough for the layouts.
    pub fn init(shared_buffer: []u8, payload_buffer: []u8) LayoutRecorder {
        return .{ .shared_layout = .fixed(shared_buffer), .payload_layout = .fixed(payload_buffer) };
    }

    pub fn fields(self: *LayoutRecorder, parent: anytype, comptime names: anytype) Error!void {
        inline for (names) |name| try self.value(@tagName(name), &@field(parent, @tagName(name)));
    }

    fn value(self: *LayoutRecorder, name: []const u8, pointer: anytype) Error!void {
        const T = @typeInfo(@TypeOf(pointer)).pointer.child;
        if (@typeInfo(T) == .@"union") {
            self.record(name, "payload");
            const outer_depth = self.depth;
            self.depth = 0;
            self.is_in_payload = true;
            defer {
                self.depth = outer_depth;
                self.is_in_payload = false;
            }
            switch (pointer.*) {
                inline else => |*payload| try payload.transferState(self),
            }
        } else if (comptime hasOwnFieldList(T)) {
            self.path[self.depth] = name;
            self.depth += 1;
            defer self.depth -= 1;
            try pointer.transferState(self);
        } else self.record(name, comptime encodedShape(T));
    }

    pub fn memory(self: *LayoutRecorder, comptime name: []const u8, comptime len: usize, _: ?*[len]u8) void {
        self.record(name, std.fmt.comptimePrint("{d}", .{len}));
    }

    pub fn require(_: *LayoutRecorder, _: bool) Error!void {}

    fn record(self: *LayoutRecorder, name: []const u8, shape: []const u8) void {
        const layout = if (self.is_in_payload) &self.payload_layout else &self.shared_layout;
        for (self.path[0..self.depth]) |ancestor| layout.print("{s}.", .{ancestor}) catch @panic("layout buffer too short");
        layout.print("{s} {s}\n", .{ name, shape }) catch @panic("layout buffer too short");
    }

    fn encodedShape(comptime T: type) []const u8 {
        return switch (@typeInfo(T)) {
            .@"enum" => |info| {
                var shape: []const u8 = std.fmt.comptimePrint("{d}", .{encodedLen(T)});
                for (info.field_names, info.field_values) |name, number| {
                    shape = shape ++ std.fmt.comptimePrint(" {s}={d}", .{ name, number });
                }
                return shape;
            },
            .optional => |info| std.fmt.comptimePrint("{d} + {s}", .{ encodedLen(bool), encodedShape(info.child) }),
            .array => |info| std.fmt.comptimePrint("{d} x {s}", .{ info.len, encodedShape(info.child) }),
            else => std.fmt.comptimePrint("{d}", .{encodedLen(T)}),
        };
    }
};

fn hasOwnFieldList(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.layout != .@"packed" or @hasDecl(T, "transferState"),
        else => false,
    };
}

fn encodedLen(comptime T: type) usize {
    return @divExact(@bitSizeOf(std.math.ByteAlignedInt(@Int(.unsigned, @bitSizeOf(T)))), 8);
}

const testing = std.testing;

test "every kind of value has a fixed encoding and decodes to itself" {
    const Bank = struct {
        number: u5,

        pub fn transferState(self: *@This(), stream: anytype) !void {
            try stream.fields(self, .{.number});
        }
    };
    const State = struct {
        integer: u12,
        flag: bool,
        mode: enum(u2) { off = 0, on = 2 },
        register: packed struct(u8) { low: u3, high: u5 },
        present: ?u8,
        absent: ?u8,
        array: [2]u16,
        bank: Bank,
        payload: union(enum) {
            bank: Bank,
        },

        const names = .{ .integer, .flag, .mode, .register, .present, .absent, .array, .bank, .payload };
    };
    var state: State = .{
        .integer = 0xABC,
        .flag = true,
        .mode = .on,
        .register = .{ .low = 1, .high = 2 },
        .present = 0x77,
        .absent = null,
        .array = .{ 0x1234, 0x5678 },
        .bank = .{ .number = 0x1F },
        .payload = .{ .bank = .{ .number = 0x1E } },
    };
    const expected = [_]u8{ 0xBC, 0x0A, 1, 2, 0x11, 1, 0x77, 0, 0, 0x34, 0x12, 0x78, 0x56, 0x1F, 0x1E };

    var bytes: [expected.len]u8 = @splat(0);
    var encoder: Encoder = .{ .bytes = &bytes };
    try encoder.fields(&state, State.names);
    try testing.expectEqualSlices(u8, &expected, &bytes);

    var counter: LengthCounter = .{ .bytes = {} };
    try counter.fields(&state, State.names);
    try testing.expectEqual(expected.len, counter.position);

    var decoded: State = undefined;
    decoded.payload = .{ .bank = undefined };
    var decoder: Decoder = .{ .bytes = &bytes };
    try decoder.fields(&decoded, State.names);
    try testing.expectEqualDeep(state, decoded);
}
