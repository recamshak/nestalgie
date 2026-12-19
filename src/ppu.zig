const std = @import("std");

const SpriteSize = enum(u1) {
    _8x8 = 0,
    _8x16 = 1,
};

const PPUCTRL = packed struct(u8) {
    base_nametable_address: u2 = 0,
    vram_address_increment: u1 = 0,
    sprite_pattern_table_address: u1 = 0,
    background_pattern_table_address: u1 = 0,
    sprite_size: SpriteSize = ._8x8,
    ppu_master_slave: u1 = 0,
    vblank_nmi_enabled: bool = false,
};

const PPUMASK = packed struct(u8) {
    greyscale: u1 = 0,
    show_background_in_leftmost_8_pixels: bool = false,
    show_sprite_in_leftmost_8_pixels: bool = false,
    enable_backgroud_rendering: bool = false,
    enable_sprite_rendering: bool = false,
    emphasize_red: u1 = 0,
    emphasize_green: u1 = 0,
    emphasize_blue: u1 = 0,
};

const PPUSTATUS = packed struct(u8) {
    ppu_open_bus: u5 = 0,
    sprite_overflow: u1 = 0,
    sprite_0_hit: u1 = 0,
    vblank: u1 = 0,
};

const PPUSCROLL = packed struct(u8) {
    fine_scroll: u3,
    coarse_scroll: u5,
};

const Sprite = packed struct(u32) {
    y: u8 = 0,
    tile: Tile = .{},
    attribue: Attribute = .{},
    x: u8 = 0,

    const Tile = packed struct(u8) {
        bank: u1 = 0,
        tile_number: u7 = 0,
    };

    const Attribute = packed struct(u8) {
        palette: u2 = 0,
        _padding: u3 = 0,
        priority: u1 = 0,
        flip_horizontally: bool = false,
        flip_vertically: bool = false,
    };
};

const EvaluatedSprite = struct {
    x: u8,
    priority: u1,
    palette: u2,
    pattern_lsb: u8,
    pattern_msb: u8,
    is_sprite_0: bool,
};
const PPUADDR = packed struct(u16) {
    lo: u8 = 0,
    hi: u8 = 0,
};

const VRAMADDR = packed struct(u16) {
    coarse_x_scroll: u5 = 0,
    coarse_y_scroll: u5 = 0,
    nametable: u2 = 0,
    fine_y_scroll: u3 = 0,
    _pad: u1 = 0,

    inline fn asWord(self: VRAMADDR) u16 {
        return @bitCast(self);
    }
    inline fn setHighByte(self: *VRAMADDR, value: u8) void {
        self.* = @bitCast((@as(u16, @bitCast(self.*)) & 0x00FF) | (@as(u16, value) << 8));
    }
    inline fn setLowByte(self: *VRAMADDR, value: u8) void {
        self.* = @bitCast((@as(u16, @bitCast(self.*)) & 0xFF00) | value);
    }
};

fn ColorType(comptime Frontend: type) type {
    const fn_info = @typeInfo(@TypeOf(Frontend.draw)).@"fn";
    // The scanline argument is the *last* parameter — this works whether or not
    // renderScanline takes a `self` / `*Frontend` as its first parameter.
    const Scanline = fn_info.params[fn_info.params.len - 1].type.?;
    return switch (@typeInfo(Scanline)) {
        .array => |a| a.child,
        else => @compileError("scanline must be an array of Color"),
    };
}

// This is not accurate. It actually is 113+2/3 but I don't think this
// will have any visible impact on the vast majority of games.
// A total frame is now 29,606 CPU cycles instead of the actual 29,780.5.
const cpu_cycles_per_scanline = 113;

pub fn PPU(
    comptime Bus: type,
    comptime Cpu: type,
    comptime Frontend: type,
) type {
    return struct {
        const Self = @This();
        const Color: type = ColorType(Frontend);

        const Tile = struct {
            palette: [4]Color,
            pattern_lsb: u16,
            pattern_msb: u16,
        };

        frontend: *Frontend,

        v: VRAMADDR = .{},
        t: VRAMADDR = .{},
        x: u3 = 0,
        w: u1 = 0,

        first_scanline: u8 = 8,
        last_scanline: u8 = 231,

        ctrl: PPUCTRL = .{},
        mask: PPUMASK = .{},
        status: PPUSTATUS = .{},
        oamaddr: u8 = 0,

        oam: [256]Sprite = @splat(Sprite{}),
        sprites: [8]EvaluatedSprite = undefined,
        sprites_count: u8 = 0,

        palette: [32]u6 = @splat(0),
        tile: Tile = undefined,

        latch: u8 = 0,
        ppudata_read_latch: u8 = 0,

        cycle_until_next_step: i32 = 341,
        scanline: u16 = 261,
        dot: u16 = 0,
        is_odd_frame: bool = false,

        pattern_base_address: u16 = 0,

        // TODO: let the frontend setup the buffer
        pixel_buffer: [256]Color = std.mem.zeroes([256]Color),
        pixel_transparent: [256]bool = @splat(true),

        bus: *Bus,
        cpu: *Cpu,

        inline fn oamBytes(self: *Self) [*]u8 {
            return @ptrCast(&self.oam);
        }

        inline fn mapPaletteAddress(address: u16) u5 {
            if (address & 0x0003 != 0) {
                return @truncate(address & 0x001F); // Mirroring of $3F00-$3F1F in $3F00-$3FFF
            }
            return @truncate(address & 0x000F); // $3F1{0,4,8,C} are mirrors of $3F0{0,4,8,C}
        }

        pub inline fn paletteRead(self: *Self, address: u16) u8 {
            return self.palette[mapPaletteAddress(address)];
        }

        pub inline fn paletteWrite(self: *Self, address: u16, value: u8) void {
            self.palette[mapPaletteAddress(address)] = @truncate(value);
        }

        fn vramAddress(self: *Self) u16 {
            return @bitCast(self.v);
        }

        fn incVramAddress(self: *Self) void {
            const inc: u16 = if (self.ctrl.vram_address_increment == 0) 1 else 32;
            self.v = @bitCast(self.vramAddress() +% inc);
        }

        fn incCoarseX(self: *Self) void {
            self.v.coarse_x_scroll +%= 1;
            if (self.v.coarse_x_scroll == 0) {
                self.v.nametable ^= 1;
            }
        }

        fn incY(self: *Self) void {
            self.v.fine_y_scroll +%= 1;
            if (self.v.fine_y_scroll == 0) {
                switch (self.v.coarse_y_scroll) {
                    29 => {
                        self.v.coarse_y_scroll = 0;
                        self.v.nametable ^= 2;
                    },
                    31 => self.v.coarse_y_scroll = 0,
                    else => self.v.coarse_y_scroll +%= 1,
                }
            }
        }

        fn fetchNametable(self: *Self) u8 {
            const address = 0x2000 | (self.v.asWord() & 0x0FFF);
            const val = self.bus.ppu_read(address);
            std.log.debug("READ NT @{X:04}=0x{X:02}", .{ address, val });
            return val;
        }

        fn fetchAttribute(self: *Self) u8 {
            const v = self.v.asWord();
            const address = 0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07);
            const val = self.bus.ppu_read(address);
            std.log.debug("READ AT @{X:04}=0x{X:02}", .{ address, val });
            return val;
        }

        fn fetchPattern(self: *Self, index: u8, bit_plane: u1) u8 {
            const address = self.pattern_base_address | @as(u16, index) << 4 | @as(u16, bit_plane) << 3 | self.v.fine_y_scroll;
            const val = self.bus.ppu_read(address);
            std.log.debug("READ BG {d}-{s} @{X:04}=0x{X:02}", .{
                index,
                if (bit_plane == 0) "lsb" else "msb",
                address,
                val,
            });
            return val;
        }

        fn draw2TilesBackground(self: *Self) void {
            const tile = &self.tile;
            // palette indexes of even pixels in a packed form with 2 bits per pixels:
            const pattern_even: u32 = (tile.pattern_msb & 0xAAAA) | ((tile.pattern_lsb & 0xAAAA) >> 1);
            // palette indexes of odd pixels in a packed form with 2 bits per pixels
            const pattern_odd: u32 = ((tile.pattern_msb & 0x5555) << 1) | (tile.pattern_lsb & 0x5555);
            const pattern: u32 = pattern_even << 16 | pattern_odd;
            const pattern_offsets: [16]u5 = [16]u5{ 30, 14, 28, 12, 26, 10, 24, 8, 22, 6, 20, 4, 18, 2, 16, 0 };

            const from = if (self.dot == 1) self.x else 0;
            const to = @min(16, 256 - (self.dot - 1) + self.x);
            for (from..to, from + self.dot - 1 - self.x..) |i, x| {
                // TODO: move that out of the loop
                // if (x <= 7 and !self.mask.show_background_in_leftmost_8_pixels) {
                //     self.pixel_buffer[x] = tile.palette[0];
                //     self.pixel_transparent[x] = true;
                //     continue;
                // }
                const palette_idx = (pattern >> pattern_offsets[i]) & 3;
                self.pixel_buffer[x] = tile.palette[palette_idx];
                self.pixel_transparent[x] = palette_idx == 0;
            }

            // const border = to -| 1 +| (self.dot - 1) -| self.x;
            // if (border < 256) {
            //     self.pixel_buffer[to -| 1 +| (self.dot - 1) -| self.x] = 0x00FF0000;
            // }
        }

        /// Draw all the [self.sprites] on the current scanline at once.
        fn drawSprites(self: *Self) void {
            for (self.sprites[0..self.sprites_count]) |*sprite| {
                const to = @min(8, (255 - sprite.x) +| 1);
                for (0..to) |i| {
                    const x = sprite.x + i;
                    const bit: u3 = 7 - @as(u3, @truncate(i));
                    const pattern_lsb = (sprite.pattern_lsb >> bit & 1);
                    const pattern_msb = (sprite.pattern_msb >> bit & 1);
                    if (pattern_msb | pattern_lsb != 0) {
                        const is_background_opaque = !self.pixel_transparent[x];
                        const palette_idx: u5 = @truncate(0x10 | @as(u8, sprite.palette) << 2 | @as(u8, pattern_msb) << 1 | @as(u8, pattern_lsb));
                        if (sprite.is_sprite_0 and self.mask.enable_backgroud_rendering and is_background_opaque and (pattern_lsb | pattern_msb != 0)) {
                            self.status.sprite_0_hit = 1;
                        }
                        if (!(sprite.priority == 1 and is_background_opaque)) {
                            // FIXME: here we need to keep the *original* background color, ignoring any sprite rendered in between.
                            self.pixel_buffer[x] = self.frontend.palette[self.palette[palette_idx]];
                        }
                    }
                }
            }
        }

        fn getScanlineAttribues(self: *Self) [*]u8 {
            const v = self.v.asWord();
            const address = 0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07);
            return self.bus.ppuGetPointer(address);
        }

        fn fetchScanlinePaletteHighBits(self: *Self, palette_highs: *[16]u5) void {
            const attributes = getScanlineAttribues(self);
            const row_shift: u3 = @truncate((self.v.coarse_y_scroll & 2) << 1);
            // The attribute pointer is rounded down to a 4-tile block, while the nametable
            // pointer starts exactly at coarse_x. So when coarse_x & 2 is set, the first cell
            // of the scanline is the *right* quadrant of the first attribute byte, not the left
            // one. Ignoring this shifts every palette by one cell (16 pixels).
            const first_quadrant: usize = (self.v.coarse_x_scroll & 2) >> 1;

            for (0..16) |cell| {
                const quadrant = first_quadrant + cell;
                const col_shift: u3 = if (quadrant & 1 == 1) 2 else 0;
                palette_highs[cell] = @truncate(((attributes[quadrant >> 1] >> (row_shift + col_shift)) & 0x3) << 2);
            }
        }

        fn getScanlineNametable(self: *Self) [*]u8 {
            const address = 0x2000 | (self.v.asWord() & 0x0FFF);
            return self.bus.ppuGetPointer(address);
        }

        fn drawScanline(self: *Self) void {
            // TODO:
            // a scanline can cross two nametables that are not necessarily contiguous in real memory.
            // Thus we need to get two pointeers.

            var palette_high_bits: [16]u5 = undefined;
            fetchScanlinePaletteHighBits(self, &palette_high_bits);
            const nametable = self.getScanlineNametable();
            const patterns: [*]u8 = self.bus.ppuGetPointer(self.pattern_base_address);

            if (!self.mask.show_background_in_leftmost_8_pixels) {
                for (0..8) |x| {
                    self.pixel_buffer[x] = self.frontend.palette[self.palette[0]];
                    self.pixel_transparent[x] = true;
                }
            }

            //            if (self.scanline % 8 == 0) {
            //               const address = 0x2000 | (self.v.asWord() & 0x0FFF);
            //              std.log.err("{d: >3} ({x:0>4}): {x}", .{ self.scanline, address, nametable[0..32] });
            //         }

            for (0..16) |cell| {
                const pattern_lsb_left: u16 = patterns[@as(u16, nametable[cell * 2]) << 4 | self.v.fine_y_scroll];
                const pattern_msb_left: u16 = patterns[@as(u16, nametable[cell * 2]) << 4 | self.v.fine_y_scroll | 8];
                const pattern_lsb_right: u16 = patterns[@as(u16, nametable[cell * 2 + 1]) << 4 | self.v.fine_y_scroll];
                const pattern_msb_right: u16 = patterns[@as(u16, nametable[cell * 2 + 1]) << 4 | self.v.fine_y_scroll | 8];
                const palette_hi = palette_high_bits[cell];
                const palette = .{
                    self.frontend.palette[self.palette[0]],
                    self.frontend.palette[self.palette[palette_hi | 1]],
                    self.frontend.palette[self.palette[palette_hi | 2]],
                    self.frontend.palette[self.palette[palette_hi | 3]],
                };
                var from_x: u8 = 0;
                var buffer_index: u32 = @truncate(cell * 16 -| self.x);
                if (cell == 0) {
                    if (self.mask.show_background_in_leftmost_8_pixels) {
                        from_x = self.x;
                    } else {
                        from_x = @as(u8, self.x) + 8;
                        buffer_index = 8;
                    }
                }
                self.drawBg(
                    pattern_lsb_left << 8 | pattern_lsb_right,
                    pattern_msb_left << 8 | pattern_msb_right,
                    palette,
                    from_x,
                    buffer_index,
                );
            }
        }

        fn drawBg(self: *Self, pattern_lsb: u16, pattern_msb: u16, palette: [4]Color, from_x: u8, buffer_index: u32) void {
            const pattern_offsets: [16]u5 = [16]u5{ 30, 14, 28, 12, 26, 10, 24, 8, 22, 6, 20, 4, 18, 2, 16, 0 };
            // palette indexes of even pixels in a packed form with 2 bits per pixels
            const pattern_even: u32 = (pattern_msb & 0xAAAA) | ((pattern_lsb & 0xAAAA) >> 1);
            // palette indexes of odd pixels in a packed form with 2 bits per pixels
            const pattern_odd: u32 = ((pattern_msb & 0x5555) << 1) | (pattern_lsb & 0x5555);
            const pattern: u32 = pattern_even << 16 | pattern_odd;

            for (from_x..16, buffer_index..) |pi, bi| {
                const palette_idx = (pattern >> pattern_offsets[pi]) & 3;
                self.pixel_buffer[bi] = palette[palette_idx];
                self.pixel_transparent[bi] = palette_idx == 0;
            }
        }

        fn fetch2Tiles(self: *Self) void {
            const attribute = self.fetchAttribute();
            const attribute_shift: u3 = @truncate((self.v.coarse_y_scroll & 2) << 1 | (self.v.coarse_x_scroll & 2));
            const palette_hi: u4 = @truncate(((attribute >> attribute_shift) & 0x03) << 2);

            var nametable = self.fetchNametable();
            const pattern_lsb_left: u16 = self.fetchPattern(nametable, 0);
            const pattern_msb_left: u16 = self.fetchPattern(nametable, 1);
            self.incCoarseX();
            nametable = self.fetchNametable();
            const pattern_lsb_right: u16 = self.fetchPattern(nametable, 0);
            const pattern_msb_right: u16 = self.fetchPattern(nametable, 1);
            self.incCoarseX();

            self.tile = Tile{
                .palette = .{
                    self.frontend.palette[self.palette[0]],
                    self.frontend.palette[self.palette[palette_hi | 1]],
                    self.frontend.palette[self.palette[palette_hi | 2]],
                    self.frontend.palette[self.palette[palette_hi | 3]],
                },
                .pattern_lsb = (pattern_lsb_left << 8) | pattern_lsb_right,
                .pattern_msb = (pattern_msb_left << 8) | pattern_msb_right,
            };
        }

        fn drawBackground(self: *Self) void {
            const x = self.dot - 1;
            if (x <= 7 and !self.mask.show_background_in_leftmost_8_pixels) {
                self.pixel_buffer[x] = self.system_palette[self.palette[0]];
                self.pixel_transparent[x] = true;
                return;
            }
            const pattern_mask: u8 = @as(u8, 1) << (7 - self.x);
            const pattern_msb: u2 = @intFromBool(self.context.pattern_msb & pattern_mask != 0);
            const pattern_lsb: u2 = @intFromBool(self.context.pattern_lsb & pattern_mask != 0);
            const palette_msb: u4 = @intFromBool(self.context.palette_msb & pattern_mask != 0);
            const palette_lsb: u4 = @intFromBool(self.context.palette_lsb & pattern_mask != 0);
            const is_transparent = pattern_msb | pattern_lsb == 0;

            const palette_idx: u5 = if (is_transparent)
                0
            else
                @as(u5, palette_msb) << 3 | @as(u5, palette_lsb) << 2 | @as(u5, pattern_msb) << 1 | @as(u5, pattern_lsb);

            self.pixel_buffer[x] = self.system_palette[self.palette[palette_idx]];
            self.pixel_transparent[x] = is_transparent;
        }

        fn drawSprite(self: *Self) void {
            const x = self.dot - 1;
            if (x <= 7 and !self.mask.show_sprite_in_leftmost_8_pixels) return;
            const background_color = self.pixel_buffer[x];
            const is_background_opaque = !self.pixel_transparent[x];
            for (self.sprites[0..self.sprites_count]) |sprite| {
                if (sprite.x > x or x > sprite.x +| 7) continue;
                const bit: u3 = 7 - @as(u3, @truncate(x - sprite.x));
                const pattern_lsb = (sprite.pattern_lsb >> bit & 1);
                const pattern_msb = (sprite.pattern_msb >> bit & 1);
                if (pattern_msb | pattern_lsb != 0) {
                    const palette_idx: u5 = @truncate(0x10 | @as(u8, sprite.palette) << 2 | @as(u8, pattern_msb) << 1 | @as(u8, pattern_lsb));
                    if (sprite.is_sprite_0 and self.mask.enable_backgroud_rendering and is_background_opaque and (pattern_lsb | pattern_msb != 0)) {
                        self.status.sprite_0_hit = 1;
                    }
                    if (sprite.priority == 1 and is_background_opaque) {
                        self.pixel_buffer[x] = background_color;
                    } else {
                        self.pixel_buffer[x] = self.system_palette[self.palette[palette_idx]];
                    }
                    break;
                }
            }
        }

        fn renderingEnabled(self: *Self) bool {
            return self.mask.enable_backgroud_rendering or self.mask.enable_sprite_rendering;
        }

        pub inline fn read_u8(self: *Self, address: u16) u8 {
            switch (address & 0x0007) {
                2 => {
                    self.latch = @as(u8, @bitCast(self.status)) & 0xE0;
                    self.w = 0;
                    self.status.vblank = 0;
                    self.cpu.set_nmi(0);
                    return self.latch;
                },
                4 => {
                    if (self.dot <= 64) return 0xFF;
                    self.latch = self.oamBytes()[self.oamaddr];
                    return self.latch;
                },
                7 => {
                    defer {
                        self.ppudata_read_latch = self.bus.ppu_read(self.vramAddress());
                        self.incVramAddress();
                    }
                    return self.ppudata_read_latch;
                },
                else => return self.latch,
            }
        }

        pub fn dmaCopy(self: *Self, data: [*]u8) void {
            //std.debug.assert(data.len >= 256);
            std.debug.assert(self.oamaddr == 0);
            @memcpy(self.oamBytes()[0..], data[0..256]);
        }

        pub inline fn write_u8(self: *Self, address: u16, value: u8) void {
            switch (address & 0x0007) {
                // 0x2000 PPUCTRL write
                0 => {
                    self.ctrl = @bitCast(value);
                    self.pattern_base_address = if (self.ctrl.background_pattern_table_address == 0) 0x0000 else 0x1000;
                    self.t.nametable = self.ctrl.base_nametable_address;
                    if (!self.ctrl.vblank_nmi_enabled) self.cpu.set_nmi(0);
                },

                1 => self.mask = @bitCast(value),
                2 => self.latch = value,
                3 => self.oamaddr = value,
                4 => {
                    self.oamBytes()[self.oamaddr] = value;
                    self.oamaddr +%= 1;
                },
                // 0x2005 PPUSCROLL write
                5 => {
                    const scroll: PPUSCROLL = @bitCast(value);
                    if (self.w == 0) {
                        self.t.coarse_x_scroll = scroll.coarse_scroll;
                        self.x = scroll.fine_scroll;
                    } else {
                        self.t.coarse_y_scroll = scroll.coarse_scroll;
                        self.t.fine_y_scroll = scroll.fine_scroll;
                    }
                    self.w = ~self.w;
                },
                // 0x2006 PPUADDR write
                6 => {
                    if (self.w == 0) {
                        self.t.setHighByte(value & 0x3F);
                    } else {
                        self.t.setLowByte(value);
                        self.v = self.t;
                    }
                    self.w = ~self.w;
                },
                7 => {
                    self.bus.ppu_write_u8(self.v.asWord(), value);
                    self.incVramAddress();
                },
                else => unreachable,
            }
        }

        fn fetchSprites(self: *Self) void {
            const y: u16 = self.scanline;
            const y_min: u16 = y -| @as(u16, if (self.ctrl.sprite_size == ._8x8) 8 else 16) + 1;

            self.status.sprite_overflow = 0;
            self.sprites_count = 0;
            for (self.oam, 0..) |sprite, idx| {
                if (y_min <= sprite.y and sprite.y <= y) {
                    if (self.sprites_count == 8) {
                        // we don't reproduce the sprite overflow bug (https://www.nesdev.org/wiki/PPU_sprite_evaluation#Sprite_overflow_bug)
                        self.status.sprite_overflow = 1;
                        break;
                    } else {
                        self.sprites[self.sprites_count] = self.evaluateSprite(sprite, idx);
                        self.sprites_count += 1;
                    }
                }
            }
            std.mem.reverse(EvaluatedSprite, self.sprites[0..self.sprites_count]);
        }

        fn evaluateSprite(self: *Self, sprite: Sprite, idx: usize) EvaluatedSprite {
            var base_address: u16 = undefined;
            var tile_index: u8 = undefined;
            var sprite_row_number: u8 = undefined;

            switch (self.ctrl.sprite_size) {
                ._8x8 => {
                    base_address = 0x1000 * @as(u16, self.ctrl.sprite_pattern_table_address);
                    sprite_row_number = @truncate(switch (sprite.attribue.flip_vertically) {
                        true => 7 - (self.scanline - sprite.y),
                        false => self.scanline - sprite.y,
                    });
                    tile_index = @bitCast(sprite.tile);
                },
                ._8x16 => {
                    base_address = 0x1000 * @as(u16, sprite.tile.bank);
                    sprite_row_number = @truncate(switch (sprite.attribue.flip_vertically) {
                        true => 15 - (self.scanline - sprite.y),
                        false => self.scanline - sprite.y,
                    });
                    tile_index = (@as(u8, sprite.tile.tile_number) << 1) | @as(u8, if (sprite_row_number >= 8) 1 else 0);
                },
            }
            const address = base_address + @as(u16, tile_index) * 16 + (sprite_row_number % 8);
            const pattern_lsb = self.bus.ppu_read(address);
            const pattern_msb = self.bus.ppu_read(address + 8);

            return .{
                .x = sprite.x,
                .palette = sprite.attribue.palette,
                .pattern_lsb = if (sprite.attribue.flip_horizontally) @bitReverse(pattern_lsb) else pattern_lsb,
                .pattern_msb = if (sprite.attribue.flip_horizontally) @bitReverse(pattern_msb) else pattern_msb,
                .priority = sprite.attribue.priority,
                .is_sprite_0 = idx == 0,
            };
        }

        pub fn visible_scanline(self: *Self) void {
            switch (self.dot) {
                0 => {},
                1...255 => {
                    self.drawNextPixel();
                    self.fetch_tile_phase_tick();
                },
                256 => {
                    self.fetch_tile_phase_tick();
                    self.drawNextPixel();
                    if (self.scanline != 261) {
                        self.frontend.draw(@truncate(self.scanline), self.pixel_buffer);
                    }
                    self.incY();
                },
                257 => {
                    self.v.coarse_x_scroll = self.t.coarse_x_scroll;
                    self.v.nametable = (self.v.nametable & 2) | (self.t.nametable & 1);
                },
                258...260 => {},
                // It seems very unlikely that games would deliberately do bank switching between sprites so we do it all in one go.
                // This is done at dot 261 so that MMC3's scanline counter is triggered at the right time.
                261 => if (self.scanline != 261 and self.mask.enable_sprite_rendering) {
                    self.fetchSprites();
                },
                262...279 => {},
                280...304 => if (self.scanline == 261) {
                    self.v.coarse_y_scroll = self.t.coarse_y_scroll;
                    self.v.fine_y_scroll = self.t.fine_y_scroll;
                },
                305...320 => {},
                321...336 => {
                    self.shift_registers();
                    self.fetch_tile_phase_tick();
                },
                337...340 => {},
                else => unreachable,
            }
        }

        pub fn tick(self: *Self, ppu_cycles: u16) void {
            for (0..ppu_cycles) |_| {
                if (self.renderingEnabled() and (self.scanline == 261 or self.scanline <= 239)) {
                    self.visible_scanline();
                }
                if (self.dot == 1 and self.scanline == 241) {
                    self.status.vblank = 1;
                    self.cpu.set_nmi(@intFromBool(self.ctrl.vblank_nmi_enabled));
                }
                if (self.dot == 1 and self.scanline == 261) {
                    self.status.vblank = 0;
                    self.status.sprite_0_hit = 0;
                    self.status.sprite_overflow = 0;
                    self.cpu.set_nmi(0);
                }

                self.dot = (self.dot + 1) % 341;
                if (self.dot == 0) {
                    self.scanline = (self.scanline + 1) % 262;
                    if (self.scanline == 0) {
                        self.is_odd_frame = !self.is_odd_frame;
                        if (self.is_odd_frame) {
                            self.dot = 1;
                        }
                    }
                }
            }
        }

        // make as much progress as possible and returns the number of CPU cycles it took.
        pub fn progress(self: *Self) std.meta.Tuple(&.{ u16, bool }) {
            switch (self.scanline) {
                // visible scanlines
                0...239 => {
                    if (self.renderingEnabled()) {
                        self.drawScanline();

                        // FIXME: check if it's still necessary
                        self.incY();
                        self.v.coarse_x_scroll = self.t.coarse_x_scroll;
                        self.v.nametable = (self.v.nametable & 2) | (self.t.nametable & 1);

                        self.frontend.draw(@truncate(self.scanline), self.pixel_buffer);
                    }

                    // FIXME: remove this
                    if (self.scanline == 32) {
                        self.status.sprite_0_hit = 1;
                    }

                    self.scanline += 1;
                    return .{ cpu_cycles_per_scanline, false };
                },
                // vblank
                240 => {
                    // this should happen on scanline 241, but it's probably fine here
                    self.status.vblank = 1;
                    self.cpu.set_nmi(@intFromBool(self.ctrl.vblank_nmi_enabled));

                    self.scanline = 261;
                    return .{ 21 * cpu_cycles_per_scanline, true };
                },
                // pre-render
                261 => {
                    self.status.vblank = 0;
                    self.status.sprite_0_hit = 0;
                    self.status.sprite_overflow = 0;
                    self.cpu.set_nmi(0);
                    if (self.renderingEnabled()) {
                        self.v.coarse_y_scroll = self.t.coarse_y_scroll;
                        self.v.fine_y_scroll = self.t.fine_y_scroll;
                    }
                    self.scanline = 0;
                    return .{ cpu_cycles_per_scanline, false };
                },
                else => unreachable,
            }
        }

        pub fn tick2(self: *Self, ppu_cycles: u16) void {
            self.cycle_until_next_step -= ppu_cycles;
            //self.drawScanline();

            while (self.cycle_until_next_step <= 0) {
                switch (self.scanline) {
                    // visible line
                    0...239 => switch (self.dot) {
                        1...241 => {
                            if (self.renderingEnabled()) {
                                self.draw2TilesBackground();
                                self.fetch2Tiles();
                            }
                            self.dot += 16;
                            self.cycle_until_next_step += 16;
                        },

                        257 => {
                            if (self.renderingEnabled()) {
                                self.draw2TilesBackground();
                                self.drawSprites();
                                self.frontend.draw(@truncate(self.scanline), self.pixel_buffer);
                                self.incY();

                                self.v.coarse_x_scroll = self.t.coarse_x_scroll;
                                self.v.nametable = (self.v.nametable & 2) | (self.t.nametable & 1);
                            }

                            self.fetchSprites();
                            self.dot = 321;
                            self.cycle_until_next_step += 64;
                        },

                        321 => {
                            if (self.renderingEnabled()) {
                                self.fetch2Tiles();
                            }
                            if (self.scanline == 239) {
                                self.scanline = 241;
                                self.cycle_until_next_step += 362;
                            } else {
                                self.scanline += 1;
                                self.cycle_until_next_step += 20;
                            }
                            self.dot = 1;
                        },
                        else => unreachable,
                    },
                    // vblank
                    241 => {
                        self.status.vblank = 1;
                        self.cpu.set_nmi(@intFromBool(self.ctrl.vblank_nmi_enabled));

                        self.scanline = 261;
                        self.cycle_until_next_step += 341 * 20;
                    },
                    // pre-render
                    261 => {
                        self.status.vblank = 0;
                        self.status.sprite_0_hit = 0;
                        self.status.sprite_overflow = 0;
                        self.cpu.set_nmi(0);
                        if (self.renderingEnabled()) {
                            self.v.coarse_y_scroll = self.t.coarse_y_scroll;
                            self.v.fine_y_scroll = self.t.fine_y_scroll;
                            self.fetch2Tiles();
                        }

                        self.scanline = 0;
                        self.dot = 1;
                        self.cycle_until_next_step += if (self.is_odd_frame) 4 else 5;
                        self.is_odd_frame = !self.is_odd_frame;
                    },
                    else => unreachable,
                }
            }
        }
    };
}

const TestNes = struct {
    const Attribute = packed struct(u8) {
        top_left: u2 = 0,
        top_right: u2 = 0,
        bottom_left: u2 = 0,
        bottom_right: u2 = 0,
    };

    const TestBus = struct {
        pub fn ppu_read(_: *TestBus, address: u16) u8 {
            std.log.debug("PPU READ @{x:04}", .{address});
            switch (address) {
                0x0000...0x1FFF => {
                    const tile: u9 = @truncate(address / 16);
                    const row: u3 = @truncate(address);
                    const lsb, const msb = getPattern(tile, row);
                    std.log.debug("PPU READ pattern tile={d}, row={d}, msb={x:02}, lsb={x:02}", .{ tile, row, msb, lsb });
                    return if (address & 0x8 == 0) lsb else msb;
                },
                0x2000...0x23BF, 0x2400...0x27BF => {
                    const row = (address & 0x3BF) / 32;
                    const col = address & 0x1F;
                    std.log.debug("PPU READ nametable row={d}, col={d}, val={d}", .{ row, col, nametable[row][col] });
                    return nametable[row][col];
                },
                0x23C0...0x23FF, 0x27C0...0x27FF => {
                    const row = (address & 0x38) >> 3;
                    const col = address & 0x3;
                    std.log.debug("PPU READ attribute row={d}, col={d}, val={any}", .{ row, col, attribute_table[row][col] });
                    return @as(u8, @bitCast(attribute_table[row][col]));
                },
                else => unreachable,
            }
        }
    };
    const TestCpu = struct {
        nmi: u1 = 0,
        pub fn set_nmi(self: *TestCpu, nmi: u1) void {
            self.nmi = nmi;
        }
    };
    const TestPPU = PPU(TestBus, TestCpu, u8);

    fn draw(y: u8, scanline: [256]u8) void {
        std.debug.print("{s}\n", .{scanline});
        @memcpy(&frame_buffer[y], &scanline);
    }

    fn printFrameBuffer(x: u16, y: u16, w: u16, h: u16) void {
        for (y..y + h) |i| {
            std.debug.print("{s}\n", .{frame_buffer[i][x .. x + w]});
        }
    }

    fn clearFrameBuffer() void {
        for (0..240) |i| {
            // that's the '?' character
            @memset(&frame_buffer[i], 63);
        }
    }

    /// generate a unique pattern for the given tile and row.
    /// returns a MSB, LSB tuple with:
    /// MSB = 0AAAA000
    /// where AAAA is the column in the pattern table (0 - 15)
    /// LSB = PBBBBCCC
    /// where P is the tile plane, BBBB is the row in the pattern table and CCC is the row in the pattern.
    fn getPattern(tile: u9, row: u3) [2]u8 {
        const table_col: u8 = @truncate(tile & 0x0F);
        const table_row: u8 = @truncate((tile & 0xF0) >> 4);
        const plane: u8 = @truncate((tile & 0x100) >> 8);
        const msb = table_row << 3;
        const lsb = plane << 7 | table_col << 3 | row;
        return .{ lsb, msb };
    }

    fn setPalette(palette: u8, colors: [4]u6) void {
        @memcpy(ppu.palette[palette * 4 .. (palette + 1) * 4], &colors);
    }

    fn renderOneFrame() void {
        for (0..2) |_| {
            ppu.tick2(340);
        }
    }

    var frame_buffer: [240][256]u8 = undefined;
    var nametable: [30][32]u8 = @splat(@splat(0));
    var attribute_table: [8][8]Attribute = @splat(@splat(.{}));
    const system_palette: [64]u8 = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!?".*;
    var cpu = TestCpu{};
    var bus = TestBus{};
    var ppu = TestPPU{
        .draw = draw,
        .bus = &bus,
        .cpu = &cpu,
        .system_palette = system_palette,
    };
};

test "simple render" {
    TestNes.clearFrameBuffer();
    TestNes.setPalette(0, .{ 0, 1, 2, 3 });
    TestNes.setPalette(3, .{ 10, 11, 12, 13 });
    TestNes.ppu.write_u8(0x2000, @bitCast(PPUCTRL{
        .background_pattern_table_address = 1,
        .vram_address_increment = 0,
    }));
    TestNes.ppu.write_u8(0x2001, @bitCast(PPUMASK{
        .show_background_in_leftmost_8_pixels = true,
        .enable_backgroud_rendering = true,
        .enable_sprite_rendering = true,
    }));
    TestNes.ppu.write_u8(0x2005, @bitCast(PPUSCROLL{
        .coarse_scroll = 1,
        .fine_scroll = 2,
    }));

    var p: u8 = 0;
    for (0..30) |i| {
        for (0..32) |j| {
            TestNes.nametable[i][j] = p;
            p +%= 1;
        }
    }
    TestNes.attribute_table[0][0] = .{ .top_left = 0, .top_right = 0 };
    TestNes.renderOneFrame();
    // ppu.tick2(340);
    //ppu.tick2(340);
    TestNes.printFrameBuffer(64, 200, 64, 8);
}
