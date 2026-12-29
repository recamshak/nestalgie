//! Runs the SingleStepTests 65x02 suite from `65x02/nes6502/v1` against `Nes6502`.
const std = @import("std");
const Nes6502 = @import("cpu.zig").Nes6502;
const StatusFlags = @import("cpu.zig").StatusFlags;
const max_instruction_length = @import("cpu.zig").max_instruction_length;

const Allocator = std.mem.Allocator;

const TestCase = struct {
    name: []u8,
    initial: CpuState,
    final: CpuState,
    cycles: []BusEvent,
};

const BusEvent = struct {
    u16, // address
    u8, // value
    []const u8, // "read" or "write"
};

const CpuState = struct {
    pc: u16,
    s: u8,
    a: u8,
    x: u8,
    y: u8,
    p: u8,
    ram: []struct { u16, u8 },
};

const TestBus = struct {
    memory: []u8,
    events: std.ArrayList(BusEvent),
    split_instruction: [max_instruction_length]u8 = undefined,

    pub inline fn read_u8(self: *TestBus, address: u16) u8 {
        const val = self.memory[address];
        self.events.appendAssumeCapacity(.{ address, val, "read" });
        return val;
    }
    pub inline fn instructionAt(self: *TestBus, address: u16) [*]const u8 {
        if (address <= self.memory.len - max_instruction_length) return self.memory[address..].ptr;
        for (&self.split_instruction, 0..) |*byte, offset| byte.* = self.memory[address +% @as(u16, @intCast(offset))];
        return &self.split_instruction;
    }
    pub inline fn write_u8(self: *TestBus, address: u16, value: u8) void {
        self.memory[address] = value;
        self.events.appendAssumeCapacity(.{ address, value, "write" });
    }
};

fn loadTestSuite(file_buffer: []u8, allocator: Allocator, dir: std.Io.Dir, op: usize) !std.json.Parsed([]TestCase) {
    var filename_buffer: [10]u8 = undefined;
    const filename = try std.fmt.bufPrint(&filename_buffer, "{x:02}.json", .{op});
    const contents = try dir.readFile(std.testing.io, filename, file_buffer);
    return try std.json.parseFromSlice([]TestCase, allocator, contents, std.json.ParseOptions{
        .ignore_unknown_fields = true,
    });
}

/// `Cpu.op_table` holds comptime-only functions, so a runtime opcode cannot index it.
fn opCodesRunning(comptime Cpu: type, comptime operation: std.meta.Tag(@TypeOf(Cpu.op_table[0].@"0"))) [256]bool {
    var runs_operation: [256]bool = undefined;
    for (Cpu.op_table, &runs_operation) |op_code, *runs| runs.* = op_code.@"0" == operation;
    return runs_operation;
}

/// The hardware accesses the bus in every cycle. `Nes6502` leaves out the reads whose value the hardware discards
/// and the first of two writes to the same address, and `instructionAt` records no events.
fn expectBusEvents(hardware: []const BusEvent, actual: []const BusEvent) !void {
    var remaining = actual;
    for (hardware, 1..) |event, next_index| {
        const address, const value, const kind = event;
        const is_overwritten = next_index < hardware.len and hardware[next_index].@"0" == address and std.mem.eql(u8, hardware[next_index].@"2", "write");
        if (is_overwritten and std.mem.eql(u8, kind, "write")) continue;
        if (remaining.len > 0 and remaining[0].@"0" == address and remaining[0].@"1" == value and std.mem.eql(u8, remaining[0].@"2", kind)) {
            remaining = remaining[1..];
        } else if (std.mem.eql(u8, kind, "write")) {
            return error.MissingWrite;
        }
    }
    if (remaining.len > 0) return error.UnexpectedBusEvent;
}

test "nes6502 test suite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var bus = TestBus{
        .memory = try allocator.alloc(u8, 1 << 16),
        .events = try std.ArrayList(BusEvent).initCapacity(allocator, 32),
    };
    const file_buffer = try allocator.alloc(u8, 20 * 1024 * 1024);

    const Cpu = Nes6502(TestBus);
    const is_not_supported = comptime opCodesRunning(Cpu, .not_supported);
    const is_stop = comptime opCodesRunning(Cpu, .stop);
    const expectCpuState = struct {
        fn call(expected: CpuState, cpu: Cpu) !void {
            var expected_status: StatusFlags = @bitCast(expected.p);
            // Some test cases set the B flag, which the status register does not hold.
            expected_status.b = 0;
            try std.testing.expectEqual(cpu.status.pack(), expected_status);
            try std.testing.expectEqual(cpu.pc, expected.pc);
            try std.testing.expectEqual(cpu.s, expected.s);
            try std.testing.expectEqual(cpu.a, expected.a);
            try std.testing.expectEqual(cpu.x, expected.x);
            try std.testing.expectEqual(cpu.y, expected.y);
        }
    }.call;
    const expectMemoryState = struct {
        fn call(expected: []struct { u16, u8 }, actual: []u8) !void {
            for (expected) |addrVal| {
                try std.testing.expectEqual(actual[addrVal[0]], addrVal[1]);
            }
        }
    }.call;

    const dir = try std.Io.Dir.cwd().openDir(std.testing.io, "65x02/nes6502/v1", .{});
    defer dir.close(std.testing.io);
    for (0..256) |op_code| {
        if (is_not_supported[op_code]) {
            std.debug.print("FIXME: Skipping unsupported operation 0x{X:02}\n", .{op_code});
            continue;
        } else if (is_stop[op_code]) {
            std.debug.print("Skipping STP operation 0x{X:02}\n", .{op_code});
            continue;
        }

        std.debug.print("Running test suite for operation 0x{X:02}\n", .{op_code});
        const test_suite = try loadTestSuite(file_buffer, allocator, dir, op_code);
        defer test_suite.deinit();

        for (test_suite.value, 0..) |testCase, index| {
            bus.events.clearRetainingCapacity();
            const initial = testCase.initial;
            const expected = testCase.final;
            var cpu = Cpu{
                .bus = &bus,
                .status = .unpack(@bitCast(initial.p)),
                .pc = initial.pc,
                .s = initial.s,
                .a = initial.a,
                .x = initial.x,
                .y = initial.y,
            };
            for (initial.ram) |entry| {
                const addr, const value = entry;
                bus.memory[addr] = value;
            }

            const cycles = cpu.execute_next_op();

            expectBusEvents(testCase.cycles, bus.events.items) catch |err| {
                std.debug.print("Unexpected bus events for test case #{d}: {s}\n", .{ index, testCase.name });
                std.debug.print("Expected bus events:\n", .{});
                for (testCase.cycles) |event| {
                    std.debug.print("{s} @{X:04} => {X:02}\n", .{ event.@"2", event.@"0", event.@"1" });
                }
                std.debug.print("Actual bus events:\n", .{});
                for (bus.events.items) |event| {
                    std.debug.print("{s} @{X:04} => {X:02}\n", .{ event.@"2", event.@"0", event.@"1" });
                }
                return err;
            };
            std.testing.expectEqual(testCase.cycles.len, cycles) catch |err| {
                std.debug.print("Unexpected cycle count for test case #{d}: {s}\n", .{ index, testCase.name });
                return err;
            };
            expectCpuState(expected, cpu) catch |err| {
                const expected_status: StatusFlags = @bitCast(expected.p);
                const actual_status = cpu.status.pack();
                std.debug.print("Unexpected CPU state for test case #{d}: {s}\n", .{ index, testCase.name });
                std.debug.print("\tExpected\tActual\n", .{});
                std.debug.print("PC\t{X:04}\t\t{X:04}\n", .{ expected.pc, cpu.pc });
                std.debug.print("a\t{X:02}\t\t{X:02}\n", .{ expected.a, cpu.a });
                std.debug.print("x\t{X:02}\t\t{X:02}\n", .{ expected.x, cpu.x });
                std.debug.print("y\t{X:02}\t\t{X:02}\n", .{ expected.y, cpu.y });
                std.debug.print("s\t{X:02}\t\t{X:02}\n", .{ expected.s, cpu.s });
                std.debug.print("p\t{X:02}\t\t{X:02}\n", .{ expected.p, @as(u8, @bitCast(actual_status)) });
                std.debug.print("carry\t{d}\t\t{d}\n", .{ expected_status.carry, actual_status.carry });
                std.debug.print("zero\t{d}\t\t{d}\n", .{ expected_status.zero, actual_status.zero });
                std.debug.print("int\t{d}\t\t{d}\n", .{ expected_status.interrupt_disable, actual_status.interrupt_disable });
                std.debug.print("dec\t{d}\t\t{d}\n", .{ expected_status.decimal, actual_status.decimal });
                std.debug.print("b\t{d}\t\t{d}\n", .{ expected_status.b, actual_status.b });
                std.debug.print("overfl\t{d}\t\t{d}\n", .{ expected_status.overflow, actual_status.overflow });
                std.debug.print("neg\t{d}\t\t{d}\n", .{ expected_status.negative, actual_status.negative });
                return err;
            };
            expectMemoryState(expected.ram, bus.memory) catch |err| {
                std.debug.print("Unexpected memory state for test case #{d}: {s}\n", .{ index, testCase.name });
                std.debug.print("\tExpected\tActual\n", .{});
                for (expected.ram) |entry| {
                    const address, const value = entry;
                    const actual = bus.memory[address];
                    std.debug.print("{s}{X:04}\t{X:02}\t\t{X:02}\n", .{ if (actual != value) "*" else " ", address, value, actual });
                }
                return err;
            };
        }
    }
}
