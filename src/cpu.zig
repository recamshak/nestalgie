const std = @import("std");
const builtin = @import("builtin");

pub const StatusFlags = packed struct(u8) {
    carry: u1 = 0,
    zero: u1 = 0,
    interrupt_disable: u1 = 0,
    decimal: u1 = 0,
    b: u1 = 0,
    _pad: u1 = 1,
    overflow: u1 = 0,
    negative: u1 = 0,
};

pub const absolute_jmp_cycles = 3;

/// Stands in for a `bool` in memory that is read for every CPU instruction. Zig 0.17 truncates a loaded `bool` to
/// `i1`, which LLVM compiles to a redundant mask on Xtensa. The 32-bit tag needs no mask, and
/// `l32i` loads it with an immediate offset of up to 1020 bytes, which covers `Nes.oam_dma_pending`.
pub const HotFlag = enum(u32) {
    clear,
    set,

    /// LLVM compiles `self != .clear` to faster Xtensa code than `self == .set` in the loop of `Nes.runCpuUntil`.
    pub inline fn isSet(self: HotFlag) bool {
        return self != .clear;
    }
};

/// Covers a whole byte, so that the check before every instruction needs no mask, for the same reason as `HotFlag`.
const InterruptRequests = packed struct(u8) {
    /// The APU and the mapper hold the shared IRQ line. The CPU sees an IRQ while any of them does.
    apu_irq: u1 = 0,
    mapper_irq: u1 = 0,
    /// Set by a rising edge of the NMI line and held until the CPU enters the NMI handler.
    /// It has the bit position of `StatusFlags.interrupt_disable`, so that `hasPendingInterrupt` tests both with the
    /// same mask register on Xtensa.
    nmi: u1 = 0,
    _pad: u5 = 0,

    inline fn any(self: InterruptRequests) bool {
        return @as(u8, @bitCast(self)) != 0;
    }
};

pub fn Nes6502(comptime Bus: type) type {
    return struct {
        const Self = @This();
        const OpFn = fn (self: *Self, comptime op_code: u8) u8;
        const Operation = struct {
            *const OpFn,
            ?*const fn (self: *Self) Operand,
            u8,
        };
        const Operand = struct {
            value: u8,
            address: ?u16 = null,
            page_crossed: bool = false,
        };

        bus: *Bus,
        pc: u16 = 0,
        a: u8 = 0,
        x: u8 = 0,
        y: u8 = 0,
        s: u8 = 0xFD,
        status: StatusFlags = StatusFlags{},

        nmi: u1 = 0,
        interrupt_requests: InterruptRequests = .{},
        /// The CPU is in a `JMP *` loop, which only an interrupt can leave.
        jumps_to_itself: HotFlag = .clear,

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
            return requests.any() and (requests.nmi == 1 or self.status.interrupt_disable == 0);
        }

        pub const stp = Operation{ op_stp, null, 0 };
        pub const not_supported = Operation{ op_not_supported, null, 0 };

        pub const op_table: [256]Operation = [_]Operation{
            // 0x00
            Operation{ op_brk, null, 7 },
            Operation{ op_ora, @"(indirect,x) mode", 6 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page mode", 3 },
            Operation{ op_ora, @"zero page mode", 3 },
            Operation{ op_asl, @"zero page mode", 5 },
            not_supported,
            Operation{ op_php, null, 3 },
            Operation{ op_ora, @"#immediate mode", 2 },
            Operation{ op_asl, @"accumulator mode", 2 },
            not_supported,
            Operation{ op_nop, @"absolute mode", 4 },
            Operation{ op_ora, @"absolute mode", 4 },
            Operation{ op_asl, @"absolute mode", 6 },
            not_supported,

            // 0x10
            Operation{ op_bpl, null, 0 },
            Operation{ op_ora, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_ora, @"zero page,x mode", 4 },
            Operation{ op_asl, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_clc, null, 2 },
            Operation{ op_ora, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_ora, @"absolute,x mode", 4 },
            Operation{ op_asl, @"absolute,x mode", 7 },
            not_supported,

            // 0x20
            Operation{ op_jsr, @"absolute mode", 6 },
            Operation{ op_and, @"(indirect,x) mode", 6 },
            stp,
            not_supported,
            Operation{ op_bit, @"zero page mode", 3 },
            Operation{ op_and, @"zero page mode", 3 },
            Operation{ op_rol, @"zero page mode", 5 },
            not_supported,
            Operation{ op_plp, null, 4 },
            Operation{ op_and, @"#immediate mode", 2 },
            Operation{ op_rol, @"accumulator mode", 2 },
            not_supported,
            Operation{ op_bit, @"absolute mode", 4 },
            Operation{ op_and, @"absolute mode", 4 },
            Operation{ op_rol, @"absolute mode", 6 },
            not_supported,

            // 0x30
            Operation{ op_bmi, null, 0 },
            Operation{ op_and, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_and, @"zero page,x mode", 4 },
            Operation{ op_rol, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_sec, null, 2 },
            Operation{ op_and, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_and, @"absolute,x mode", 4 },
            Operation{ op_rol, @"absolute,x mode", 7 },
            not_supported,

            // 0x40
            Operation{ op_rti, null, 6 },
            Operation{ op_eor, @"(indirect,x) mode", 6 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page mode", 3 },
            Operation{ op_eor, @"zero page mode", 3 },
            Operation{ op_lsr, @"zero page mode", 5 },
            not_supported,
            Operation{ op_pha, null, 3 },
            Operation{ op_eor, @"#immediate mode", 2 },
            Operation{ op_lsr, @"accumulator mode", 2 },
            not_supported,
            Operation{ op_jmp, null, absolute_jmp_cycles },
            Operation{ op_eor, @"absolute mode", 4 },
            Operation{ op_lsr, @"absolute mode", 6 },
            not_supported,

            // 0x50
            Operation{ op_bvc, null, 0 },
            Operation{ op_eor, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_eor, @"zero page,x mode", 4 },
            Operation{ op_lsr, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_cli, null, 2 },
            Operation{ op_eor, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_eor, @"absolute,x mode", 4 },
            Operation{ op_lsr, @"absolute,x mode", 7 },
            not_supported,

            // 0x60
            Operation{ op_rts, null, 6 },
            Operation{ op_adc, @"(indirect,x) mode", 6 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page mode", 3 },
            Operation{ op_adc, @"zero page mode", 3 },
            Operation{ op_ror, @"zero page mode", 5 },
            not_supported,
            Operation{ op_pla, null, 4 },
            Operation{ op_adc, @"#immediate mode", 2 },
            Operation{ op_ror, @"accumulator mode", 2 },
            not_supported,
            Operation{ op_jmp_indirect, null, 5 },
            Operation{ op_adc, @"absolute mode", 4 },
            Operation{ op_ror, @"absolute mode", 6 },
            not_supported,

            // 0x70
            Operation{ op_bvs, null, 0 },
            Operation{ op_adc, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_adc, @"zero page,x mode", 4 },
            Operation{ op_ror, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_sei, null, 2 },
            Operation{ op_adc, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_adc, @"absolute,x mode", 4 },
            Operation{ op_ror, @"absolute,x mode", 7 },
            not_supported,

            // 0x80
            Operation{ op_nop, @"#immediate mode", 2 },
            Operation{ op_sta, @"(indirect,x) mode: write", 6 },
            Operation{ op_nop, @"#immediate mode", 2 },
            not_supported,
            Operation{ op_sty, @"zero page mode: write", 3 },
            Operation{ op_sta, @"zero page mode: write", 3 },
            Operation{ op_stx, @"zero page mode: write", 3 },
            not_supported,
            Operation{ op_dey, null, 2 },
            Operation{ op_nop, @"#immediate mode", 2 },
            Operation{ op_txa, null, 2 },
            not_supported,
            Operation{ op_sty, @"absolute mode: write", 4 },
            Operation{ op_sta, @"absolute mode: write", 4 },
            Operation{ op_stx, @"absolute mode: write", 4 },
            not_supported,

            // 0x90
            Operation{ op_bcc, null, 0 },
            Operation{ op_sta, @"(indirect),y mode: write", 6 },
            stp,
            not_supported,
            Operation{ op_sty, @"zero page,x mode: write", 4 },
            Operation{ op_sta, @"zero page,x mode: write", 4 },
            Operation{ op_stx, @"zero page,y mode: write", 4 },
            not_supported,
            Operation{ op_tya, null, 2 },
            Operation{ op_sta, @"absolute,y mode: write", 5 },
            Operation{ op_txs, null, 2 },
            not_supported,
            not_supported,
            Operation{ op_sta, @"absolute,x mode: write", 5 },
            not_supported,
            not_supported,

            // 0xA0
            Operation{ op_ldy, @"#immediate mode", 2 },
            Operation{ op_lda, @"(indirect,x) mode", 6 },
            Operation{ op_ldx, @"#immediate mode", 2 },
            not_supported,
            Operation{ op_ldy, @"zero page mode", 3 },
            Operation{ op_lda, @"zero page mode", 3 },
            Operation{ op_ldx, @"zero page mode", 3 },
            not_supported,
            Operation{ op_tay, null, 2 },
            Operation{ op_lda, @"#immediate mode", 2 },
            Operation{ op_tax, null, 2 },
            not_supported,
            Operation{ op_ldy, @"absolute mode", 4 },
            Operation{ op_lda, @"absolute mode", 4 },
            Operation{ op_ldx, @"absolute mode", 4 },
            not_supported,

            // 0xB0
            Operation{ op_bcs, null, 0 },
            Operation{ op_lda, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_ldy, @"zero page,x mode", 4 },
            Operation{ op_lda, @"zero page,x mode", 4 },
            Operation{ op_ldx, @"zero page,y mode", 4 },
            not_supported,
            Operation{ op_clv, null, 2 },
            Operation{ op_lda, @"absolute,y mode", 4 },
            Operation{ op_tsx, null, 2 },
            not_supported,
            Operation{ op_ldy, @"absolute,x mode", 4 },
            Operation{ op_lda, @"absolute,x mode", 4 },
            Operation{ op_ldx, @"absolute,y mode", 4 },
            not_supported,

            // 0xC0
            Operation{ op_cpy, @"#immediate mode", 2 },
            Operation{ op_cmp, @"(indirect,x) mode", 6 },
            Operation{ op_nop, @"#immediate mode", 2 },
            not_supported,
            Operation{ op_cpy, @"zero page mode", 3 },
            Operation{ op_cmp, @"zero page mode", 3 },
            Operation{ op_dec, @"zero page mode", 5 },
            not_supported,
            Operation{ op_iny, null, 2 },
            Operation{ op_cmp, @"#immediate mode", 2 },
            Operation{ op_dex, null, 2 },
            not_supported,
            Operation{ op_cpy, @"absolute mode", 4 },
            Operation{ op_cmp, @"absolute mode", 4 },
            Operation{ op_dec, @"absolute mode", 6 },
            not_supported,

            // 0xD0
            Operation{ op_bne, null, 0 },
            Operation{ op_cmp, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_cmp, @"zero page,x mode", 4 },
            Operation{ op_dec, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_cld, null, 2 },
            Operation{ op_cmp, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_cmp, @"absolute,x mode", 4 },
            Operation{ op_dec, @"absolute,x mode", 7 },
            not_supported,

            // 0xE0
            Operation{ op_cpx, @"#immediate mode", 2 },
            Operation{ op_sbc, @"(indirect,x) mode", 6 },
            Operation{ op_nop, @"#immediate mode", 2 },
            not_supported,
            Operation{ op_cpx, @"zero page mode", 3 },
            Operation{ op_sbc, @"zero page mode", 3 },
            Operation{ op_inc, @"zero page mode", 5 },
            not_supported,
            Operation{ op_inx, null, 2 },
            Operation{ op_sbc, @"#immediate mode", 2 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_cpx, @"absolute mode", 4 },
            Operation{ op_sbc, @"absolute mode", 4 },
            Operation{ op_inc, @"absolute mode", 6 },
            not_supported,

            // 0xF0
            Operation{ op_beq, null, 0 },
            Operation{ op_sbc, @"(indirect),y mode", 5 },
            stp,
            not_supported,
            Operation{ op_nop, @"zero page,x mode", 4 },
            Operation{ op_sbc, @"zero page,x mode", 4 },
            Operation{ op_inc, @"zero page,x mode", 6 },
            not_supported,
            Operation{ op_sed, null, 2 },
            Operation{ op_sbc, @"absolute,y mode", 4 },
            Operation{ op_nop, null, 2 },
            not_supported,
            Operation{ op_nop, @"absolute,x mode", 4 },
            Operation{ op_sbc, @"absolute,x mode", 4 },
            Operation{ op_inc, @"absolute,x mode", 7 },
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
            return (@as(u16, hi) << 8) | lo;
        }

        inline fn dummy_read_at_pc(self: *Self) void {
            _ = self.bus.readCode(self.pc);
        }

        inline fn read_next_u8(self: *Self) u8 {
            defer self.pc +%= 1;
            return self.bus.readCode(self.pc);
        }

        inline fn read_next_u16(self: *Self) u16 {
            const lo = self.read_next_u8();
            const hi = self.read_next_u8();
            return (@as(u16, hi) << 8) | lo;
        }

        pub fn execute_next_op(self: *Self) u8 {
            if (self.hasPendingInterrupt()) return self.enterInterrupt();
            const op_code = self.read_next_u8();
            //std.log.debug("execute op {X:02} @{X:04}", .{ op_code, self.pc -% 1 });
            switch (op_code) {
                inline else => |code| return @call(.always_inline, op_table[code].@"0", .{ self, code }),
            }
        }

        /// An NMI has priority over an IRQ.
        noinline fn enterInterrupt(self: *Self) u8 {
            const vector: u16, const cycle_count: u8 = if (self.interrupt_requests.nmi == 1) .{ 0xFFFA, 5 } else .{ 0xFFFE, 7 };
            self.interrupt_requests.nmi = 0;
            self.jumps_to_itself = .clear;
            self.push_u16(self.pc);
            self.push_u8(@bitCast(self.status));
            self.status.b = 0;
            self.status.interrupt_disable = 1;
            self.pc = self.read_u16(vector);
            return cycle_count;
        }

        fn op_nop(self: *Self, comptime op_code: u8) u8 {
            if (comptime op_table[op_code].@"1" != null) {
                const operand = self.fetch_operand(op_code);
                return cycles(op_code) + @as(u1, @bitCast(operand.page_crossed));
            } else {
                self.dummy_read_at_pc();
                return cycles(op_code);
            }
        }

        fn op_not_supported(_: *Self, comptime op_code: u8) u8 {
            @panic(std.fmt.comptimePrint("Operation not supported: 0x{X:02}", .{op_code}));
        }

        fn op_stp(_: *Self, comptime _: u8) u8 {
            @panic("CPU halt.");
        }

        fn load(comptime register: []const u8) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const operand = self.fetch_operand(op_code);
                    @field(self, register) = operand.value;
                    self.status.zero = @bitCast(@field(self, register) == 0);
                    self.status.negative = @bitCast(@field(self, register) & 0x80 != 0);
                    return cycles(op_code) + @as(u1, @bitCast(operand.page_crossed));
                }
            }.op;
        }
        const op_lda = load("a");
        const op_ldx = load("x");
        const op_ldy = load("y");

        fn store(comptime register: []const u8) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const operand = self.fetch_operand(op_code);
                    self.write_u8(operand.address.?, @field(self, register));
                    return cycles(op_code);
                }
            }.op;
        }
        const op_sta = store("a");
        const op_stx = store("x");
        const op_sty = store("y");

        fn add_with_carry(comptime invert: bool) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const operand = self.fetch_operand(op_code);
                    const value = if (invert) ~operand.value else operand.value;
                    var result, const carry1 = @addWithOverflow(self.a, value);
                    result, const carry2 = @addWithOverflow(result, self.status.carry);

                    self.status.carry = carry1 | carry2;
                    self.status.zero = @bitCast(result == 0);
                    self.status.overflow = @bitCast((result ^ self.a) & (result ^ value) & 0x80 != 0);
                    self.status.negative = @bitCast(result & 0x80 != 0);
                    self.a = result;

                    return cycles(op_code) + @as(u1, @bitCast(operand.page_crossed));
                }
            }.op;
        }
        const op_adc = add_with_carry(false);
        const op_sbc = add_with_carry(true);

        fn increment_memory(comptime amount: i3) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const operand = self.fetch_operand(op_code);
                    const result = if (amount >= 0) operand.value +% amount else operand.value -% (-amount);
                    self.write_u8(operand.address.?, operand.value);
                    self.write_u8(operand.address.?, result);
                    self.status.zero = @bitCast(result == 0);
                    self.status.negative = @bitCast(result & 0x80 != 0);
                    return cycles(op_code);
                }
            }.op;
        }
        fn increment_register(comptime register: []const u8, comptime amount: i3) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    self.dummy_read_at_pc();
                    const result = if (amount >= 0) @field(self, register) +% amount else @field(self, register) -% (-amount);
                    @field(self, register) = result;
                    self.status.zero = @bitCast(result == 0);
                    self.status.negative = @bitCast(result & 0x80 != 0);
                    return cycles(op_code);
                }
            }.op;
        }
        const op_inc = increment_memory(1);
        const op_dec = increment_memory(-1);
        const op_inx = increment_register("x", 1);
        const op_dex = increment_register("x", -1);
        const op_iny = increment_register("y", 1);
        const op_dey = increment_register("y", -1);

        const BitwiseOp = enum { And, Or, Xor };
        fn bitwise_op(comptime operation: BitwiseOp) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const operand = self.fetch_operand(op_code);
                    const result = switch (operation) {
                        .And => self.a & operand.value,
                        .Or => self.a | operand.value,
                        .Xor => self.a ^ operand.value,
                    };
                    self.status.zero = @bitCast(result == 0);
                    self.status.negative = @bitCast(result & 0x80 != 0);
                    self.a = result;
                    return cycles(op_code) + @as(u1, @bitCast(operand.page_crossed));
                }
            }.op;
        }
        const op_and = bitwise_op(.And);
        const op_ora = bitwise_op(.Or);
        const op_eor = bitwise_op(.Xor);

        fn op_bit(self: *Self, comptime op_code: u8) u8 {
            const operand = self.fetch_operand(op_code).value;
            const result = self.a & operand;
            self.status.zero = @bitCast(result == 0);
            self.status.overflow = @bitCast(operand & 0x40 != 0);
            self.status.negative = @bitCast(operand & 0x80 != 0);

            return cycles(op_code);
        }

        fn op_asl(self: *Self, comptime op_code: u8) u8 {
            const operand = self.fetch_operand(op_code);
            const result, const carry = @shlWithOverflow(operand.value, 1);
            if (operand.address) |address| {
                self.write_u8(address, operand.value);
                self.write_u8(address, result);
            } else {
                self.a = result;
            }
            self.status.zero = @bitCast(result == 0);
            self.status.carry = carry;
            self.status.negative = @bitCast(result & 0x80 != 0);
            return cycles(op_code);
        }

        fn branch(comptime flag: []const u8, comptime condition: u1) OpFn {
            return struct {
                fn op(self: *Self, comptime _: u8) u8 {
                    const offset = @as(i8, @bitCast(self.read_next_u8()));
                    if (@field(self.status, flag) != condition) return 2;

                    const new_pc: u16 = @bitCast(@as(i16, @bitCast(self.pc)) +% offset);
                    const page_crossed = self.pc ^ new_pc & 0xff00 != 0;
                    if (builtin.is_test) {
                        self.dummy_read_at_pc();
                        if (page_crossed) {
                            const new_pc_without_carry: u16 = (self.pc & 0xff00) | (new_pc & 0x00ff);
                            _ = self.read_u8(new_pc_without_carry);
                        }
                    }
                    self.pc = new_pc;
                    return @as(u8, 3) + @as(u1, @bitCast(page_crossed));
                }
            }.op;
        }
        const op_bcc = branch("carry", 0);
        const op_bcs = branch("carry", 1);
        const op_beq = branch("zero", 1);
        const op_bne = branch("zero", 0);
        const op_bpl = branch("negative", 0);
        const op_bmi = branch("negative", 1);
        const op_bvc = branch("overflow", 0);
        const op_bvs = branch("overflow", 1);

        fn compare(comptime register: []const u8) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    const value = @field(self, register);
                    const operand = self.fetch_operand(op_code);
                    self.status.carry = @bitCast(value >= operand.value);
                    self.status.zero = @bitCast(value == operand.value);
                    self.status.negative = @bitCast((value -% operand.value) & 0x80 != 0);
                    return cycles(op_code) + @as(u1, @bitCast(operand.page_crossed));
                }
            }.op;
        }
        const op_cmp = compare("a");
        const op_cpx = compare("x");
        const op_cpy = compare("y");

        fn op_jmp(self: *Self, comptime op_code: u8) u8 {
            const instruction_address = self.pc -% 1;
            const address = self.read_next_u16();
            self.jumps_to_itself = if (address == instruction_address) .set else .clear;
            self.pc = address;
            return cycles(op_code);
        }

        fn op_jmp_indirect(self: *Self, comptime op_code: u8) u8 {
            const ptr = self.read_next_u16();
            if (ptr & 0x00ff == 0x00ff) {
                self.pc = @as(u16, self.read_u8(ptr)) | (@as(u16, self.read_u8(ptr & 0xff00)) << 8);
            } else {
                self.pc = self.read_u16(ptr);
            }
            return cycles(op_code);
        }

        fn op_jsr(self: *Self, comptime op_code: u8) u8 {
            const address_lo = @as(u16, self.read_next_u8());
            _ = self.read_stack_u8();
            self.push_u16(self.pc);
            const address_hi = @as(u16, self.read_next_u8());
            self.pc = (address_hi << 8) | address_lo;
            return cycles(op_code);
        }
        fn op_rts(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            _ = self.read_u8(0x0100 +% @as(u16, self.s));
            self.pc = self.pull_u16() +% 1;
            _ = self.read_u8(self.pc -% 1);
            return cycles(op_code);
        }
        fn op_rti(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            self.status = @bitCast((@as(u8, @bitCast(self.status)) & 0x30) | (self.pull_u8() & 0xcf));
            self.pc = self.pull_u16();
            return cycles(op_code);
        }
        fn op_brk(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            self.push_u16(self.pc +% 1);
            self.push_u8(@as(u8, @bitCast(self.status)) | 0x30);
            self.pc = self.read_u16(0xfffe);
            self.status.interrupt_disable = 1;
            return cycles(op_code);
        }

        fn op_lsr(self: *Self, comptime op_code: u8) u8 {
            const operand = self.fetch_operand(op_code);
            const result = operand.value >> 1;
            if (operand.address) |address| {
                self.write_u8(address, operand.value);
                self.write_u8(address, result);
            } else {
                self.a = result;
            }

            self.status.carry = @bitCast(operand.value & 0x01 != 0);
            self.status.zero = @bitCast(result == 0);
            self.status.negative = 0;
            return cycles(op_code);
        }

        fn op_pha(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            self.push_u8(self.a);
            return cycles(op_code);
        }
        fn op_php(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            self.push_u8(@as(u8, @bitCast(self.status)) | 0x30);
            return cycles(op_code);
        }
        fn op_pla(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            self.a = self.pull_u8();
            self.status.zero = @bitCast(self.a == 0);
            self.status.negative = @bitCast(self.a & 0x80 != 0);
            return cycles(op_code);
        }
        fn op_plp(self: *Self, comptime op_code: u8) u8 {
            self.dummy_read_at_pc();
            const b = self.status.b;
            self.status = @bitCast(self.pull_u8() | 0x20);
            self.status.b = b;
            return cycles(op_code);
        }
        fn op_rol(self: *Self, comptime op_code: u8) u8 {
            const operand = self.fetch_operand(op_code);
            const result = operand.value << 1 | @as(u8, self.status.carry);
            if (operand.address) |address| {
                self.write_u8(address, operand.value);
                self.write_u8(address, result);
            } else {
                self.a = result;
            }
            self.status.carry = @bitCast(operand.value & 0x80 != 0);
            self.status.zero = @bitCast(result == 0);
            self.status.negative = @bitCast(result & 0x80 != 0);
            return cycles(op_code);
        }
        fn op_ror(self: *Self, comptime op_code: u8) u8 {
            const operand = self.fetch_operand(op_code);
            const result = operand.value >> 1 | (@as(u8, self.status.carry) << 7);
            if (operand.address) |address| {
                self.write_u8(address, operand.value);
                self.write_u8(address, result);
            } else {
                self.a = result;
            }
            self.status.carry = @bitCast(operand.value & 0x01 != 0);
            self.status.zero = @bitCast(result == 0);
            self.status.negative = @bitCast(result & 0x80 != 0);
            return cycles(op_code);
        }
        fn set_flag(comptime flag_name: []const u8, comptime value: u1) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    self.dummy_read_at_pc();
                    @field(self.status, flag_name) = value;
                    return cycles(op_code);
                }
            }.op;
        }
        const op_clc = set_flag("carry", 0);
        const op_sec = set_flag("carry", 1);
        const op_cli = set_flag("interrupt_disable", 0);
        const op_sei = set_flag("interrupt_disable", 1);
        const op_cld = set_flag("decimal", 0);
        const op_sed = set_flag("decimal", 1);
        const op_clv = set_flag("overflow", 0);

        fn transfer(comptime register_from: []const u8, comptime register_to: []const u8, comptime update_status: bool) OpFn {
            return struct {
                fn op(self: *Self, comptime op_code: u8) u8 {
                    self.dummy_read_at_pc();
                    @field(self, register_to) = @field(self, register_from);
                    if (update_status) {
                        self.status.zero = @bitCast(@field(self, register_to) == 0);
                        self.status.negative = @bitCast(@field(self, register_to) & 0x80 != 0);
                    }
                    return cycles(op_code);
                }
            }.op;
        }
        const op_tax = transfer("a", "x", true);
        const op_tay = transfer("a", "y", true);
        const op_tsx = transfer("s", "x", true);
        const op_txs = transfer("x", "s", false);
        const op_txa = transfer("x", "a", true);
        const op_tya = transfer("y", "a", true);

        inline fn push_u8(self: *Self, value: u8) void {
            self.write_u8(0x0100 +% @as(u16, self.s), value);
            self.s -%= 1;
        }
        inline fn push_u16(self: *Self, value: u16) void {
            self.push_u8(@truncate(value >> 8));
            self.push_u8(@truncate(value & 0x00ff));
        }
        inline fn pull_u8(self: *Self) u8 {
            _ = self.read_u8(0x0100 +% @as(u16, self.s));
            self.s +%= 1;
            return self.read_u8(0x0100 +% @as(u16, self.s));
        }
        inline fn pull_u16(self: *Self) u16 {
            self.s +%= 1;
            const lo = @as(u16, self.read_u8(0x0100 +% @as(u16, self.s)));
            self.s +%= 1;
            const hi = @as(u16, self.read_u8(0x0100 +% @as(u16, self.s)));
            return hi << 8 | lo;
        }
        inline fn read_stack_u8(self: *Self) u8 {
            return self.read_u8(0x0100 +% @as(u16, self.s));
        }

        inline fn fetch_operand(self: *Self, comptime op_code: u8) Operand {
            return @call(.always_inline, op_table[op_code].@"1".?, .{self});
        }
        inline fn cycles(comptime op_code: u8) u8 {
            return op_table[op_code].@"2";
        }

        // TODO: clean this mess
        fn @"accumulator mode"(self: *Self) Operand {
            self.dummy_read_at_pc();
            return .{ .value = self.a };
        }
        fn @"#immediate mode"(self: *Self) Operand {
            return .{ .value = self.read_next_u8() };
        }
        fn @"zero page mode"(self: *Self) Operand {
            const address = self.read_next_u8();
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = false };
        }
        fn @"zero page mode: write"(self: *Self) Operand {
            const address = self.read_next_u8();
            return .{ .address = address, .value = 0, .page_crossed = false };
        }
        fn @"zero page,x mode"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const address = index +% self.x;
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = false };
        }
        fn @"zero page,x mode: write"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const address = index +% self.x;
            return .{ .address = address, .value = 0, .page_crossed = false };
        }
        fn @"zero page,y mode"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const address = index +% self.y;
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = false };
        }
        fn @"zero page,y mode: write"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const address = index +% self.y;
            return .{ .address = address, .value = 0, .page_crossed = false };
        }
        fn @"absolute mode"(self: *Self) Operand {
            const address = self.read_next_u16();
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = false };
        }
        fn @"absolute mode: write"(self: *Self) Operand {
            const address = self.read_next_u16();
            return .{ .address = address, .value = 0, .page_crossed = false };
        }
        fn @"absolute,x mode"(self: *Self) Operand {
            const lo = @as(u16, self.read_next_u8());
            const hi = @as(u16, self.read_next_u8()) << 8;
            const address = (hi | lo) +% self.x;
            const address_without_carry = hi | (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            }
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = page_crossed };
        }
        fn @"absolute,x mode: write"(self: *Self) Operand {
            const lo = @as(u16, self.read_next_u8());
            const hi = @as(u16, self.read_next_u8()) << 8;
            const address = (hi | lo) +% self.x;
            const address_without_carry = hi | (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            } else {
                _ = self.read_u8(address);
            }
            return .{ .address = address, .value = 0, .page_crossed = page_crossed };
        }
        fn @"absolute,y mode"(self: *Self) Operand {
            const lo = @as(u16, self.read_next_u8());
            const hi = @as(u16, self.read_next_u8()) << 8;
            const address = (hi | lo) +% self.y;
            const address_without_carry = hi | (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            }
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = page_crossed };
        }
        fn @"absolute,y mode: write"(self: *Self) Operand {
            const lo = @as(u16, self.read_next_u8());
            const hi = @as(u16, self.read_next_u8()) << 8;
            const address = (hi | lo) +% self.y;
            const address_without_carry = hi | (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            } else {
                _ = self.read_u8(address);
            }

            return .{ .address = address, .value = 0, .page_crossed = page_crossed };
        }
        fn @"(indirect,x) mode"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const lo = @as(u16, self.read_u8(index +% self.x));
            const hi = @as(u16, self.read_u8(index +% self.x +% 1)) << 8;
            const address = hi | lo;
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = false };
        }
        fn @"(indirect,x) mode: write"(self: *Self) Operand {
            const index = self.read_next_u8();
            _ = self.read_u8(index);
            const lo = @as(u16, self.read_u8(index +% self.x));
            const hi = @as(u16, self.read_u8(index +% self.x +% 1)) << 8;
            const address = hi | lo;
            return .{ .address = address, .value = 0, .page_crossed = false };
        }
        fn @"(indirect),y mode"(self: *Self) Operand {
            const base_index = self.read_next_u8();
            const lo = @as(u16, self.read_u8(base_index));
            const hi = @as(u16, self.read_u8(base_index +% 1)) << 8;
            const address = (hi | lo) +% self.y;
            const address_without_carry = hi | (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            }
            return .{ .address = address, .value = self.read_u8(address), .page_crossed = page_crossed };
        }
        fn @"(indirect),y mode: write"(self: *Self) Operand {
            const base_index = self.read_next_u8();
            const lo = @as(u16, self.read_u8(base_index));
            const hi = @as(u16, self.read_u8(base_index +% 1)) << 8;
            const address = (hi | lo) +% self.y;
            const address_without_carry = hi + (address & 0x00ff);
            const page_crossed = address & 0xff00 != hi;
            if (page_crossed) {
                _ = self.read_u8(address_without_carry);
            } else {
                _ = self.read_u8(address);
            }
            return .{ .address = address, .value = 0, .page_crossed = page_crossed };
        }
    };
}
