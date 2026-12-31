const std = @import("std");

pub const StatusFlags = packed struct(u8) {
    carry: u1 = 0,
    zero: u1 = 0,
    interrupt_disable: u1 = 0,
    decimal: u1 = 0,
    /// Only exists in the copy that PHP and BRK push.
    b: u1 = 0,
    _pad: u1 = 1,
    overflow: u1 = 0,
    negative: u1 = 0,
};

const Flag = enum { carry, zero, interrupt_disable, decimal, overflow, negative };

/// The status register in a form that lets an instruction store the flags it changes without computing single bits and
/// without loading the other flags.
pub const Status = struct {
    /// 0 or 1.
    carry: u8 = 0,
    /// The zero flag is set while this is 0.
    zero_source: u8 = 1,
    /// Bit 7 is the negative flag.
    negative_source: u8 = 0,
    /// Bit 7 is the overflow flag.
    overflow_source: u8 = 0,
    /// 0 or 1.
    interrupt_disable: u8 = 0,
    /// 0 or 1.
    decimal: u8 = 0,

    pub fn pack(self: Status) StatusFlags {
        return .{
            .carry = @intFromBool(self.isSet(.carry)),
            .zero = @intFromBool(self.isSet(.zero)),
            .interrupt_disable = @intFromBool(self.isSet(.interrupt_disable)),
            .decimal = @intFromBool(self.isSet(.decimal)),
            .overflow = @intFromBool(self.isSet(.overflow)),
            .negative = @intFromBool(self.isSet(.negative)),
        };
    }

    pub fn unpack(flags: StatusFlags) Status {
        var self: Status = .{};
        inline for (comptime std.enums.values(Flag)) |flag| self.set(flag, @field(flags, @tagName(flag)));
        return self;
    }

    inline fn isSet(self: *const Status, comptime flag: Flag) bool {
        return switch (flag) {
            .zero => self.zero_source == 0,
            .negative => self.negative_source & 0x80 != 0,
            .overflow => self.overflow_source & 0x80 != 0,
            .carry, .interrupt_disable, .decimal => @field(self, @tagName(flag)) != 0,
        };
    }

    inline fn set(self: *Status, comptime flag: Flag, value: u1) void {
        switch (flag) {
            .zero => self.zero_source = ~value,
            .negative => self.negative_source = @as(u8, value) << 7,
            .overflow => self.overflow_source = @as(u8, value) << 7,
            .carry, .interrupt_disable, .decimal => @field(self, @tagName(flag)) = value,
        }
    }

    inline fn setZeroAndNegative(self: *Status, result: u8) void {
        self.zero_source = result;
        self.negative_source = result;
    }
};

pub const absolute_jmp_cycles = 3;
const interrupt_entry_cycles = 7;
pub const max_instruction_length = 3;

/// Stands in for a `bool` in memory that is read for every CPU instruction. Zig 0.17 truncates a loaded `bool` to
/// `i1`, which LLVM compiles to a redundant mask on Xtensa. The 32-bit tag needs no mask, and
/// `l32i` loads it with an immediate offset of up to 1020 bytes, which covers `Nes.batch_end_requested`.
pub const HotFlag = enum(u32) {
    clear,
    set,

    /// LLVM compiles `self != .clear` to faster Xtensa code than `self == .set` in the loop of `Nes.runCpuBatch`.
    pub inline fn isSet(self: HotFlag) bool {
        return self != .clear;
    }
};

/// Covers 32 bits, so that the check before every instruction needs no mask, for the same reason as `HotFlag`.
const InterruptRequests = packed struct(u32) {
    /// The APU and the mapper hold the shared IRQ line. The CPU sees an IRQ while any of them does.
    apu_irq: u1 = 0,
    mapper_irq: u1 = 0,
    /// Set by a rising edge of the NMI line and held until the CPU enters the NMI handler.
    nmi: u1 = 0,
    _pad: u29 = 0,

    inline fn any(self: InterruptRequests) bool {
        return @as(u32, @bitCast(self)) != 0;
    }
};

fn joinBytes(lo: u8, hi: u8) u16 {
    return @as(u16, hi) << 8 | lo;
}

/// Leaves out the bus reads whose value the hardware discards, and the write of the unmodified value that precedes the
/// result of a read-modify-write instruction. A game that relies on the side effect of such an access to a register, for
/// example the `$2007` read of an indexed access that crosses a page, does not run correctly.
///
/// `Bus` provides `read_u8`, `write_u8` and `instructionAt`.
pub fn Nes6502(comptime Bus: type) type {
    return struct {
        const Self = @This();
        const Register = enum { a, x, y, s };
        const AddressingMode = enum {
            implied,
            accumulator,
            immediate,
            relative,
            zero_page,
            zero_page_x,
            zero_page_y,
            absolute,
            absolute_x,
            absolute_y,
            indirect,
            indirect_x,
            indirect_y,

            fn instructionLength(comptime mode: AddressingMode) u8 {
                return switch (mode) {
                    .implied, .accumulator => 1,
                    .immediate, .relative, .zero_page, .zero_page_x, .zero_page_y, .indirect_x, .indirect_y => 2,
                    .absolute, .absolute_x, .absolute_y, .indirect => 3,
                };
            }
        };
        /// The bytes of the current instruction. An operand is only valid if the addressing mode has it.
        const Instruction = struct {
            bytes: [*]const u8,

            inline fn opCode(self: Instruction) u8 {
                return self.bytes[0];
            }
            inline fn operand_u8(self: Instruction) u8 {
                return self.bytes[1];
            }
            inline fn operand_u16(self: Instruction) u16 {
                return joinBytes(self.bytes[1], self.bytes[2]);
            }
        };
        /// The handlers are pointers because the Espressif Zig fork rejects function bodies in a table entry.
        const Operation = union(enum) {
            read: *const fn (self: *Self, value: u8) void,
            /// Returns the value that replaces the operand in memory or in the accumulator.
            modify: *const fn (self: *Self, value: u8) u8,
            store: Register,
            branch: struct { flag: Flag, taken_when: bool },
            jump: *const fn (self: *Self, instruction: Instruction) void,
            control: *const fn (self: *Self) void,
            nop,
            stop,
            not_supported,
        };
        /// The cycles exclude those of a crossed page and of a taken branch.
        const OpTableEntry = struct { Operation, AddressingMode, u8 };
        const EffectiveAddress = struct {
            address: u16,
            /// 1 if adding the index carried into the high byte, which costs a read one cycle.
            page_crossings: u32 = 0,
        };

        bus: *Bus,
        pc: u16 = 0,
        a: u8 = 0,
        x: u8 = 0,
        y: u8 = 0,
        s: u8 = 0xFD,
        status: Status = .{},

        nmi: u1 = 0,
        interrupt_requests: InterruptRequests = .{},
        /// The CPU is in a `JMP *` loop, which only an interrupt can leave.
        jumps_to_itself: HotFlag = .clear,

        /// Leaves out `jumps_to_itself`, which the next iteration of the loop sets again.
        pub fn transferState(self: *Self, stream: anytype) !void {
            var flags = self.status.pack();
            const requests = &self.interrupt_requests;
            var apu_irq = requests.apu_irq;
            var mapper_irq = requests.mapper_irq;
            var nmi_requested = requests.nmi;
            try stream.values(.{ &self.pc, &self.a, &self.x, &self.y, &self.s, &flags, &self.nmi, &apu_irq, &mapper_irq, &nmi_requested });
            self.status = .unpack(flags);
            requests.* = .{ .apu_irq = apu_irq, .mapper_irq = mapper_irq, .nmi = nmi_requested };
        }

        pub fn set_nmi(self: *Self, value: u1) void {
            if (self.nmi == 0 and value == 1) {
                self.interrupt_requests.nmi = 1;
            }
            self.nmi = value;
        }

        /// Whether every following instruction is the same absolute `JMP` until the next interrupt.
        pub inline fn isIdle(self: *const Self) bool {
            return self.jumps_to_itself.isSet() and !self.hasPendingInterrupt();
        }

        pub fn set_irq(self: *Self, comptime source: enum { apu_irq, mapper_irq }, value: u1) void {
            @field(self.interrupt_requests, @tagName(source)) = value;
        }

        inline fn hasPendingInterrupt(self: *const Self) bool {
            const requests = self.interrupt_requests;
            return requests.any() and (requests.nmi == 1 or !self.status.isSet(.interrupt_disable));
        }

        const stp: OpTableEntry = .{ .stop, .implied, 0 };
        const not_supported: OpTableEntry = .{ .not_supported, .implied, 0 };

        pub const op_table = [256]OpTableEntry{
            // 0x00
            .{ op_brk, .implied, 7 },
            .{ op_ora, .indirect_x, 6 },
            stp,
            not_supported,
            .{ op_nop, .zero_page, 3 },
            .{ op_ora, .zero_page, 3 },
            .{ op_asl, .zero_page, 5 },
            not_supported,
            .{ op_php, .implied, 3 },
            .{ op_ora, .immediate, 2 },
            .{ op_asl, .accumulator, 2 },
            not_supported,
            .{ op_nop, .absolute, 4 },
            .{ op_ora, .absolute, 4 },
            .{ op_asl, .absolute, 6 },
            not_supported,

            // 0x10
            .{ op_bpl, .relative, 2 },
            .{ op_ora, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_ora, .zero_page_x, 4 },
            .{ op_asl, .zero_page_x, 6 },
            not_supported,
            .{ op_clc, .implied, 2 },
            .{ op_ora, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_ora, .absolute_x, 4 },
            .{ op_asl, .absolute_x, 7 },
            not_supported,

            // 0x20
            .{ op_jsr, .absolute, 6 },
            .{ op_and, .indirect_x, 6 },
            stp,
            not_supported,
            .{ op_bit, .zero_page, 3 },
            .{ op_and, .zero_page, 3 },
            .{ op_rol, .zero_page, 5 },
            not_supported,
            .{ op_plp, .implied, 4 },
            .{ op_and, .immediate, 2 },
            .{ op_rol, .accumulator, 2 },
            not_supported,
            .{ op_bit, .absolute, 4 },
            .{ op_and, .absolute, 4 },
            .{ op_rol, .absolute, 6 },
            not_supported,

            // 0x30
            .{ op_bmi, .relative, 2 },
            .{ op_and, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_and, .zero_page_x, 4 },
            .{ op_rol, .zero_page_x, 6 },
            not_supported,
            .{ op_sec, .implied, 2 },
            .{ op_and, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_and, .absolute_x, 4 },
            .{ op_rol, .absolute_x, 7 },
            not_supported,

            // 0x40
            .{ op_rti, .implied, 6 },
            .{ op_eor, .indirect_x, 6 },
            stp,
            not_supported,
            .{ op_nop, .zero_page, 3 },
            .{ op_eor, .zero_page, 3 },
            .{ op_lsr, .zero_page, 5 },
            not_supported,
            .{ op_pha, .implied, 3 },
            .{ op_eor, .immediate, 2 },
            .{ op_lsr, .accumulator, 2 },
            not_supported,
            .{ op_jmp, .absolute, absolute_jmp_cycles },
            .{ op_eor, .absolute, 4 },
            .{ op_lsr, .absolute, 6 },
            not_supported,

            // 0x50
            .{ op_bvc, .relative, 2 },
            .{ op_eor, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_eor, .zero_page_x, 4 },
            .{ op_lsr, .zero_page_x, 6 },
            not_supported,
            .{ op_cli, .implied, 2 },
            .{ op_eor, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_eor, .absolute_x, 4 },
            .{ op_lsr, .absolute_x, 7 },
            not_supported,

            // 0x60
            .{ op_rts, .implied, 6 },
            .{ op_adc, .indirect_x, 6 },
            stp,
            not_supported,
            .{ op_nop, .zero_page, 3 },
            .{ op_adc, .zero_page, 3 },
            .{ op_ror, .zero_page, 5 },
            not_supported,
            .{ op_pla, .implied, 4 },
            .{ op_adc, .immediate, 2 },
            .{ op_ror, .accumulator, 2 },
            not_supported,
            .{ op_jmp_indirect, .indirect, 5 },
            .{ op_adc, .absolute, 4 },
            .{ op_ror, .absolute, 6 },
            not_supported,

            // 0x70
            .{ op_bvs, .relative, 2 },
            .{ op_adc, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_adc, .zero_page_x, 4 },
            .{ op_ror, .zero_page_x, 6 },
            not_supported,
            .{ op_sei, .implied, 2 },
            .{ op_adc, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_adc, .absolute_x, 4 },
            .{ op_ror, .absolute_x, 7 },
            not_supported,

            // 0x80
            .{ op_nop, .immediate, 2 },
            .{ op_sta, .indirect_x, 6 },
            .{ op_nop, .immediate, 2 },
            not_supported,
            .{ op_sty, .zero_page, 3 },
            .{ op_sta, .zero_page, 3 },
            .{ op_stx, .zero_page, 3 },
            not_supported,
            .{ op_dey, .implied, 2 },
            .{ op_nop, .immediate, 2 },
            .{ op_txa, .implied, 2 },
            not_supported,
            .{ op_sty, .absolute, 4 },
            .{ op_sta, .absolute, 4 },
            .{ op_stx, .absolute, 4 },
            not_supported,

            // 0x90
            .{ op_bcc, .relative, 2 },
            .{ op_sta, .indirect_y, 6 },
            stp,
            not_supported,
            .{ op_sty, .zero_page_x, 4 },
            .{ op_sta, .zero_page_x, 4 },
            .{ op_stx, .zero_page_y, 4 },
            not_supported,
            .{ op_tya, .implied, 2 },
            .{ op_sta, .absolute_y, 5 },
            .{ op_txs, .implied, 2 },
            not_supported,
            not_supported,
            .{ op_sta, .absolute_x, 5 },
            not_supported,
            not_supported,

            // 0xA0
            .{ op_ldy, .immediate, 2 },
            .{ op_lda, .indirect_x, 6 },
            .{ op_ldx, .immediate, 2 },
            not_supported,
            .{ op_ldy, .zero_page, 3 },
            .{ op_lda, .zero_page, 3 },
            .{ op_ldx, .zero_page, 3 },
            not_supported,
            .{ op_tay, .implied, 2 },
            .{ op_lda, .immediate, 2 },
            .{ op_tax, .implied, 2 },
            not_supported,
            .{ op_ldy, .absolute, 4 },
            .{ op_lda, .absolute, 4 },
            .{ op_ldx, .absolute, 4 },
            not_supported,

            // 0xB0
            .{ op_bcs, .relative, 2 },
            .{ op_lda, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_ldy, .zero_page_x, 4 },
            .{ op_lda, .zero_page_x, 4 },
            .{ op_ldx, .zero_page_y, 4 },
            not_supported,
            .{ op_clv, .implied, 2 },
            .{ op_lda, .absolute_y, 4 },
            .{ op_tsx, .implied, 2 },
            not_supported,
            .{ op_ldy, .absolute_x, 4 },
            .{ op_lda, .absolute_x, 4 },
            .{ op_ldx, .absolute_y, 4 },
            not_supported,

            // 0xC0
            .{ op_cpy, .immediate, 2 },
            .{ op_cmp, .indirect_x, 6 },
            .{ op_nop, .immediate, 2 },
            not_supported,
            .{ op_cpy, .zero_page, 3 },
            .{ op_cmp, .zero_page, 3 },
            .{ op_dec, .zero_page, 5 },
            not_supported,
            .{ op_iny, .implied, 2 },
            .{ op_cmp, .immediate, 2 },
            .{ op_dex, .implied, 2 },
            not_supported,
            .{ op_cpy, .absolute, 4 },
            .{ op_cmp, .absolute, 4 },
            .{ op_dec, .absolute, 6 },
            not_supported,

            // 0xD0
            .{ op_bne, .relative, 2 },
            .{ op_cmp, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_cmp, .zero_page_x, 4 },
            .{ op_dec, .zero_page_x, 6 },
            not_supported,
            .{ op_cld, .implied, 2 },
            .{ op_cmp, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_cmp, .absolute_x, 4 },
            .{ op_dec, .absolute_x, 7 },
            not_supported,

            // 0xE0
            .{ op_cpx, .immediate, 2 },
            .{ op_sbc, .indirect_x, 6 },
            .{ op_nop, .immediate, 2 },
            not_supported,
            .{ op_cpx, .zero_page, 3 },
            .{ op_sbc, .zero_page, 3 },
            .{ op_inc, .zero_page, 5 },
            not_supported,
            .{ op_inx, .implied, 2 },
            .{ op_sbc, .immediate, 2 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_cpx, .absolute, 4 },
            .{ op_sbc, .absolute, 4 },
            .{ op_inc, .absolute, 6 },
            not_supported,

            // 0xF0
            .{ op_beq, .relative, 2 },
            .{ op_sbc, .indirect_y, 5 },
            stp,
            not_supported,
            .{ op_nop, .zero_page_x, 4 },
            .{ op_sbc, .zero_page_x, 4 },
            .{ op_inc, .zero_page_x, 6 },
            not_supported,
            .{ op_sed, .implied, 2 },
            .{ op_sbc, .absolute_y, 4 },
            .{ op_nop, .implied, 2 },
            not_supported,
            .{ op_nop, .absolute_x, 4 },
            .{ op_sbc, .absolute_x, 4 },
            .{ op_inc, .absolute_x, 7 },
            not_supported,
        };

        inline fn write_u8(self: *Self, address: u16, value: u8) void {
            return self.bus.write_u8(address, value);
        }

        inline fn read_u8(self: *Self, address: u16) u8 {
            return self.bus.read_u8(address);
        }

        inline fn read_u16(self: *Self, address: u16) u16 {
            const lo = self.read_u8(address);
            const hi = self.read_u8(address +% 1);
            return joinBytes(lo, hi);
        }

        /// Executes one instruction or enters an interrupt handler, and returns the CPU cycles taken.
        pub inline fn execute_next_op(self: *Self) u32 {
            @setEvalBranchQuota(10_000);
            if (self.hasPendingInterrupt()) return self.enterInterrupt();
            const instruction_address = self.pc;
            const instruction: Instruction = .{ .bytes = self.bus.instructionAt(instruction_address) };
            switch (instruction.opCode()) {
                inline else => |op_code| {
                    const operation, const mode, const cycles = comptime op_table[op_code];
                    if (operation == .not_supported) panicNotSupported(op_code);
                    self.pc = instruction_address +% comptime mode.instructionLength();
                    return cycles + @call(.always_inline, execute, .{ self, operation, mode, instruction });
                },
            }
        }

        noinline fn panicNotSupported(op_code: u8) noreturn {
            std.debug.panic("Operation not supported: 0x{X:02}", .{op_code});
        }

        /// `pc` is the address of the next instruction. Returns the cycles taken in addition to those of `op_table`.
        fn execute(self: *Self, comptime operation: Operation, comptime mode: AddressingMode, instruction: Instruction) u32 {
            switch (operation) {
                .read => |apply| {
                    if (mode == .immediate) {
                        apply(self, instruction.operand_u8());
                        return 0;
                    }
                    const operand = self.effectiveAddress(mode, instruction);
                    apply(self, self.read_u8(operand.address));
                    return operand.page_crossings;
                },
                .modify => |apply| {
                    if (mode == .accumulator) {
                        self.a = apply(self, self.a);
                        return 0;
                    }
                    const address = self.effectiveAddress(mode, instruction).address;
                    self.write_u8(address, apply(self, self.read_u8(address)));
                    return 0;
                },
                .store => |register| {
                    self.write_u8(self.effectiveAddress(mode, instruction).address, @field(self, @tagName(register)));
                    return 0;
                },
                .branch => |condition| {
                    const offset: i8 = @bitCast(instruction.operand_u8());
                    if (self.status.isSet(condition.flag) != condition.taken_when) return 0;
                    const next_pc = self.pc;
                    self.pc = next_pc +% @as(u16, @bitCast(@as(i16, offset)));
                    return if (isSamePage(next_pc, self.pc)) 1 else 2;
                },
                .jump => |apply| {
                    apply(self, instruction);
                    return 0;
                },
                .control => |apply| {
                    apply(self);
                    return 0;
                },
                .nop => return if (mode == .absolute_x) self.effectiveAddress(mode, instruction).page_crossings else 0,
                .stop => @panic("CPU halt."),
                .not_supported => comptime unreachable,
            }
        }

        inline fn effectiveAddress(self: *Self, comptime mode: AddressingMode, instruction: Instruction) EffectiveAddress {
            return switch (mode) {
                .zero_page => .{ .address = instruction.operand_u8() },
                .zero_page_x => .{ .address = instruction.operand_u8() +% self.x },
                .zero_page_y => .{ .address = instruction.operand_u8() +% self.y },
                .absolute => .{ .address = instruction.operand_u16() },
                .absolute_x => indexed(instruction.operand_u16(), self.x),
                .absolute_y => indexed(instruction.operand_u16(), self.y),
                .indirect_x => .{ .address = self.read_zero_page_u16(instruction.operand_u8() +% self.x) },
                .indirect_y => indexed(self.read_zero_page_u16(instruction.operand_u8()), self.y),
                .implied, .accumulator, .immediate, .relative, .indirect => comptime unreachable,
            };
        }

        inline fn indexed(base: u16, index: u8) EffectiveAddress {
            return .{ .address = base +% index, .page_crossings = ((base & 0xFF) + index) >> 8 };
        }

        inline fn isSamePage(a: u16, b: u16) bool {
            return (a ^ b) & 0xFF00 == 0;
        }

        /// The high byte of a pointer at $FF is at $00.
        inline fn read_zero_page_u16(self: *Self, address: u8) u16 {
            const lo = self.read_u8(address);
            const hi = self.read_u8(address +% 1);
            return joinBytes(lo, hi);
        }

        /// An NMI has priority over an IRQ.
        noinline fn enterInterrupt(self: *Self) u32 {
            const vector: u16 = if (self.interrupt_requests.nmi == 1) 0xFFFA else 0xFFFE;
            self.interrupt_requests.nmi = 0;
            self.jumps_to_itself = .clear;
            self.push_u16(self.pc);
            self.push_u8(@bitCast(self.status.pack()));
            self.status.interrupt_disable = 1;
            self.pc = self.read_u16(vector);
            return interrupt_entry_cycles;
        }

        const op_nop: Operation = .nop;

        fn load(comptime register: Register) Operation {
            return .{ .read = struct {
                fn apply(self: *Self, value: u8) void {
                    @field(self, @tagName(register)) = value;
                    self.status.setZeroAndNegative(value);
                }
            }.apply };
        }
        const op_lda = load(.a);
        const op_ldx = load(.x);
        const op_ldy = load(.y);

        const op_sta: Operation = .{ .store = .a };
        const op_stx: Operation = .{ .store = .x };
        const op_sty: Operation = .{ .store = .y };

        fn addWithCarry(self: *Self, value: u8) void {
            const sum = @as(u16, self.a) + value + self.status.carry;
            const result: u8 = @truncate(sum);
            self.status.carry = @intCast(sum >> 8);
            self.status.overflow_source = (result ^ self.a) & (result ^ value);
            self.status.setZeroAndNegative(result);
            self.a = result;
        }
        fn subtractWithBorrow(self: *Self, value: u8) void {
            self.addWithCarry(~value);
        }
        const op_adc: Operation = .{ .read = addWithCarry };
        const op_sbc: Operation = .{ .read = subtractWithBorrow };

        /// `amount` wraps around, so 0xFF decrements.
        fn addToMemory(comptime amount: u8) Operation {
            return .{ .modify = struct {
                fn apply(self: *Self, value: u8) u8 {
                    const result = value +% amount;
                    self.status.setZeroAndNegative(result);
                    return result;
                }
            }.apply };
        }
        const op_inc = addToMemory(1);
        const op_dec = addToMemory(0xFF);

        /// `amount` wraps around, so 0xFF decrements.
        fn addToRegister(comptime register: Register, comptime amount: u8) Operation {
            return .{ .control = struct {
                fn apply(self: *Self) void {
                    const result = @field(self, @tagName(register)) +% amount;
                    @field(self, @tagName(register)) = result;
                    self.status.setZeroAndNegative(result);
                }
            }.apply };
        }
        const op_inx = addToRegister(.x, 1);
        const op_dex = addToRegister(.x, 0xFF);
        const op_iny = addToRegister(.y, 1);
        const op_dey = addToRegister(.y, 0xFF);

        fn bitwise(comptime operator: enum { @"and", @"or", xor }) Operation {
            return .{ .read = struct {
                fn apply(self: *Self, value: u8) void {
                    self.a = switch (operator) {
                        .@"and" => self.a & value,
                        .@"or" => self.a | value,
                        .xor => self.a ^ value,
                    };
                    self.status.setZeroAndNegative(self.a);
                }
            }.apply };
        }
        const op_and = bitwise(.@"and");
        const op_ora = bitwise(.@"or");
        const op_eor = bitwise(.xor);

        const op_bit: Operation = .{ .read = struct {
            fn apply(self: *Self, value: u8) void {
                self.status.zero_source = self.a & value;
                self.status.overflow_source = value << 1;
                self.status.negative_source = value;
            }
        }.apply };

        fn compare(comptime register: Register) Operation {
            return .{ .read = struct {
                fn apply(self: *Self, value: u8) void {
                    const register_value = @field(self, @tagName(register));
                    self.status.carry = @intFromBool(register_value >= value);
                    self.status.setZeroAndNegative(register_value -% value);
                }
            }.apply };
        }
        const op_cmp = compare(.a);
        const op_cpx = compare(.x);
        const op_cpy = compare(.y);

        fn shift(comptime direction: enum { left, right }, comptime shifted_in: enum { zero, carry }) Operation {
            return .{ .modify = struct {
                fn apply(self: *Self, value: u8) u8 {
                    const bit_in = if (shifted_in == .carry) self.status.carry else 0;
                    const result = switch (direction) {
                        .left => value << 1 | bit_in,
                        .right => value >> 1 | bit_in << 7,
                    };
                    self.status.carry = if (direction == .left) value >> 7 else value & 1;
                    self.status.setZeroAndNegative(result);
                    return result;
                }
            }.apply };
        }
        const op_asl = shift(.left, .zero);
        const op_lsr = shift(.right, .zero);
        const op_rol = shift(.left, .carry);
        const op_ror = shift(.right, .carry);

        const op_bcc: Operation = .{ .branch = .{ .flag = .carry, .taken_when = false } };
        const op_bcs: Operation = .{ .branch = .{ .flag = .carry, .taken_when = true } };
        const op_bne: Operation = .{ .branch = .{ .flag = .zero, .taken_when = false } };
        const op_beq: Operation = .{ .branch = .{ .flag = .zero, .taken_when = true } };
        const op_bpl: Operation = .{ .branch = .{ .flag = .negative, .taken_when = false } };
        const op_bmi: Operation = .{ .branch = .{ .flag = .negative, .taken_when = true } };
        const op_bvc: Operation = .{ .branch = .{ .flag = .overflow, .taken_when = false } };
        const op_bvs: Operation = .{ .branch = .{ .flag = .overflow, .taken_when = true } };

        const op_jmp: Operation = .{ .jump = struct {
            fn apply(self: *Self, instruction: Instruction) void {
                const instruction_address = self.pc -% AddressingMode.instructionLength(.absolute);
                self.pc = instruction.operand_u16();
                self.jumps_to_itself = if (self.pc == instruction_address) .set else .clear;
            }
        }.apply };

        /// The high byte of a pointer at $xxFF is at $xx00.
        const op_jmp_indirect: Operation = .{ .jump = struct {
            fn apply(self: *Self, instruction: Instruction) void {
                const pointer = instruction.operand_u16();
                const lo = self.read_u8(pointer);
                const hi = self.read_u8((pointer & 0xFF00) | @as(u8, @truncate(pointer +% 1)));
                self.pc = joinBytes(lo, hi);
            }
        }.apply };

        const op_jsr: Operation = .{
            .jump = struct {
                fn apply(self: *Self, instruction: Instruction) void {
                    const lo = instruction.operand_u8();
                    self.push_u16(self.pc -% 1);
                    // The pushes come first, because they overwrite the high byte when the code runs in the stack.
                    const hi = instruction.bytes[2];
                    self.pc = joinBytes(lo, hi);
                }
            }.apply,
        };

        const op_rts: Operation = .{ .control = struct {
            fn apply(self: *Self) void {
                self.pc = self.pull_u16() +% 1;
            }
        }.apply };

        const op_rti: Operation = .{ .control = struct {
            fn apply(self: *Self) void {
                self.pullStatus();
                self.pc = self.pull_u16();
            }
        }.apply };

        const op_brk: Operation = .{ .control = struct {
            fn apply(self: *Self) void {
                self.push_u16(self.pc +% 1);
                self.pushStatusFromInstruction();
                self.pc = self.read_u16(0xFFFE);
                self.status.interrupt_disable = 1;
            }
        }.apply };

        const op_pha: Operation = .{ .control = struct {
            fn apply(self: *Self) void {
                self.push_u8(self.a);
            }
        }.apply };

        const op_pla: Operation = .{ .control = struct {
            fn apply(self: *Self) void {
                self.a = self.pull_u8();
                self.status.setZeroAndNegative(self.a);
            }
        }.apply };

        const op_php: Operation = .{ .control = pushStatusFromInstruction };
        const op_plp: Operation = .{ .control = pullStatus };

        fn setFlag(comptime flag: Flag, comptime value: u1) Operation {
            return .{ .control = struct {
                fn apply(self: *Self) void {
                    self.status.set(flag, value);
                }
            }.apply };
        }
        const op_clc = setFlag(.carry, 0);
        const op_sec = setFlag(.carry, 1);
        const op_cli = setFlag(.interrupt_disable, 0);
        const op_sei = setFlag(.interrupt_disable, 1);
        const op_cld = setFlag(.decimal, 0);
        const op_sed = setFlag(.decimal, 1);
        const op_clv = setFlag(.overflow, 0);

        fn transfer(comptime from: Register, comptime to: Register) Operation {
            return .{ .control = struct {
                fn apply(self: *Self) void {
                    const value = @field(self, @tagName(from));
                    @field(self, @tagName(to)) = value;
                    if (to != .s) self.status.setZeroAndNegative(value);
                }
            }.apply };
        }
        const op_tax = transfer(.a, .x);
        const op_tay = transfer(.a, .y);
        const op_tsx = transfer(.s, .x);
        const op_txs = transfer(.x, .s);
        const op_txa = transfer(.x, .a);
        const op_tya = transfer(.y, .a);

        fn pushStatusFromInstruction(self: *Self) void {
            var flags = self.status.pack();
            flags.b = 1;
            self.push_u8(@bitCast(flags));
        }

        fn pullStatus(self: *Self) void {
            self.status = .unpack(@bitCast(self.pull_u8()));
        }

        inline fn push_u8(self: *Self, value: u8) void {
            self.write_u8(stackAddress(self.s), value);
            self.s -%= 1;
        }
        inline fn push_u16(self: *Self, value: u16) void {
            self.push_u8(@truncate(value >> 8));
            self.push_u8(@truncate(value));
        }
        inline fn pull_u8(self: *Self) u8 {
            self.s +%= 1;
            return self.read_u8(stackAddress(self.s));
        }
        inline fn pull_u16(self: *Self) u16 {
            const lo = self.pull_u8();
            const hi = self.pull_u8();
            return joinBytes(lo, hi);
        }
        inline fn stackAddress(s: u8) u16 {
            return 0x0100 | @as(u16, s);
        }
    };
}
