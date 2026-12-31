const std = @import("std");
const frontend_contract = @import("./frontend.zig");
const FrameVideo = frontend_contract.FrameVideo;
const ppu_memory = @import("./mapper/ppu_memory.zig");
const PpuMemory = ppu_memory.PpuMemory;
const Screenshot = @import("./save_file.zig").Screenshot;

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

    inline fn setHighByte(self: *VRAMADDR, value: u8) void {
        self.* = @bitCast((@as(u16, @bitCast(self.*)) & 0x00FF) | (@as(u16, value) << 8));
    }
    inline fn setLowByte(self: *VRAMADDR, value: u8) void {
        self.* = @bitCast((@as(u16, @bitCast(self.*)) & 0xFF00) | value);
    }
};

pub const dots_per_cpu_cycle = 3;
const dots_per_scanline = 341;
const first_vblank_scanline = 241;
const last_scanline_before_vblank = first_vblank_scanline - 1;
const pre_render_scanline = 261;
/// Dot of a visible scanline by which `v` has moved to the next scanline.
const scroll_update_dot = 257;
/// Dot at which the sprite pattern fetches clock the scanline counter of the mapper. This holds when the background uses
/// the pattern table at $0000 and the sprites use the one at $1000.
const scanline_counter_dot = 260;
/// Last dot of the pre-render scanline at which the PPU copies the vertical scroll from `t` to `v`. The horizontal
/// scroll is copied at the same time, although the hardware copies it at dot 257, because that saves one step.
const scroll_reload_dot = 304;
/// An instruction with absolute addressing accesses a PPU register in its fourth cycle. The CPU runs whole
/// instructions, so an event that a register read can observe applies to those that start this many dots before it.
const register_access_delay_dots = 3 * dots_per_cpu_cycle;
/// A fine X scroll shifts the scanline left, so 33 tiles overlap its 256 pixels.
const tiles_per_scanline = 33;

/// Part of a scanline during which the PPU state visible to the CPU does not change by itself.
pub const Step = struct {
    /// Dot of the current scanline up to which the CPU runs before the next step.
    end_dot: u16,
    completes: enum { nothing, scanline, frame },
};

pub fn PPU(
    comptime Bus: type,
    comptime Cpu: type,
    comptime Frontend: type,
) type {
    return struct {
        const Self = @This();
        const Color: type = frontend_contract.Color(Frontend);
        const visible_scanline_range = frontend_contract.visibleScanlineRange(Frontend);

        fn Pixel(comptime video: FrameVideo) type {
            return switch (video) {
                .draw => Color,
                .capture => u8,
                .skip => void,
            };
        }

        /// Memory of a drawn or captured scanline. A skipped one has none.
        fn Pixels(comptime video: FrameVideo) type {
            return if (video == .skip) void else *[256]Pixel(video);
        }

        frontend: *Frontend,
        /// Receives the scanlines of a captured frame.
        screenshot: ?*Screenshot = null,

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

        latch: u8 = 0,
        ppudata_read_latch: u8 = 0,

        scanline: u16 = pre_render_scanline,
        odd_frame: bool = false,
        next_event: enum { scanline_start, sprite_0_hit, scroll_update, scanline_counter, scroll_reload, delayed_irq, vblank_flag } = .scanline_start,
        /// Set while the mapper delays the IRQ of the current scanline.
        irq_delay_cycles: ?u8 = null,

        /// One bit per background pixel of the scanline, most significant bit first, set where the pixel is opaque.
        /// It starts `x` pixels left of the scanline.
        background_opacity: [tiles_per_scanline]u8 = @splat(0),

        bus: *Bus,
        cpu: *Cpu,

        /// Whether the PPU has completed a frame and not started the next one.
        pub fn isBetweenFrames(self: *const Self) bool {
            return self.scanline == pre_render_scanline and self.next_event == .scanline_start;
        }

        /// Valid between two frames only. It leaves out the position in the frame and the data of the current scanline.
        pub fn transferState(self: *Self, stream: anytype) !void {
            try stream.values(.{
                &self.v,
                &self.t,
                &self.x,
                &self.w,
                &self.ctrl,
                &self.mask,
                &self.status,
                &self.oamaddr,
                &self.oam,
                &self.palette,
                &self.latch,
                &self.ppudata_read_latch,
                &self.odd_frame,
            });
        }

        inline fn oamBytes(self: *Self) [*]u8 {
            return @ptrCast(&self.oam);
        }

        inline fn mapPaletteAddress(address: u16) u5 {
            if (address & 0x0003 != 0) {
                return @truncate(address & 0x001F); // Mirroring of $3F00-$3F1F in $3F00-$3FFF
            }
            return @truncate(address & 0x000F); // $3F1{0,4,8,C} are mirrors of $3F0{0,4,8,C}
        }

        inline fn isPaletteAddress(address: u16) bool {
            return address & 0xFF00 == 0x3F00;
        }

        inline fn writeVram(self: *Self, address: u16, value: u8) void {
            if (isPaletteAddress(address)) {
                self.palette[mapPaletteAddress(address)] = @truncate(value);
            } else {
                self.bus.ppuMemory().write(address, value);
            }
        }

        fn vramAddress(self: *Self) u16 {
            return @bitCast(self.v);
        }

        fn incVramAddress(self: *Self) void {
            const inc: u16 = if (self.ctrl.vram_address_increment == 0) 1 else 32;
            self.v = @bitCast(self.vramAddress() +% inc);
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

        inline fn pixel(self: *const Self, comptime video: FrameVideo, palette_index: usize) Pixel(video) {
            const color_index = self.palette[palette_index];
            return if (video == .capture) color_index else self.frontend.palette[color_index];
        }

        fn clearBackground(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) void {
            if (video != .skip) @memset(pixels, self.pixel(video, 0));
            self.background_opacity = @splat(0);
        }

        /// Writes every pixel because frontend scanline memory starts undefined and is never read back.
        /// On a skipped scanline it only computes `background_opacity`.
        /// Inlined into `Nes.runScanline`, the tile loop runs out of registers on Xtensa.
        noinline fn drawBackground(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) void {
            const memory = self.bus.ppuMemory();
            const row = self.v;
            const palettes = if (video != .skip) self.backgroundPalettes(video) else {};
            const fine_x: usize = self.x;
            // The first and last tiles can overhang the scanline.
            var edge_tiles: [2][8]Pixel(video) = undefined;

            const pattern_windows = memory.patternTableWindows(self.ctrl.background_pattern_table_address);
            const tile_row_offset = @as(u10, row.coarse_y_scroll) << 5;
            const attribute_row_offset = 0x3C0 | @as(u10, row.coarse_y_scroll >> 2) << 3;
            var nametable = memory.nametable(row.nametable);
            var coarse_x = row.coarse_x_scroll;
            for (&self.background_opacity, 0..) |*opacity, column| {
                const tile_index = nametable[tile_row_offset | coarse_x];
                const pattern_offset = @as(u12, tile_index) << 4 | row.fine_y_scroll;
                const pattern_window = pattern_windows[pattern_offset / ppu_memory.chr_window_size];
                const window_offset = pattern_offset % ppu_memory.chr_window_size;
                const pattern_lsb = pattern_window[window_offset];
                const pattern_msb = pattern_window[window_offset | 8];
                opacity.* = pattern_lsb | pattern_msb;

                if (video != .skip) {
                    const tile_pixels = switch (column) {
                        0 => &edge_tiles[0],
                        tiles_per_scanline - 1 => &edge_tiles[1],
                        else => pixels[column * 8 - fine_x ..][0..8],
                    };
                    const attribute = nametable[attribute_row_offset | coarse_x >> 2];
                    const attribute_shift: u3 = @intCast((row.coarse_y_scroll & 2) << 1 | (coarse_x & 2));
                    const palette_index: u2 = @truncate(attribute >> attribute_shift);
                    drawTile(Pixel(video), tile_pixels, &palettes[palette_index], pattern_lsb, pattern_msb);
                }

                coarse_x +%= 1;
                if (coarse_x == 0) nametable = memory.nametable(row.nametable ^ 1);
            }

            if (video != .skip) {
                @memcpy(pixels[0 .. 8 - fine_x], edge_tiles[0][fine_x..]);
                @memcpy(pixels[256 - fine_x ..], edge_tiles[1][0..fine_x]);
            }
            if (!self.mask.show_background_in_leftmost_8_pixels) {
                if (video != .skip) @memset(pixels[0..8], palettes[0][0]);
                self.background_opacity[0] = 0;
                self.background_opacity[1] &= @as(u8, 0xFF) >> self.x;
            }
        }

        fn backgroundPalettes(self: *Self, comptime video: FrameVideo) [4][4]Pixel(video) {
            var palettes: [4][4]Pixel(video) = undefined;
            for (&palettes, 0..) |*colors, palette_index| {
                colors[0] = self.pixel(video, 0);
                for (colors[1..], 1..) |*color, color_index| {
                    color.* = self.pixel(video, palette_index * 4 + color_index);
                }
            }
            return palettes;
        }

        inline fn drawTile(comptime Value: type, pixels: *[8]Value, palette: *const [4]Value, pattern_lsb: u8, pattern_msb: u8) void {
            // Blank tiles are common enough for a separate path to save time.
            if (pattern_lsb | pattern_msb == 0) {
                inline for (pixels) |*value| value.* = palette[0];
                return;
            }
            // Color indices of the even and odd pixels, packed with 2 bits per pixel.
            const even: u32 = (pattern_msb & 0xAA) | (pattern_lsb & 0xAA) >> 1;
            const odd: u32 = (pattern_msb & 0x55) << 1 | (pattern_lsb & 0x55);
            inline for (0..4) |pair| {
                const shift = 6 - 2 * pair;
                pixels[2 * pair] = palette[even >> shift & 3];
                pixels[2 * pair + 1] = palette[odd >> shift & 3];
            }
        }

        fn isBackgroundOpaque(self: *const Self, x: usize) bool {
            const position = x + self.x;
            const bit: u3 = @intCast(7 - position % 8);
            return self.background_opacity[position / 8] >> bit & 1 == 1;
        }

        /// Sprite evaluation runs on the previous scanline, so OAM Y holds the first scanline minus one.
        /// Hence no sprite is visible on scanline 0.
        fn evaluateSprites(self: *Self) void {
            self.sprites_count = 0;
            if (self.scanline == 0) return;

            const evaluated_scanline: u32 = self.scanline - 1;
            const sprite_height: u32 = if (self.ctrl.sprite_size == ._8x8) 8 else 16;
            // Iterating by value would copy OAM to the stack on every scanline.
            for (&self.oam, 0..) |*sprite, oam_index| {
                // A sprite below the scanline wraps around to a row past its height.
                const row = evaluated_scanline -% sprite.y;
                if (row >= sprite_height) continue;
                if (self.sprites_count == self.sprites.len) {
                    // The hardware sprite overflow bug is not reproduced (https://www.nesdev.org/wiki/PPU_sprite_evaluation#Sprite_overflow_bug).
                    self.status.sprite_overflow = 1;
                    return;
                }
                self.sprites[self.sprites_count] = self.fetchSpriteRow(sprite.*, @intCast(row), oam_index == 0);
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
            const memory = self.bus.ppuMemory();
            const pattern_lsb = memory.read(address);
            const pattern_msb = memory.read(address + 8);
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
        /// depend on `background_opacity`. On a skipped scanline it only checks sprite 0 hit.
        /// Returns the X position of the first sprite 0 hit.
        fn drawSprites(self: *Self, comptime video: FrameVideo, pixels: Pixels(video)) ?u8 {
            var sprite_0_hit_x: ?u8 = null;
            const first_visible_x: usize = if (self.mask.show_sprite_in_leftmost_8_pixels) 0 else 8;
            // The opaque pixel of the lowest OAM index sprite wins even when it is behind the
            // background, which hides any higher index sprite at that pixel.
            var is_covered_by_sprite: [256]bool = @splat(false);

            // Sprite 0 has the lowest OAM index, so it is either first or absent.
            const checked_sprites = switch (video) {
                .draw, .capture => self.sprites[0..self.sprites_count],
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
                    const is_background_opaque = self.isBackgroundOpaque(x);
                    if (sprite.is_sprite_0 and is_background_opaque and x != 255 and sprite_0_hit_x == null) {
                        sprite_0_hit_x = @intCast(x);
                    }
                    if (video != .skip and (sprite.priority == 0 or !is_background_opaque)) {
                        const palette_index = 0x10 | @as(u5, sprite.palette) << 2 | color_index;
                        pixels[x] = self.pixel(video, palette_index);
                    }
                }
            }
            return sprite_0_hit_x;
        }

        fn hasSprite0(self: *Self) bool {
            return self.sprites_count > 0 and self.sprites[0].is_sprite_0;
        }

        /// Draws or captures scanline `y`, or on a skipped scanline computes only what the CPU can observe.
        /// Returns the X position of the first sprite 0 hit.
        fn renderScanline(self: *Self, comptime video: FrameVideo, y: u8) ?u8 {
            var sprite_0_hit_x: ?u8 = null;
            const pixels: Pixels(video) = switch (video) {
                .draw => self.frontend.beginScanline(y),
                .capture => &self.screenshot.?[y],
                .skip => {},
            };
            if (self.renderingEnabled()) {
                self.evaluateSprites();
                // On a skipped scanline only sprite 0 hit needs the background, so one without sprite 0 skips it.
                // `updateScroll` does not depend on the background fetches. Skipping fetches assumes the
                // mapper does not watch the fetched addresses, unlike MMC2.
                // MMC3 watches them, but the `scanline_counter` event stands in for that.
                const needs_background = video != .skip or (self.hasSprite0() and self.mask.enable_sprite_rendering);
                if (needs_background) {
                    if (self.mask.enable_backgroud_rendering) self.drawBackground(video, pixels) else self.clearBackground(video, pixels);
                }
                if (self.mask.enable_sprite_rendering) sprite_0_hit_x = self.drawSprites(video, pixels);
            } else if (video != .skip) {
                self.clearBackground(video, pixels);
            }
            if (video == .draw) self.frontend.endScanline(y);
            return sprite_0_hit_x;
        }

        /// Moves `v` from the end of a visible scanline to the start of the next one.
        fn updateScroll(self: *Self) void {
            self.incY();
            self.v.coarse_x_scroll = self.t.coarse_x_scroll;
            self.v.nametable = (self.v.nametable & 2) | (self.t.nametable & 1);
        }

        fn renderingEnabled(self: *Self) bool {
            return self.mask.enable_backgroud_rendering or self.mask.enable_sprite_rendering;
        }

        /// Must run after every change to the VBlank flag or to the NMI enable flag.
        fn updateNmiLine(self: *Self) void {
            self.cpu.set_nmi(self.status.vblank & @intFromBool(self.ctrl.vblank_nmi_enabled));
        }

        pub inline fn read_u8(self: *Self, address: u16) u8 {
            switch (address & 0x0007) {
                2 => {
                    self.latch = @as(u8, @bitCast(self.status)) & 0xE0;
                    self.w = 0;
                    self.status.vblank = 0;
                    self.updateNmiLine();
                    return self.latch;
                },
                4 => {
                    self.latch = self.oamBytes()[self.oamaddr];
                    return self.latch;
                },
                7 => {
                    const vram_address = self.vramAddress();
                    const buffered = self.ppudata_read_latch;
                    // Palette addresses fill the buffer too, with the nametable byte that the memory map mirrors there.
                    self.ppudata_read_latch = self.bus.ppuMemory().read(vram_address);
                    self.incVramAddress();
                    if (isPaletteAddress(vram_address)) return self.palette[mapPaletteAddress(vram_address)];
                    return buffered;
                },
                else => return self.latch,
            }
        }

        /// Copies the 256 bytes of `data` to OAM, starting at the OAM address and wrapping at the end of OAM.
        pub fn dmaCopy(self: *Self, data: [*]const u8) void {
            const oam = self.oamBytes();
            // Games almost always start at address 0, where one copy of a fixed size is enough.
            if (self.oamaddr == 0) {
                @memcpy(oam[0..256], data[0..256]);
                return;
            }
            const bytes_before_wrap = 256 - @as(usize, self.oamaddr);
            @memcpy(oam[self.oamaddr..256], data[0..bytes_before_wrap]);
            @memcpy(oam[0..self.oamaddr], data[bytes_before_wrap..256]);
        }

        pub inline fn write_u8(self: *Self, address: u16, value: u8) void {
            switch (address & 0x0007) {
                // 0x2000 PPUCTRL write
                0 => {
                    self.ctrl = @bitCast(value);
                    self.t.nametable = self.ctrl.base_nametable_address;
                    self.updateNmiLine();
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
                    self.writeVram(self.vramAddress(), value);
                    self.incVramAddress();
                },
                else => unreachable,
            }
        }

        /// Applies the next PPU event and returns the step up to the one after it.
        /// With `video == .skip`, or outside `visible_scanline_range` with `video == .draw`, scanlines write no pixels and
        /// request no scanline memory, but every CPU-visible effect (status flags, NMI, scroll registers) is the same.
        pub fn progress(self: *Self, video: FrameVideo) Step {
            switch (self.next_event) {
                .scanline_start => return self.startScanline(video),
                .sprite_0_hit => {
                    self.status.sprite_0_hit = 1;
                    return self.stepToScrollUpdate();
                },
                .scroll_update => {
                    if (self.renderingEnabled()) self.updateScroll();
                    return self.stepToScanlineCounter();
                },
                .scanline_counter => {
                    self.irq_delay_cycles = if (self.renderingEnabled()) self.bus.clockScanlineCounter() else null;
                    return if (self.scanline == pre_render_scanline) self.stepToScrollReload() else self.stepToDelayedIrqOrFinish();
                },
                .scroll_reload => {
                    if (self.renderingEnabled()) self.v = self.t;
                    return self.stepToDelayedIrqOrFinish();
                },
                .delayed_irq => {
                    self.bus.endIrqDelay();
                    return self.finishRenderingScanline();
                },
                .vblank_flag => {
                    self.status.vblank = 1;
                    return self.finishBlankScanline();
                },
            }
        }

        fn stepToScanlineCounter(self: *Self) Step {
            self.next_event = .scanline_counter;
            return .{ .end_dot = scanline_counter_dot, .completes = .nothing };
        }

        fn stepToScrollReload(self: *Self) Step {
            self.next_event = .scroll_reload;
            return .{ .end_dot = scroll_reload_dot - register_access_delay_dots, .completes = .nothing };
        }

        fn stepToDelayedIrqOrFinish(self: *Self) Step {
            const delay_cycles = self.irq_delay_cycles orelse return self.finishRenderingScanline();
            self.next_event = .delayed_irq;
            return .{ .end_dot = scanline_counter_dot + @as(u16, delay_cycles) * dots_per_cpu_cycle, .completes = .nothing };
        }

        /// Completes a visible scanline or the pre-render scanline.
        fn finishRenderingScanline(self: *Self) Step {
            self.next_event = .scanline_start;
            const is_pre_render = self.scanline == pre_render_scanline;
            const skips_last_dot = is_pre_render and self.odd_frame and self.renderingEnabled();
            self.scanline = if (is_pre_render) 0 else self.scanline + 1;
            return .{ .end_dot = dots_per_scanline - @as(u16, @intFromBool(skips_last_dot)), .completes = .scanline };
        }

        /// Completes a scanline between the last visible one and the pre-render scanline.
        fn finishBlankScanline(self: *Self) Step {
            self.next_event = .scanline_start;
            self.scanline += 1;
            return .{ .end_dot = dots_per_scanline, .completes = if (self.scanline == pre_render_scanline) .frame else .scanline };
        }

        /// The flag is set before the NMI, so that the instruction in progress at the start of VBlank can read it. Bomberman
        /// polls the flag with NMI enabled and hangs if its NMI handler, which clears the flag, always runs first.
        fn stepToVblankFlag(self: *Self) Step {
            self.next_event = .vblank_flag;
            return .{ .end_dot = dots_per_scanline - register_access_delay_dots, .completes = .nothing };
        }

        fn startVblank(self: *Self) void {
            // The NMI is requested even if the last instruction has already read and cleared the flag.
            self.cpu.set_nmi(@intFromBool(self.ctrl.vblank_nmi_enabled));
            self.updateNmiLine();
            self.odd_frame = !self.odd_frame;
        }

        fn stepToSprite0Hit(self: *Self, x: u8) Step {
            self.next_event = .sprite_0_hit;
            const pixel_dot = @as(u16, x) + 1;
            return .{ .end_dot = pixel_dot -| register_access_delay_dots, .completes = .nothing };
        }

        fn stepToScrollUpdate(self: *Self) Step {
            self.next_event = .scroll_update;
            return .{ .end_dot = scroll_update_dot - register_access_delay_dots, .completes = .nothing };
        }

        fn startScanline(self: *Self, video: FrameVideo) Step {
            switch (self.scanline) {
                // visible scanlines
                0...239 => {
                    const y: u8 = @intCast(self.scanline);
                    const scanline_video: FrameVideo = if (video == .capture or visible_scanline_range.contains(y)) video else .skip;
                    const sprite_0_hit_x = switch (scanline_video) {
                        // Out of line because captures are rare and this function is on the hot path of every frame.
                        .capture => @call(.never_inline, renderScanline, .{ self, .capture, y }),
                        inline else => |v| self.renderScanline(v, y),
                    };
                    if (self.status.sprite_0_hit == 0) {
                        if (sprite_0_hit_x) |x| return self.stepToSprite0Hit(x);
                    }
                    return self.stepToScrollUpdate();
                },
                last_scanline_before_vblank => return self.stepToVblankFlag(),
                first_vblank_scanline...pre_render_scanline - 1 => {
                    if (self.scanline == first_vblank_scanline) self.startVblank();
                    return self.finishBlankScanline();
                },
                pre_render_scanline => {
                    self.status.vblank = 0;
                    self.status.sprite_0_hit = 0;
                    self.status.sprite_overflow = 0;
                    self.updateNmiLine();
                    return self.stepToScanlineCounter();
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
            chr: [ppu_memory.chr_size]u8 = @splat(0),
            vram: [ppu_memory.vram_size]u8 = @splat(0),
            memory: PpuMemory = undefined,

            pub fn ppuMemory(self: *Bus) *PpuMemory {
                return &self.memory;
            }

            pub fn clockScanlineCounter(_: *Bus) ?u8 {
                return null;
            }

            pub fn endIrqDelay(_: *Bus) void {}
        };

        const Cpu = struct {
            nmi: u1 = 0,

            pub fn set_nmi(self: *Cpu, value: u1) void {
                self.nmi = value;
            }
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
            self.bus.memory = .init(&.{}, &self.bus.chr, &self.bus.vram, .vertical);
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
                @memset(self.bus.vram[row * 32 + tile_x ..][0..width], opaque_tile);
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

        fn startScanline(self: *Self, scanline: u16) Step {
            while (true) {
                const starts_scanline = self.ppu.next_event == .scanline_start and self.ppu.scanline == scanline;
                const step = self.ppu.progress(.draw);
                if (starts_scanline) return step;
            }
        }

        fn writeScroll(self: *Self, x: u8, y: u8) void {
            self.ppu.write_u8(0x2005, x);
            self.ppu.write_u8(0x2005, y);
        }

        fn writeVramAddress(self: *Self, address: u16) void {
            self.ppu.write_u8(0x2006, @intCast(address >> 8));
            self.ppu.write_u8(0x2006, @truncate(address));
        }

        fn writeVram(self: *Self, address: u16, value: u8) void {
            self.writeVramAddress(address);
            self.ppu.write_u8(0x2007, value);
        }

        /// Returns the first scanline on which sprite 0 hit is set, or null.
        fn runFrame(self: *Self, video: FrameVideo) ?u16 {
            self.ppu.dmaCopy(&self.oam);
            var sprite_0_hit_scanline: ?u16 = null;
            while (true) {
                const scanline = self.ppu.scanline;
                if (self.ppu.progress(video).completes == .frame) return sprite_0_hit_scanline;
                if (sprite_0_hit_scanline == null and self.ppu.status.sprite_0_hit == 1) sprite_0_hit_scanline = scanline;
            }
        }
    };
}

const FramebufferSystem = TestSystem(FramebufferFrontend);

test "$2007 reads pattern tables and nametables through the read buffer" {
    var system: FramebufferSystem = undefined;
    system.init();
    const cases = [_]struct { written: u16, read: u16, value: u8 }{
        .{ .written = 0x1234, .read = 0x1234, .value = 0x5A },
        .{ .written = 0x2005, .read = 0x2805, .value = 0x6B },
    };

    for (cases) |case| {
        system.writeVram(case.written, case.value);
    }
    for (cases) |case| {
        system.writeVramAddress(case.read);
        _ = system.ppu.read_u8(0x2007);
        try std.testing.expectEqual(case.value, system.ppu.read_u8(0x2007));
    }
}

test "$2007 returns mirrored palette entries at once and buffers the nametable byte under them" {
    var system: FramebufferSystem = undefined;
    system.init();
    const cases = [_]struct { written: u16, read: u16, color: u8, nametable: u16, nametable_byte: u8 }{
        .{ .written = 0x3F10, .read = 0x3F00, .color = 0x2C, .nametable = 0x2F00, .nametable_byte = 0x5A },
        .{ .written = 0x3F11, .read = 0x3FF1, .color = 0x1D, .nametable = 0x2FF1, .nametable_byte = 0x6B },
    };

    for (cases) |case| {
        system.writeVram(case.written, case.color);
        system.writeVram(case.nametable, case.nametable_byte);
    }
    for (cases) |case| {
        system.writeVramAddress(case.read);
        try std.testing.expectEqual(case.color, system.ppu.read_u8(0x2007));
        system.writeVramAddress(0x2000);
        try std.testing.expectEqual(case.nametable_byte, system.ppu.read_u8(0x2007));
    }
}

test "$2007 palette reads advance the VRAM address by 1 or 32" {
    var system: FramebufferSystem = undefined;
    system.init();
    // Palette mirroring hides a step of 32, so the bytes buffered by the second read tell the addresses apart.
    system.writeVram(0x2F02, 0x5A);
    system.writeVram(0x2F21, 0x6B);

    for ([_]struct { increment: u1, buffered: u8 }{
        .{ .increment = 0, .buffered = 0x5A },
        .{ .increment = 1, .buffered = 0x6B },
    }) |case| {
        system.ppu.write_u8(0x2000, @bitCast(PPUCTRL{ .vram_address_increment = case.increment }));
        system.writeVramAddress(0x3F01);
        _ = system.ppu.read_u8(0x2007);
        _ = system.ppu.read_u8(0x2007);
        system.writeVramAddress(0x2000);
        try std.testing.expectEqual(case.buffered, system.ppu.read_u8(0x2007));
    }
}

test "$2004 returns the byte at the OAM address and does not advance the address" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.ppu.write_u8(0x2003, 0x41);
    system.ppu.write_u8(0x2004, 0x5A);
    system.ppu.write_u8(0x2004, 0x6B);

    system.ppu.write_u8(0x2003, 0x41);

    try std.testing.expectEqual(0x5A, system.ppu.read_u8(0x2004));
    try std.testing.expectEqual(0x5A, system.ppu.read_u8(0x2004));
}

test "OAM DMA starts at the OAM address, wraps at the end of OAM and keeps the address" {
    var system: FramebufferSystem = undefined;
    system.init();
    for (&system.oam, 0..) |*byte, index| byte.* = @intCast(index);
    system.ppu.write_u8(0x2003, 0xFE);

    system.ppu.dmaCopy(&system.oam);

    try std.testing.expectEqual(0x00, system.ppu.read_u8(0x2004));
    for ([_]struct { address: u8, value: u8 }{
        .{ .address = 0xFF, .value = 0x01 },
        .{ .address = 0x00, .value = 0x02 },
        .{ .address = 0xFD, .value = 0xFF },
    }) |case| {
        system.ppu.write_u8(0x2003, case.address);
        try std.testing.expectEqual(case.value, system.ppu.read_u8(0x2004));
    }
}

test "enabling NMI through $2000 during VBlank raises the NMI line" {
    var system: FramebufferSystem = undefined;
    system.init();
    _ = system.startScanline(241);
    try std.testing.expectEqual(0, system.cpu.nmi);

    system.ppu.write_u8(0x2000, @bitCast(PPUCTRL{ .vblank_nmi_enabled = true }));

    try std.testing.expectEqual(1, system.cpu.nmi);
}

test "the VBlank flag is set just before the NMI of scanline 241, and VBlank lasts 20 scanlines" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.ppu.write_u8(0x2000, @bitCast(PPUCTRL{ .vblank_nmi_enabled = true }));

    _ = system.startScanline(240);
    try std.testing.expectEqual(0, system.ppu.status.vblank);
    try std.testing.expectEqual(0, system.cpu.nmi);

    _ = system.ppu.progress(.draw);
    try std.testing.expectEqual(1, system.ppu.status.vblank);
    try std.testing.expectEqual(0, system.cpu.nmi);

    var vblank_scanlines: usize = 0;
    _ = system.ppu.progress(.draw);
    while (system.ppu.status.vblank == 1) : (vblank_scanlines += 1) {
        try std.testing.expectEqual(1, system.cpu.nmi);
        _ = system.ppu.progress(.draw);
    }
    try std.testing.expectEqual(20, vblank_scanlines);
}

test "reading $2002, disabling NMI and reaching the pre-render scanline each lower the NMI line" {
    const Cause = enum { status_read, nmi_disabled, pre_render };
    for (std.enums.values(Cause)) |cause| {
        var system: FramebufferSystem = undefined;
        system.init();
        system.ppu.write_u8(0x2000, @bitCast(PPUCTRL{ .vblank_nmi_enabled = true }));
        _ = system.startScanline(241);
        try std.testing.expectEqual(1, system.cpu.nmi);

        switch (cause) {
            .status_read => _ = system.ppu.read_u8(0x2002),
            .nmi_disabled => system.ppu.write_u8(0x2000, 0),
            .pre_render => _ = system.startScanline(261),
        }

        try std.testing.expectEqual(0, system.cpu.nmi);
    }
}

test "sprite 0 hit is set on the first scanline where sprite 0 overlaps an opaque background pixel" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 84, 35, .{});

    try std.testing.expectEqual(@as(?u16, 40), system.renderFrame());
}

test "sprite 0 hit is set when the PPU reaches the first overlapping pixel" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 5, 1, 1);
    system.setSprite(0, 76, 39, .{});
    system.ppu.dmaCopy(&system.oam);

    const step_before_hit = system.startScanline(40);
    try std.testing.expectEqual(80 + 1 - register_access_delay_dots, step_before_hit.end_dot);
    try std.testing.expectEqual(0, system.ppu.status.sprite_0_hit);

    _ = system.ppu.progress(.draw);
    try std.testing.expectEqual(1, system.ppu.status.sprite_0_hit);
}

test "a scroll written before the end of a visible scanline moves the whole next scanline" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 0, 1, 30);
    _ = system.startScanline(40);
    system.writeScroll(19, 0);
    _ = system.renderFrame();

    const backdrop: [8]u8 = @splat(FramebufferSystem.backdrop_color);
    const background: [8]u8 = @splat(FramebufferSystem.background_color);
    const frame = &system.frontend.frame;
    try std.testing.expectEqualSlices(u8, &(backdrop ++ background ++ backdrop), frame[40][72..96]);
    try std.testing.expectEqualSlices(u8, &(backdrop ++ background ++ backdrop), frame[41][53..77]);
}

test "rendering enabled during the pre-render scanline starts the frame at the scroll position" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(0, 2, 32, 1);
    const rendering_mask: u8 = @bitCast(system.ppu.mask);
    system.ppu.write_u8(0x2001, 0);
    _ = system.startScanline(260);
    system.writeVramAddress(0x03E0);
    system.writeScroll(0, 16);
    _ = system.startScanline(261);
    system.ppu.write_u8(0x2001, rendering_mask);
    _ = system.renderFrame();

    const frame = &system.frontend.frame;
    try std.testing.expectEqual(FramebufferSystem.background_color, frame[0][0]);
    try std.testing.expectEqual(FramebufferSystem.background_color, frame[7][0]);
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, frame[8][0]);
}

test "a coarse scroll written after the scroll update of a visible scanline skips the next scanline" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(10, 0, 1, 30);
    _ = system.startScanline(40);
    _ = system.ppu.progress(.draw);
    system.writeScroll(16, 0);
    _ = system.renderFrame();

    const frame = &system.frontend.frame;
    try std.testing.expectEqual(FramebufferSystem.background_color, frame[41][80]);
    try std.testing.expectEqual(FramebufferSystem.backdrop_color, frame[42][80]);
    try std.testing.expectEqual(FramebufferSystem.background_color, frame[42][64]);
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

test "fine X scroll shifts the background left and shows the start of a 33rd tile" {
    var system: FramebufferSystem = undefined;
    system.init();
    const gradient_tile = 2;
    system.bus.chr[gradient_tile * 16] = 0b0101_0011;
    system.bus.chr[gradient_tile * 16 + 8] = 0b0011_0101;
    const gradient = [8]u8{ 0x0F, 0x01, 0x02, 0x03, 0x0F, 0x02, 0x01, 0x03 };
    system.ppu.palette[2] = 0x02;
    system.ppu.palette[3] = 0x03;
    @memset(system.bus.vram[0..32], gradient_tile);
    system.bus.vram[0x400] = FramebufferSystem.opaque_tile;
    system.writeScroll(3, 0);
    _ = system.renderFrame();

    const scanline = &system.frontend.frame[0];
    try std.testing.expectEqualSlices(u8, gradient[3..], scanline[0..5]);
    try std.testing.expectEqualSlices(u8, &gradient, scanline[5..13]);
    try std.testing.expectEqualSlices(u8, &gradient, scanline[245..253]);
    try std.testing.expectEqualSlices(u8, &@as([3]u8, @splat(FramebufferSystem.background_color)), scanline[253..256]);
}

test "coarse X wraps into the tiles and attributes of the other nametable" {
    for ([_]u8{ 0, 1 }) |base_nametable| {
        var system: FramebufferSystem = undefined;
        system.init();
        const other_nametable = system.bus.vram[@as(usize, 1 - base_nametable) * 0x400 ..][0..0x400];
        other_nametable[0] = FramebufferSystem.opaque_tile;
        other_nametable[0x3C0] = 0b00_00_00_10;
        system.ppu.palette[9] = 0x16;
        system.ppu.write_u8(0x2000, base_nametable);
        system.writeScroll(30 * 8, 0);
        _ = system.renderFrame();

        const scanline = &system.frontend.frame[0];
        try std.testing.expectEqual(FramebufferSystem.backdrop_color, scanline[15]);
        try std.testing.expectEqual(0x16, scanline[16]);
        try std.testing.expectEqual(0x16, scanline[23]);
        try std.testing.expectEqual(FramebufferSystem.backdrop_color, scanline[24]);
    }
}

test "each 16-pixel quadrant of an attribute byte selects its own palette" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.fillBackgroundTiles(4, 4, 4, 4);
    system.bus.vram[0x3C0 + 9] = 0b00_01_10_11;
    for ([_]u6{ 0x11, 0x12, 0x13, 0x14 }, 0..) |color, palette| system.ppu.palette[palette * 4 + 1] = color;
    _ = system.renderFrame();

    const frame = &system.frontend.frame;
    try std.testing.expectEqual(0x14, frame[47][47]);
    try std.testing.expectEqual(0x13, frame[47][48]);
    try std.testing.expectEqual(0x12, frame[48][47]);
    try std.testing.expectEqual(0x11, frame[48][48]);
}

test "the masked left 8 pixels show the backdrop and are transparent to sprites" {
    var system: FramebufferSystem = undefined;
    system.init();
    system.ppu.write_u8(0x2001, @bitCast(PPUMASK{
        .show_sprite_in_leftmost_8_pixels = true,
        .enable_backgroud_rendering = true,
        .enable_sprite_rendering = true,
    }));
    system.writeScroll(3, 0);
    system.fillBackgroundTiles(0, 5, 3, 1);
    system.setSprite(0, 4, 39, .{ .priority = 1 });
    _ = system.renderFrame();

    const backdrop: [4]u8 = @splat(FramebufferSystem.backdrop_color);
    const sprite: [4]u8 = @splat(FramebufferSystem.sprite_colors[0]);
    const background: [8]u8 = @splat(FramebufferSystem.background_color);
    try std.testing.expectEqualSlices(u8, &(backdrop ++ sprite ++ background), system.frontend.frame[40][0..16]);
}

fn renderBusyScene(system: anytype) void {
    prepareBusyScene(system);
    _ = system.renderFrame();
}

fn prepareBusyScene(system: anytype) void {
    system.init();
    system.ppu.write_u8(0x2001, @bitCast(PPUMASK{
        .show_sprite_in_leftmost_8_pixels = true,
        .enable_backgroud_rendering = true,
        .enable_sprite_rendering = true,
    }));
    system.writeScroll(3, 0);
    system.ppu.palette[5] = 0x16;
    system.bus.vram[0x3C0 + 9] = 0b01_01_01_01;
    system.fillBackgroundTiles(0, 3, 32, 2);
    system.fillBackgroundTiles(4, 10, 9, 12);
    system.fillBackgroundTiles(30, 25, 2, 4);
    system.setSprite(0, 0, 20, .{});
    system.setSprite(1, 40, 85, .{ .priority = 1, .palette = 1 });
    system.setSprite(2, 250, 230, .{ .flip_horizontally = true });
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

/// Fails the test if the PPU asks it for a hidden scanline.
const CroppedFrontend = struct {
    pub const visible_scanline_range: frontend_contract.ScanlineRange = .{ .first = 24, .last = 86 };

    palette: [64]u8 = std.simd.iota(u8, 64),
    frame: [visible_scanlines][256]u8 = @splat(@splat(0)),

    pub fn beginScanline(self: *CroppedFrontend, y: u8) *[256]u8 {
        if (!visible_scanline_range.contains(y)) std.debug.panic("hidden scanline {d} was requested", .{y});
        return &self.frame[y];
    }

    pub fn endScanline(_: *CroppedFrontend, y: u8) void {
        if (!visible_scanline_range.contains(y)) std.debug.panic("hidden scanline {d} was ended", .{y});
    }
};

test "hidden scanlines are not drawn and the visible ones keep their position" {
    var full: FramebufferSystem = undefined;
    renderBusyScene(&full);
    var cropped: TestSystem(CroppedFrontend) = undefined;
    renderBusyScene(&cropped);

    const first = CroppedFrontend.visible_scanline_range.first;
    const end = CroppedFrontend.visible_scanline_range.last + 1;
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(full.frontend.frame[first..end]), std.mem.sliceAsBytes(cropped.frontend.frame[first..end]));
}

test "a capture holds the color indices of all scanlines and requests no scanline memory" {
    var drawn: FramebufferSystem = undefined;
    renderBusyScene(&drawn);
    var captured: TestSystem(NoScanlineFrontend) = undefined;
    prepareBusyScene(&captured);
    var screenshot: Screenshot = undefined;
    captured.ppu.screenshot = &screenshot;

    _ = captured.runFrame(.capture);

    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&drawn.frontend.frame), std.mem.asBytes(&screenshot));
}

test "sprite 0 hit is set on a hidden scanline" {
    var system: TestSystem(CroppedFrontend) = undefined;
    system.init();
    system.fillBackgroundTiles(10, 1, 1, 1);
    system.setSprite(0, 80, 7, .{});

    try std.testing.expectEqual(@as(?u16, 8), system.renderFrame());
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
        .{ .x = 0, .y = 26, .mask = .{ .show_sprite_in_leftmost_8_pixels = true, .enable_backgroud_rendering = true, .enable_sprite_rendering = true } },
        .{ .x = 250, .y = 36, .fine_x_scroll = 7 },
    };
    var hit_count: usize = 0;
    for (scenes) |scene| {
        var drawn: FramebufferSystem = undefined;
        var skipped: TestSystem(NoScanlineFrontend) = undefined;
        inline for (.{ &drawn, &skipped }) |system| {
            system.init();
            system.ppu.write_u8(0x2001, @bitCast(scene.mask));
            system.writeScroll(scene.fine_x_scroll, 0);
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
