const std = @import("std");
const log = std.log.scoped(.ppu);
const frontend_contract = @import("./frontend.zig");
const FrameVideo = frontend_contract.FrameVideo;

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

pub const dots_per_cpu_cycle = 3;
const dots_per_scanline = 341;

pub fn PPU(
    comptime Bus: type,
    comptime Cpu: type,
    comptime Frontend: type,
) type {
    return struct {
        const Self = @This();
        const Color: type = frontend_contract.Color(Frontend);

        /// Two horizontally adjacent tiles. Each tile has its own palette because
        /// the pair is not necessarily aligned on a 16-pixel attribute quadrant.
        const Tile = struct {
            palettes: [2][4]Color,
            pattern_lsb: u16,
            pattern_msb: u16,
        };

        /// Scanline memory on a drawn frame. A skipped frame has none.
        fn Pixels(comptime video: FrameVideo) type {
            return switch (video) {
                .draw => *[256]Color,
                .skip => void,
            };
        }

        frontend: *Frontend,

        v: VRAMADDR = .{},
        t: VRAMADDR = .{},
        x: u3 = 0,
        w: u1 = 0,

        ctrl: PPUCTRL = .{},
        mask: PPUMASK = .{},
        status: PPUSTATUS = .{},
        oamaddr: u8 = 0,

        oam: [64]Sprite = @splat(Sprite{}),
        sprites: [8]EvaluatedSprite = undefined,
        sprites_count: u8 = 0,

        palette: [32]u6 = @splat(0),
        tile: Tile = undefined,

        latch: u8 = 0,
        ppudata_read_latch: u8 = 0,

        scanline: u16 = 261,
        dot: u16 = 0,
        odd_frame: bool = false,

        pattern_base_address: u16 = 0,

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
            log.debug("READ NT @{X:04}=0x{X:02}", .{ address, val });
            return val;
        }

        fn fetchAttribute(self: *Self) u8 {
            const v = self.v.asWord();
            const address = 0x23C0 | (v & 0x0C00) | ((v >> 4) & 0x38) | ((v >> 2) & 0x07);
            const val = self.bus.ppu_read(address);
            log.debug("READ AT @{X:04}=0x{X:02}", .{ address, val });
            return val;
        }

        fn fetchPattern(self: *Self, index: u8, bit_plane: u1) u8 {
            const address = self.pattern_base_address | @as(u16, index) << 4 | @as(u16, bit_plane) << 3 | self.v.fine_y_scroll;
            const val = self.bus.ppu_read(address);
            log.debug("READ BG {d}-{s} @{X:04}=0x{X:02}", .{
                index,
                if (bit_plane == 0) "lsb" else "msb",
                address,
                val,
            });
            return val;
        }

        fn clearBackground(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) void {
            if (video == .draw) @memset(pixels, self.frontend.palette[self.palette[0]]);
            @memset(&self.pixel_transparent, true);
        }

        /// Writes every pixel because frontend scanline memory starts undefined and is never read back.
        /// On a skipped frame it only computes `pixel_transparent`.
        fn drawBackground(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) void {
            if (!self.mask.show_background_in_leftmost_8_pixels) {
                if (video == .draw) @memset(pixels[0..8], self.frontend.palette[self.palette[0]]);
                @memset(self.pixel_transparent[0..8], true);
            }

            // A fine X scroll shifts the scanline left by self.x pixels, so 33 tiles overlap it.
            const cell_count: usize = if (self.x == 0) 16 else 17;
            for (0..cell_count) |cell| {
                self.fetch2Tiles(video);
                var from_x: u8 = 0;
                var buffer_index: usize = cell * 16 -| self.x;
                if (cell == 0) {
                    if (self.mask.show_background_in_leftmost_8_pixels) {
                        from_x = self.x;
                    } else {
                        from_x = @as(u8, self.x) + 8;
                        buffer_index = 8;
                    }
                }
                self.drawBg(video, pixels, from_x, buffer_index);
            }
        }

        fn drawBg(self: *Self, comptime video: FrameVideo, pixels: Pixels(video), from_x: u8, buffer_index: usize) void {
            const tile = &self.tile;
            const pattern_offsets: [16]u5 = [16]u5{ 30, 14, 28, 12, 26, 10, 24, 8, 22, 6, 20, 4, 18, 2, 16, 0 };
            // palette indexes of even pixels in a packed form with 2 bits per pixels
            const pattern_even: u32 = (tile.pattern_msb & 0xAAAA) | ((tile.pattern_lsb & 0xAAAA) >> 1);
            // palette indexes of odd pixels in a packed form with 2 bits per pixels
            const pattern_odd: u32 = ((tile.pattern_msb & 0x5555) << 1) | (tile.pattern_lsb & 0x5555);
            const pattern: u32 = pattern_even << 16 | pattern_odd;

            const to_x = @min(16, from_x + (self.pixel_transparent.len - buffer_index));
            for (from_x..to_x, buffer_index..) |pi, bi| {
                const palette_idx = (pattern >> pattern_offsets[pi]) & 3;
                if (video == .draw) pixels[bi] = tile.palettes[pi >> 3][palette_idx];
                self.pixel_transparent[bi] = palette_idx == 0;
            }
        }

        fn fetchTilePalette(self: *Self) [4]Color {
            const attribute = self.fetchAttribute();
            const attribute_shift: u3 = @truncate((self.v.coarse_y_scroll & 2) << 1 | (self.v.coarse_x_scroll & 2));
            const palette_hi: u4 = @truncate(((attribute >> attribute_shift) & 0x03) << 2);
            return .{
                self.frontend.palette[self.palette[0]],
                self.frontend.palette[self.palette[palette_hi | 1]],
                self.frontend.palette[self.palette[palette_hi | 2]],
                self.frontend.palette[self.palette[palette_hi | 3]],
            };
        }

        /// A skipped frame needs no colors, so it does not fetch attributes.
        fn fetch2Tiles(self: *Self, comptime video: FrameVideo) void {
            const palette_left = if (video == .draw) self.fetchTilePalette() else undefined;
            var nametable = self.fetchNametable();
            const pattern_lsb_left: u16 = self.fetchPattern(nametable, 0);
            const pattern_msb_left: u16 = self.fetchPattern(nametable, 1);
            self.incCoarseX();

            const palette_right = if (video == .draw) self.fetchTilePalette() else undefined;
            nametable = self.fetchNametable();
            const pattern_lsb_right: u16 = self.fetchPattern(nametable, 0);
            const pattern_msb_right: u16 = self.fetchPattern(nametable, 1);
            self.incCoarseX();

            self.tile = Tile{
                .palettes = .{ palette_left, palette_right },
                .pattern_lsb = (pattern_lsb_left << 8) | pattern_lsb_right,
                .pattern_msb = (pattern_msb_left << 8) | pattern_msb_right,
            };
        }

        /// Sprite evaluation runs on the previous scanline, so OAM Y holds the first scanline minus one.
        /// Hence no sprite is visible on scanline 0.
        fn evaluateSprites(self: *Self) void {
            self.sprites_count = 0;
            if (self.scanline == 0) return;

            const evaluated_scanline = self.scanline - 1;
            const sprite_height: u16 = if (self.ctrl.sprite_size == ._8x8) 8 else 16;
            for (self.oam, 0..) |sprite, oam_index| {
                if (evaluated_scanline < sprite.y or evaluated_scanline - sprite.y >= sprite_height) continue;
                if (self.sprites_count == self.sprites.len) {
                    // The hardware sprite overflow bug is not reproduced (https://www.nesdev.org/wiki/PPU_sprite_evaluation#Sprite_overflow_bug).
                    self.status.sprite_overflow = 1;
                    return;
                }
                const row: u4 = @intCast(evaluated_scanline - sprite.y);
                self.sprites[self.sprites_count] = self.fetchSpriteRow(sprite, row, oam_index == 0);
                self.sprites_count += 1;
            }
        }

        fn fetchSpriteRow(self: *Self, sprite: Sprite, row: u4, is_sprite_0: bool) EvaluatedSprite {
            const last_row: u4 = if (self.ctrl.sprite_size == ._8x8) 7 else 15;
            const pattern_row = if (sprite.attribue.flip_vertically) last_row - row else row;
            const pattern_table: u1, const tile_index: u8 = switch (self.ctrl.sprite_size) {
                ._8x8 => .{ self.ctrl.sprite_pattern_table_address, @bitCast(sprite.tile) },
                ._8x16 => .{ sprite.tile.bank, @as(u8, sprite.tile.tile_number) << 1 | (pattern_row >> 3) },
            };
            const address = @as(u16, pattern_table) << 12 | @as(u16, tile_index) << 4 | (pattern_row & 7);
            const pattern_lsb = self.bus.ppu_read(address);
            const pattern_msb = self.bus.ppu_read(address + 8);
            const flip = sprite.attribue.flip_horizontally;

            return .{
                .x = sprite.x,
                .palette = sprite.attribue.palette,
                .pattern_lsb = if (flip) @bitReverse(pattern_lsb) else pattern_lsb,
                .pattern_msb = if (flip) @bitReverse(pattern_msb) else pattern_msb,
                .priority = sprite.attribue.priority,
                .is_sprite_0 = is_sprite_0,
            };
        }

        /// Must run after the background of the scanline is drawn, since priority and sprite 0 hit
        /// depend on `pixel_transparent`. On a skipped frame it only checks sprite 0 hit.
        fn drawSprites(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) void {
            const first_visible_x: usize = if (self.mask.show_sprite_in_leftmost_8_pixels) 0 else 8;
            // The opaque pixel of the lowest OAM index sprite wins even when it is behind the
            // background, which hides any higher index sprite at that pixel.
            var is_covered_by_sprite: [256]bool = @splat(false);

            // Sprite 0 has the lowest OAM index, so it is either first or absent.
            const checked_sprites = switch (video) {
                .draw => self.sprites[0..self.sprites_count],
                .skip => self.sprites[0..@intFromBool(self.hasSprite0())],
            };
            for (checked_sprites) |sprite| {
                for (0..8) |column| {
                    const x = @as(usize, sprite.x) + column;
                    if (x >= is_covered_by_sprite.len) break;
                    if (x < first_visible_x or is_covered_by_sprite[x]) continue;

                    const bit: u3 = @intCast(7 - column);
                    const color_index: u2 = @truncate((sprite.pattern_msb >> bit & 1) << 1 | (sprite.pattern_lsb >> bit & 1));
                    if (color_index == 0) continue;

                    is_covered_by_sprite[x] = true;
                    const is_background_opaque = !self.pixel_transparent[x];
                    if (sprite.is_sprite_0 and is_background_opaque and x != 255) {
                        self.status.sprite_0_hit = 1;
                    }
                    if (video == .draw and (sprite.priority == 0 or !is_background_opaque)) {
                        const palette_index = 0x10 | @as(u5, sprite.palette) << 2 | color_index;
                        pixels[x] = self.frontend.palette[self.palette[palette_index]];
                    }
                }
            }
        }

        fn hasSprite0(self: *Self) bool {
            return self.sprites_count > 0 and self.sprites[0].is_sprite_0;
        }

        /// Draws visible scanline `y`, or on a skipped frame computes only what the CPU can observe.
        fn renderScanline(self: *Self, comptime video: FrameVideo, y: u8) void {
            const pixels: Pixels(video) = if (video == .draw) self.frontend.beginScanline(y) else {};
            if (self.renderingEnabled()) {
                self.evaluateSprites();
                // On a skipped frame only sprite 0 hit needs the background, so a scanline without sprite 0 skips it.
                // The scroll update below does not depend on the background fetches. Skipping fetches assumes the
                // mapper does not watch PPU reads, which holds for NROM, UxROM and MMC1 but not for MMC2 or MMC3.
                const needs_background = video == .draw or (self.hasSprite0() and self.mask.enable_sprite_rendering);
                if (needs_background) {
                    if (self.mask.enable_backgroud_rendering) self.drawBackground(video, pixels) else self.clearBackground(video, pixels);
                }
                if (self.mask.enable_sprite_rendering) self.drawSprites(video, pixels);

                self.incY();
                self.v.coarse_x_scroll = self.t.coarse_x_scroll;
                self.v.nametable = (self.v.nametable & 2) | (self.t.nametable & 1);
            } else if (video == .draw) {
                self.clearBackground(video, pixels);
            }
            if (video == .draw) self.frontend.endScanline(y);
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

        pub fn dmaCopy(self: *Self, data: [*]const u8) void {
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

        /// Advances by one or more scanlines. Returns the PPU dots they take and whether the frame ended.
        /// With `video == .skip` visible scanlines write no pixels and request no scanline memory,
        /// but every CPU-visible effect (status flags, NMI, scroll registers) is the same.
        pub fn progress(self: *Self, video: FrameVideo) std.meta.Tuple(&.{ u16, bool }) {
            switch (self.scanline) {
                // visible scanlines
                0...239 => {
                    const y: u8 = @intCast(self.scanline);
                    switch (video) {
                        inline else => |v| self.renderScanline(v, y),
                    }

                    self.scanline += 1;
                    return .{ dots_per_scanline, false };
                },
                // vblank
                240 => {
                    // this should happen on scanline 241, but it's probably fine here
                    self.status.vblank = 1;
                    self.cpu.set_nmi(@intFromBool(self.ctrl.vblank_nmi_enabled));

                    self.scanline = 261;
                    self.odd_frame = !self.odd_frame;
                    return .{ 21 * dots_per_scanline, true };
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
                    const skips_last_dot = self.odd_frame and self.renderingEnabled();
                    return .{ dots_per_scanline - @as(u16, @intFromBool(skips_last_dot)), false };
                },
                else => unreachable,
            }
        }
    };
}

const visible_scanlines = 240;

const FramebufferFrontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),
    frame: [visible_scanlines][256]u8 = @splat(@splat(0)),

    pub fn beginScanline(self: *FramebufferFrontend, y: u8) *[256]u8 {
        return &self.frame[y];
    }

    pub fn endScanline(_: *FramebufferFrontend, _: u8) void {}
};

/// Lends `band_height` lines at a time and flushes a band into `frame` once its last line ends,
/// like an LCD DMA transfer. Flushed bands are poisoned so stale pixels show up in `frame`.
fn BandFrontend(comptime band_height: u8) type {
    return struct {
        const Self = @This();
        const poison = 0xEE;

        palette: [64]u8 = std.simd.iota(u8, 64),
        band: [band_height][256]u8 = @splat(@splat(poison)),
        band_first_y: u8 = 0,
        open_scanline: ?u8 = null,
        frame: [visible_scanlines][256]u8 = @splat(@splat(0)),

        pub fn beginScanline(self: *Self, y: u8) *[256]u8 {
            std.debug.assert(self.open_scanline == null);
            self.open_scanline = y;
            if (y % band_height == 0) self.band_first_y = y;
            return &self.band[y - self.band_first_y];
        }

        pub fn endScanline(self: *Self, y: u8) void {
            std.debug.assert(self.open_scanline == y);
            self.open_scanline = null;
            const band_len = y - self.band_first_y + 1;
            if (band_len == band_height or y == visible_scanlines - 1) {
                @memcpy(self.frame[self.band_first_y..][0..band_len], self.band[0..band_len]);
                self.band = @splat(@splat(poison));
            }
        }
    };
}

fn TestSystem(comptime Frontend: type) type {
    return struct {
        const Self = @This();

        const Bus = struct {
            chr: [0x2000]u8 = @splat(0),
            nametable: [0x400]u8 = @splat(0),

            pub fn ppu_read(self: *Bus, address: u16) u8 {
                return switch (address) {
                    0x0000...0x1FFF => self.chr[address],
                    else => self.nametable[address & 0x3FF],
                };
            }
        };

        const Cpu = struct {
            pub fn set_nmi(_: *Cpu, _: u1) void {}
        };

        const transparent_tile = 0;
        const opaque_tile = 1;
        const backdrop_color = 0x0F;
        const background_color = 0x01;
        const sprite_colors = [_]u6{ 0x21, 0x22 };

        frontend: Frontend = .{},
        bus: Bus = .{},
        cpu: Cpu = .{},
        oam: [256]u8 = @splat(0xFF),
        ppu: PPU(Bus, Cpu, Frontend) = undefined,

        fn init(self: *Self) void {
            self.* = .{};
            self.ppu = .{ .frontend = &self.frontend, .bus = &self.bus, .cpu = &self.cpu };
            @memset(self.bus.chr[opaque_tile * 16 ..][0..8], 0xFF);
            self.ppu.palette[0] = backdrop_color;
            self.ppu.palette[1] = background_color;
            for (sprite_colors, 0..) |color, palette| self.ppu.palette[0x11 + palette * 4] = color;
            self.ppu.write_u8(0x2001, @bitCast(PPUMASK{
                .show_background_in_leftmost_8_pixels = true,
                .show_sprite_in_leftmost_8_pixels = true,
                .enable_backgroud_rendering = true,
                .enable_sprite_rendering = true,
            }));
        }

        fn fillBackgroundTiles(self: *Self, tile_x: usize, tile_y: usize, width: usize, height: usize) void {
            for (tile_y..tile_y + height) |row| {
                @memset(self.bus.nametable[row * 32 + tile_x ..][0..width], opaque_tile);
            }
        }

        fn setSprite(self: *Self, oam_index: usize, x: u8, y: u8, attribute: Sprite.Attribute) void {
            const sprite = Sprite{ .x = x, .y = y, .tile = @bitCast(@as(u8, opaque_tile)), .attribue = attribute };
            self.oam[oam_index * 4 ..][0..4].* = @bitCast(sprite);
        }

        /// Draws a frame. See `runFrame`.
        fn renderFrame(self: *Self) ?u16 {
            return self.runFrame(.draw);
        }

        /// Returns the first scanline after which sprite 0 hit is set, or null.
        fn runFrame(self: *Self, video: FrameVideo) ?u16 {
            self.ppu.dmaCopy(&self.oam);
            var sprite_0_hit_scanline: ?u16 = null;
            while (true) {
                const scanline = self.ppu.scanline;
                _, const is_end_of_frame = self.ppu.progress(video);
                if (is_end_of_frame) return sprite_0_hit_scanline;
                if (sprite_0_hit_scanline == null and self.ppu.status.sprite_0_hit == 1) sprite_0_hit_scanline = scanline;
            }
        }
    };
}

const FramebufferSystem = TestSystem(FramebufferFrontend);

test "sprite 0 hit is set on the first scanline where sprite 0 overlaps an opaque background pixel" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 84, 35, .{});

    try std.testing.expectEqual(@as(?u16, 40), system.renderFrame());
}

test "sprite 0 hit is not set over a transparent background" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 120, 35, .{});
    system.setSprite(1, 84, 35, .{});

    try std.testing.expectEqual(@as(?u16, null), system.renderFrame());
}

test "sprite 0 hit is not set at x=255" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(31, 5, 1, 1);
    system.setSprite(0, 255, 40, .{});

    try std.testing.expectEqual(@as(?u16, null), system.renderFrame());
}

test "sprite 0 hit is not set in the leftmost 8 pixels when they are clipped" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.ppu.write_u8(0x2001, @bitCast(PPUMASK{
        .show_background_in_leftmost_8_pixels = true,
        .enable_backgroud_rendering = true,
        .enable_sprite_rendering = true,
    }));
    system.fillBackgroundTiles(0, 5, 1, 1);
    system.setSprite(0, 0, 40, .{});

    try std.testing.expectEqual(@as(?u16, null), system.renderFrame());
}

test "sprite 0 hit is not set when background rendering is disabled" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.ppu.write_u8(0x2001, @bitCast(PPUMASK{ .enable_sprite_rendering = true }));
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 80, 40, .{});

    try std.testing.expectEqual(@as(?u16, null), system.renderFrame());
    try std.testing.expectEqual(FramebufferSystem.sprite_colors[0], system.frontend.frame[41][80]);
}

test "sprites are drawn one scanline below their OAM Y" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.setSprite(0, 20, 30, .{});
    _ = system.renderFrame();

    const frame = &system.frontend.frame;
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, frame[30][20]);
    try std.testing.expectEqual(FramebufferSystem.sprite_colors[0], frame[31][20]);
    try std.testing.expectEqual(FramebufferSystem.sprite_colors[0], frame[38][27]);
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, frame[39][20]);
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, frame[31][28]);
}

test "behind-background sprite is hidden by opaque background and still hides higher OAM index sprites" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 76, 39, .{ .priority = 1 });
    system.setSprite(1, 76, 39, .{ .palette = 1 });
    _ = system.renderFrame();

    const scanline = &system.frontend.frame[40];
    try std.testing.expectEqual(FramebufferSystem.sprite_colors[0], scanline[76]);
    try std.testing.expectEqual(FramebufferSystem.background_color, scanline[80]);
}

test "only the first 8 sprites of a scanline are drawn and overflow is flagged" {
    var system: FramebufferSystem = undefined;
    system.init();
    for (0..9) |i| system.setSprite(i, @intCast(i * 8), 39, .{});
    _ = system.renderFrame();

    const scanline = &system.frontend.frame[40];
    try std.testing.expectEqual(FramebufferSystem.sprite_colors[0], scanline[63]);
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, scanline[64]);
    try std.testing.expectEqual(@as(u1, 1), system.ppu.status.sprite_overflow);
}

fn renderBusyScene(system: anytype) void {
    system.init();
    system.ppu.write_u8(0x2001, @bitCast(PPUMASK{
        .show_sprite_in_leftmost_8_pixels = true,
        .enable_backgroud_rendering = true,
        .enable_sprite_rendering = true,
    }));
    system.ppu.write_u8(0x2005, 3);
    system.ppu.write_u8(0x2005, 0);
    system.ppu.palette[5] = 0x16;
    system.bus.nametable[0x3C0 + 9] = 0b01_01_01_01;
    system.fillBackgroundTiles(0, 3, 32, 2);
    system.fillBackgroundTiles(4, 10, 9, 12);
    system.fillBackgroundTiles(30, 25, 2, 4);
    system.setSprite(0, 0, 20, .{});
    system.setSprite(1, 40, 85, .{ .priority = 1, .palette = 1 });
    system.setSprite(2, 250, 230, .{ .flip_horizontally = true });
    _ = system.renderFrame();
}

test "a frontend lending 8-line bands receives the same frame as one with a full framebuffer" {
    var full: FramebufferSystem = undefined;
    renderBusyScene(&full);
    var banded: TestSystem(BandFrontend(8)) = undefined;
    renderBusyScene(&banded);

    try std.testing.expectEqual(FramebufferSystem.background_color, full.frontend.frame[24][100]);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&full.frontend.frame), std.mem.asBytes(&banded.frontend.frame));
}

test "a band height that does not divide the frame still flushes the last partial band" {
    var full: FramebufferSystem = undefined;
    renderBusyScene(&full);
    var banded: TestSystem(BandFrontend(7)) = undefined;
    renderBusyScene(&banded);

    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&full.frontend.frame), std.mem.asBytes(&banded.frontend.frame));
}

test "every scanline of a frame with rendering disabled shows the backdrop color" {
    var system: TestSystem(BandFrontend(16)) = undefined;
    system.init();
    system.ppu.write_u8(0x2001, 0);
    _ = system.renderFrame();

    const backdrop_frame: [visible_scanlines][256]u8 = @splat(@splat(FramebufferSystem.backdrop_color));
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&backdrop_frame), std.mem.asBytes(&system.frontend.frame));
}

/// Fails the test if the PPU asks it for scanline memory.
const NoScanlineFrontend = struct {
    palette: [64]u8 = std.simd.iota(u8, 64),

    pub fn beginScanline(_: *NoScanlineFrontend, y: u8) *[256]u8 {
        std.debug.panic("a skipped frame requested scanline {d}", .{y});
    }

    pub fn endScanline(_: *NoScanlineFrontend, y: u8) void {
        std.debug.panic("a skipped frame ended scanline {d}", .{y});
    }
};

test "a skipped frame writes no pixels and requests no scanline memory" {
    var system: TestSystem(NoScanlineFrontend) = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 84, 35, .{});

    _ = system.runFrame(.skip);
}

test "sprite 0 hit is set on the same scanline whether the frame is drawn or skipped" {
    const Scene = struct {
        x: u8,
        y: u8,
        mask: PPUMASK = .{
            .show_background_in_leftmost_8_pixels = true,
            .show_sprite_in_leftmost_8_pixels = true,
            .enable_backgroud_rendering = true,
            .enable_sprite_rendering = true,
        },
        fine_x_scroll: u8 = 0,
    };
    const scenes = [_]Scene{
        .{ .x = 84, .y = 35 },
        .{ .x = 120, .y = 35 },
        .{ .x = 255, .y = 40 },
        .{ .x = 0, .y = 40, .mask = .{ .show_background_in_leftmost_8_pixels = true, .enable_backgroud_rendering = true, .enable_sprite_rendering = true } },
        .{ .x = 80, .y = 40, .mask = .{ .enable_sprite_rendering = true } },
        .{ .x = 78, .y = 36, .fine_x_scroll = 5 },
        .{ .x = 0, .y = 26 },
    };
    var hit_count: usize = 0;
    for (scenes) |scene| {
        var drawn: FramebufferSystem = undefined;
        var skipped: TestSystem(NoScanlineFrontend) = undefined;
        inline for (.{ &drawn, &skipped }) |system| {
            system.init();
            system.ppu.write_u8(0x2001, @bitCast(scene.mask));
            system.ppu.write_u8(0x2005, scene.fine_x_scroll);
            system.ppu.write_u8(0x2005, 0);
            system.fillBackgroundTiles(10, 5, 1, 1);
            system.fillBackgroundTiles(0, 3, 1, 1);
            system.fillBackgroundTiles(31, 5, 1, 1);
            system.setSprite(0, scene.x, scene.y, .{});
            for (1..10) |i| system.setSprite(i, @intCast(i * 8), scene.y, .{});
        }

        const drawn_hit = drawn.runFrame(.draw);
        const skipped_hit = skipped.runFrame(.skip);

        try std.testing.expectEqual(drawn_hit, skipped_hit);
        if (drawn_hit != null) hit_count += 1;
        try std.testing.expectEqual(drawn.ppu.status, skipped.ppu.status);
        try std.testing.expectEqual(drawn.ppu.v, skipped.ppu.v);
        try std.testing.expectEqual(drawn.ppu.t, skipped.ppu.t);
    }
    try std.testing.expect(hit_count >= 3);
}
