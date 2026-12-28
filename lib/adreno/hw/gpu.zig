//! GPU hardware setup, ring and command processor start for the a7xx GPU.

const std = @import("std");
const a7xx = @import("a7xx.zig");
const gmu = @import("gmu.zig");
const smc = @import("smc.zig");
const cache = @import("cache.zig");
const pagetable = @import("pagetable.zig");
const timer = @import("timer.zig");

pub const Error = error{ Timeout, OutOfPages, SecureCall, BadImage };

pub const kernel_base: u64 = 0x0001_0000_0000_0000;
pub const va = struct {
    pub const memptrs: u64 = 0x0;
    pub const ring: u64 = 0x1000;
    pub const sqe: u64 = 0x9000;
    pub const shadow: u64 = 0x1c000;
    pub const reglist: u64 = 0x1d000;
    pub const ib: u64 = 0x1f000;
    pub const data: u64 = 0x20000;
};
pub const ring_bytes = 32 * 1024;
pub const ring_words = ring_bytes / 4;
pub const sqe_bytes = 0x13000;
pub const reglist_bytes = 0x2000;
pub const bv_rptr_offset = 0x8;

const attr_ro: u64 = 0xe80;
const attr_ro_ap1: u64 = 0xec0;

pub const Buffers = struct {
    memptrs: *align(4096) [4096]u8,
    ring: *align(4096) [ring_bytes]u8,
    sqe: *align(4096) [sqe_bytes]u8,
    shadow: *align(4096) [4096]u8,
    reglist: *align(4096) [reglist_bytes]u8,
    ib: *align(4096) [4096]u8,
    data: *align(4096) [4096]u8,
};

fn mapBuffer(builder: *pagetable.Builder, offset: u64, memory: []align(4096) u8, attr: u64) pagetable.Error!void {
    var page: usize = 0;
    while (page * 4096 < memory.len) : (page += 1) {
        try builder.map(offset + page * 4096, @intFromPtr(memory.ptr) + page * 4096, attr);
    }
}

/// Maps the kernel buffers at their offsets from the TTBR1 window.
pub fn mapKernel(builder: *pagetable.Builder, buffers: Buffers) pagetable.Error!void {
    try mapBuffer(builder, va.memptrs, buffers.memptrs, pagetable.attr_rw);
    try mapBuffer(builder, va.ring, buffers.ring, attr_ro);
    try mapBuffer(builder, va.sqe, buffers.sqe, attr_ro_ap1);
    try mapBuffer(builder, va.shadow, buffers.shadow, pagetable.attr_rw);
    try mapBuffer(builder, va.reglist, buffers.reglist, pagetable.attr_rw);
    try mapBuffer(builder, va.ib, buffers.ib, pagetable.attr_rw_ap1);
    try mapBuffer(builder, va.data, buffers.data, pagetable.attr_rw_ap1);
}

pub fn read(register: u32) u32 {
    return gmu.read(register);
}

pub fn write(register: u32, value: u32) void {
    gmu.write(register, value);
}

pub fn write64(register: u32, value: u64) void {
    write(register, @truncate(value));
    write(register + 1, @intCast(value >> 32));
}

/// Writes again until the AHB fence accepts the write.
pub fn writeFenced(register: u32, value: u32) Error!void {
    const limit = timer.deadline(2000);
    while (true) {
        write(register, value);
        if (gmu.read(gmu.reg.fence_status) & 3 == 0) return;
        if (timer.expired(limit)) return error.Timeout;
    }
}

const Pair = struct { word: u32, value: u32 };

const clock_gating = [_]Pair{
    .{ .word = a7xx.rbbm_clock_cntl_sp0, .value = 0x02222222 },
    .{ .word = a7xx.rbbm_clock_cntl2_sp0, .value = 0x22022222 },
    .{ .word = a7xx.rbbm_clock_hyst_sp0, .value = 0x003cf3cf },
    .{ .word = a7xx.rbbm_clock_delay_sp0, .value = 0x00000080 },
    .{ .word = a7xx.rbbm_clock_cntl_tp0, .value = 0x22222220 },
    .{ .word = a7xx.rbbm_clock_cntl2_tp0, .value = 0x22222222 },
    .{ .word = a7xx.rbbm_clock_cntl3_tp0, .value = 0x22222222 },
    .{ .word = a7xx.rbbm_clock_cntl4_tp0, .value = 0x00222222 },
    .{ .word = a7xx.rbbm_clock_hyst_tp0, .value = 0x77777777 },
    .{ .word = a7xx.rbbm_clock_hyst2_tp0, .value = 0x77777777 },
    .{ .word = a7xx.rbbm_clock_hyst3_tp0, .value = 0x77777777 },
    .{ .word = a7xx.rbbm_clock_hyst4_tp0, .value = 0x00077777 },
    .{ .word = a7xx.rbbm_clock_delay_tp0, .value = 0x11111111 },
    .{ .word = a7xx.rbbm_clock_delay2_tp0, .value = 0x11111111 },
    .{ .word = a7xx.rbbm_clock_delay3_tp0, .value = 0x11111111 },
    .{ .word = a7xx.rbbm_clock_delay4_tp0, .value = 0x00011111 },
    .{ .word = a7xx.rbbm_clock_cntl_uche, .value = 0x22222222 },
    .{ .word = a7xx.rbbm_clock_cntl2_uche, .value = 0x00222222 },
    .{ .word = a7xx.rbbm_clock_hyst_uche, .value = 0x00000444 },
    .{ .word = a7xx.rbbm_clock_delay_uche, .value = 0x00000222 },
    .{ .word = a7xx.rbbm_clock_cntl_rb0, .value = 0x22222222 },
    .{ .word = a7xx.rbbm_clock_cntl2_rb0, .value = 0x01002222 },
    .{ .word = a7xx.rbbm_clock_cntl_ccu0, .value = 0x00002220 },
    .{ .word = a7xx.rbbm_clock_hyst_rb_ccu0, .value = 0x44000f00 },
    .{ .word = a7xx.rbbm_clock_cntl_rac, .value = 0x25222022 },
    .{ .word = a7xx.rbbm_clock_cntl2_rac, .value = 0x00555555 },
    .{ .word = a7xx.rbbm_clock_delay_rac, .value = 0x00000011 },
    .{ .word = a7xx.rbbm_clock_hyst_rac, .value = 0x00440044 },
    .{ .word = a7xx.rbbm_clock_cntl_tse_ras_rbbm, .value = 0x04222222 },
    .{ .word = a7xx.rbbm_clock_mode2_gras, .value = 0x00000222 },
    .{ .word = a7xx.rbbm_clock_mode_bv_gras, .value = 0x00222222 },
    .{ .word = a7xx.rbbm_clock_mode_gpc, .value = 0x02222223 },
    .{ .word = a7xx.rbbm_clock_mode_vfd, .value = 0x00222222 },
    .{ .word = a7xx.rbbm_clock_mode_bv_gpc, .value = 0x00222222 },
    .{ .word = a7xx.rbbm_clock_mode_bv_vfd, .value = 0x00002222 },
    .{ .word = a7xx.rbbm_clock_hyst_tse_ras_rbbm, .value = 0 },
    .{ .word = a7xx.rbbm_clock_hyst_gpc, .value = 0x04104004 },
    .{ .word = a7xx.rbbm_clock_hyst_vfd, .value = 0 },
    .{ .word = a7xx.rbbm_clock_delay_tse_ras_rbbm, .value = 0 },
    .{ .word = a7xx.rbbm_clock_delay_gpc, .value = 0x00000200 },
    .{ .word = a7xx.rbbm_clock_delay_vfd, .value = 0 },
    .{ .word = a7xx.rbbm_clock_mode_hlsq, .value = 0x00002222 },
    .{ .word = a7xx.rbbm_clock_delay_hlsq, .value = 0 },
    .{ .word = a7xx.rbbm_clock_hyst_hlsq, .value = 0 },
    .{ .word = a7xx.rbbm_clock_mode_bv_lrz, .value = 0x55555552 },
    .{ .word = a7xx.rbbm_clock_hyst2_vfd, .value = 0 },
    .{ .word = a7xx.rbbm_clock_mode_cp, .value = 0x00000222 },
};

const protect = [32]u32{
    0x13fc0000, 0x0160050b, 0x8000050e, 0x80000510, 0x80000534, 0x027405fb, 0x87a40699, 0x802008a0,
    0x809008ab, 0x800408de, 0x052c08e7, 0x81340900, 0x82c8098d, 0x86f80a41, 0x80040df0, 0x80000e01,
    0x80200e07, 0x830c3c00, 0x7ffc3cc4, 0x873c8630, 0x80008e00, 0x80008e08, 0x807c8e50, 0x8a008e80,
    0x876c9624, 0x80009e40, 0x80349e64, 0x861c9e78, 0x873ca630, 0x8000ae02, 0x803cae50, 0x800cae66,
};

const protect_more = [_]Pair{
    .{ .word = 0x870, .value = 0x800cae6f }, .{ .word = 0x871, .value = 0x800cb604 },
    .{ .word = 0x872, .value = 0xbffcec00 }, .{ .word = 0x873, .value = 0x7ffcfc00 },
    .{ .word = 0x874, .value = 0x814d8400 }, .{ .word = 0x875, .value = 0x00118454 },
    .{ .word = 0x876, .value = 0xfffd8459 }, .{ .word = 0x877, .value = 0xfffda459 },
    .{ .word = 0x878, .value = 0xfffdc459 }, .{ .word = 0x879, .value = 0x910df400 },
    .{ .word = 0x87a, .value = 0x01edf844 }, .{ .word = 0x87b, .value = 0x8001f860 },
    .{ .word = 0x87c, .value = 0x80a9f878 }, .{ .word = 0x87f, .value = 0x8001f8c0 },
};

const bicubic = [5]u32{ 0, 0x3fe05ff4, 0x3fa0ebee, 0x3f5193ed, 0x3f0243f0 };

const uche_trap_base: u64 = 0x0001_ffff_ffff_f000;
const aperture_br = 0x1000;
const aperture_bv = 0x2000;

/// The register list under the OOB, in the order the Linux driver writes it.
pub fn hardwareInit() void {
    write(a7xx.gbif_halt, 0);
    write(a7xx.rbbm_gbif_halt, 0);
    write(a7xx.rbbm_secvid_tsb_cntl, 0);
    write64(a7xx.rbbm_secvid_tsb_trusted_base, 0);
    write(a7xx.rbbm_secvid_tsb_trusted_size, 0);
    gmu.write(gmu.reg.cgc_mode, 0x00020202);
    gmu.write(gmu.reg.cgc_delay, 0x00010111);
    gmu.write(gmu.reg.cgc_hyst, 0x00005555);
    _ = read(a7xx.rbbm_clock_cntl);
    for (clock_gating) |entry| write(entry.word, entry.value);
    write(a7xx.rbbm_clock_cntl, 0x8aa8aa82);
    write(a7xx.rbbm_isdb_cnt, 0x00000182);
    write(a7xx.rbbm_rac_threshold_cnt, 0);
    write(a7xx.rbbm_sp_hyst_cnt, 0);
    write(a7xx.rbbm_clock_cntl_gmu_gx, 0x00000222);
    write(a7xx.rbbm_clock_delay_gmu_gx, 0x00000111);
    write(a7xx.rbbm_clock_hyst_gmu_gx, 0x00000555);
    write(a7xx.rbbm_clock_cntl, 0x8aa8aa82);
    write(a7xx.rbbm_gbif_client_qos_cntl, 0x02120212);
    write(a7xx.uche_gbif_gx_config, 0x010240e0);
    write(a7xx.rbbm_perfctr_gpu_busy_masked, 0xffffffff);
    write64(a7xx.uche_trap_base, uche_trap_base);
    write64(a7xx.uche_write_thru_base, uche_trap_base);
    write64(a7xx.uche_gmem_range_min, 0x01000000);
    write64(a7xx.uche_gmem_range_max, 0x012fffff);
    write(a7xx.uche_cache_ways, 0x00800000);
    write(a7xx.cp_ahb_cntl, 1);
    write(a7xx.rbbm_perfctr_cntl, 1);
    gmu.write(gmu.reg.power_counter_select_1, 4);
    write(a7xx.cp_perfctr_cp_sel, 0);
    write(a7xx.rb_nc_mode_cntl, 0x00000c10);
    write(a7xx.tpl1_nc_mode_cntl, 0x00000010);
    write(a7xx.sp_nc_mode_cntl, 0x00000420);
    write(a7xx.cp_aperture_cntl_host, aperture_br);
    write(a7xx.gras_nc_mode_cntl, 0);
    write(a7xx.cp_aperture_cntl_host, aperture_bv);
    write(a7xx.gras_nc_mode_cntl, 0);
    write(a7xx.cp_aperture_cntl_host, 0);
    write(a7xx.uche_mode_cntl, 0);
    write(a7xx.rbbm_nc_mode_cntl, 1);
    write(a7xx.rbbm_interface_hang_int_cntl, 0x40cfffff);
    write(a7xx.uche_client_pf, 0x81);
    for (bicubic, 0..) |value, index| write(a7xx.tpl1_bicubic_weights_table + @as(u32, @intCast(index)), value);
    gmu.write(gmu.reg.cx_busy_mask, 0xff000000);
    _ = gmu.read(gmu.reg.power_counter_select_0);
    gmu.write(gmu.reg.power_counter_select_0, 0x20);
    gmu.write(gmu.reg.power_counter_enable, 1);
    write(a7xx.cp_protect_cntl, 0x0000000b);
    for (protect, 0..) |value, index| write(a7xx.cp_protect + @as(u32, @intCast(index)), value);
    for (protect_more) |entry| write(entry.word, entry.value);
    write(a7xx.uche_cmdq_config, 0x0006690e);
    write(a7xx.cp_apriv_cntl, 0x6f);
    write(a7xx.cp_bv_apriv_cntl, 0xf);
    write(a7xx.cp_lpac_apriv_cntl, 0xf);
    _ = read(a7xx.rb_cmp_dbg_eco_cntl);
    write(a7xx.rb_cmp_dbg_eco_cntl, 0x00004800);
    write(a7xx.rbbm_int_0_mask, 0x33d283c2);
}

/// The two secure calls made at every start. A call that is not available is skipped.
pub var last_sip_status: u64 = 0;

pub fn secureCalls() Error!bool {
    const query = smc.call(.{ 0x42000601, 0x1, 0x02000c1b, 0, 0, 0, 0 });
    last_sip_status = query.x0;
    if (query.x0 != 0 or query.x1 != 1) return false;
    const result = smc.call(.{ 0x42000c1b, 0x4, 0xffff0000, 0xffffffff, 0xffffffff, 0xffffffff, 0 });
    last_sip_status = result.x0;
    if (result.x0 != 0) return error.SecureCall;
    return true;
}

fn parity(value: u32) u32 {
    return @intFromBool(@popCount(value) % 2 == 0);
}

pub fn packet7(opcode: u32, count: u32) u32 {
    return 0x7000_0000 | count | parity(count) << 15 | (opcode & 0x7f) << 16 | parity(opcode) << 23;
}

pub const op = struct {
    pub const thread_control: u32 = 0x17;
    pub const me_init: u32 = 0x48;
    pub const set_secure_mode: u32 = 0x66;
};

fn push(words: *[reglist_bytes / 4]u32, index: *u32, value: u32) void {
    words[index.*] = value;
    index.* += 1;
}

fn pushPair(words: *[reglist_bytes / 4]u32, index: *u32, register: u32, value: u32) void {
    push(words, index, register);
    push(words, index, value);
}

fn pushPair64(words: *[reglist_bytes / 4]u32, index: *u32, register: u32, value: u64) void {
    pushPair(words, index, register, @truncate(value));
    pushPair(words, index, register + 1, @intCast(value >> 32));
}

/// The registers the CP writes again when GX powers up.
pub fn fillRegisterList(words: *[reglist_bytes / 4]u32) void {
    @memset(words, 0);
    words[2] = 1;
    var index: u32 = 4;
    for (bicubic, 0..) |value, offset| pushPair(words, &index, a7xx.tpl1_bicubic_weights_table + @as(u32, @intCast(offset)), value);
    pushPair(words, &index, a7xx.rbbm_perfctr_cntl, 1);
    pushPair(words, &index, a7xx.tpl1_nc_mode_cntl, 0x10);
    pushPair(words, &index, a7xx.sp_nc_mode_cntl, 0x420);
    pushPair(words, &index, a7xx.cp_dbg_eco_cntl, 0);
    pushPair(words, &index, a7xx.cp_protect_cntl, 0xb);
    for (protect, 0..) |value, offset| pushPair(words, &index, a7xx.cp_protect + @as(u32, @intCast(offset)), value);
    var more: usize = 0;
    var register: u32 = 0x870;
    while (register <= 0x87f) : (register += 1) {
        var value: u32 = 0;
        if (more < protect_more.len and protect_more[more].word == register) {
            value = protect_more[more].value;
            more += 1;
        }
        pushPair(words, &index, register, value);
    }
    const first = (index - 4) / 2;
    pushPair64(words, &index, a7xx.uche_trap_base, uche_trap_base);
    pushPair64(words, &index, a7xx.uche_write_thru_base, uche_trap_base);
    pushPair64(words, &index, a7xx.uche_gmem_range_min, 0x01000000 & ~@as(u64, 0xfff));
    pushPair64(words, &index, a7xx.uche_gmem_range_max, 0x012fffff & ~@as(u64, 0xfff));
    pushPair(words, &index, a7xx.uche_cache_ways, 0x00800000);
    pushPair(words, &index, a7xx.uche_mode_cntl, 0);
    pushPair(words, &index, a7xx.rb_nc_mode_cntl, 0x00000c10);
    pushPair(words, &index, a7xx.rb_cmp_dbg_eco_cntl, 0x00004800);
    pushPair(words, &index, a7xx.rb_context_switch_gmem_save_restore_enable, 1);
    pushPair(words, &index, a7xx.uche_gbif_gx_config, 0x010240e0);
    pushPair(words, &index, a7xx.uche_client_pf, 0x81);
    pushPair(words, &index, a7xx.tpl1_dbg_eco_cntl1, 0);
    const second = (index - 4) / 2 - first;
    push(words, &index, aperture_br);
    push(words, &index, a7xx.gras_nc_mode_cntl);
    push(words, &index, 0);
    push(words, &index, aperture_bv);
    push(words, &index, a7xx.gras_nc_mode_cntl);
    push(words, &index, 0);
    words[3] = 2 << 16 | second << 8 | first;
}

/// Copies the SQE image, minus its first word, into the GPU buffer.
pub fn loadSqe(buffer: *[sqe_bytes]u8, image: []const u8) Error!void {
    if (image.len <= 4 or image.len - 4 > sqe_bytes) return error.BadImage;
    @memset(buffer, 0);
    @memcpy(buffer[0 .. image.len - 4], image[4..]);
}

pub const Ring = struct {
    words: *[ring_words]u32,
    shadow: *[1024]u32,
    wptr: u32 = 0,

    pub fn emit(self: *Ring, value: u32) void {
        self.words[self.wptr] = value;
        self.wptr = (self.wptr + 1) % ring_words;
    }

    /// Cleans the ring to memory and moves the CP write pointer.
    pub fn kick(self: *Ring) Error!void {
        cache.cleanRange(@intFromPtr(self.words), ring_bytes);
        try writeFenced(a7xx.cp_rb_wptr, self.wptr);
    }

    pub fn readPointer(self: *Ring) u32 {
        cache.flushRange(@intFromPtr(self.shadow), 4096);
        return self.shadow[0];
    }

    /// Waits for the CP to read everything and for the GPU busy bit to clear.
    pub fn idle(self: *Ring) Error!void {
        const limit = timer.deadline(1_000_000);
        while (self.readPointer() != self.wptr or gmu.read(gmu.reg.cx_busy_status) & (1 << 23) != 0) {
            if (timer.expired(limit)) return error.Timeout;
        }
    }
};

/// Sets the CP base registers for one ring, no preemption.
pub fn programCp() void {
    write64(a7xx.cp_sqe_instr_base, kernel_base + va.sqe);
    write64(a7xx.cp_rb_base, kernel_base + va.ring);
    write(a7xx.cp_rb_cntl, 0x20c);
    write64(a7xx.cp_rb_rptr_addr, kernel_base + va.shadow);
    write64(a7xx.cp_bv_rb_rptr_addr, kernel_base + va.memptrs + bv_rptr_offset);
    write(a7xx.cp_sqe_cntl, 1);
}

pub fn emitMeInit(ring: *Ring) void {
    ring.emit(packet7(op.thread_control, 1));
    ring.emit(0x0800_0000);
    ring.emit(packet7(op.me_init, 7));
    const target = kernel_base + va.reglist;
    const init = [7]u32{ 0x14b, 0x3, 0x2000_0000, 0x2, @truncate(target), @intCast(target >> 32), 0x8000_0000 };
    for (init) |value| ring.emit(value);
}

pub fn emitSecureExit(ring: *Ring) void {
    ring.emit(packet7(op.set_secure_mode, 1));
    ring.emit(0);
}

test "packet header carries the parity bits" {
    try std.testing.expectEqual(@as(u32, 0x7097_0001), packet7(op.thread_control, 1));
}

pub const memptrs_fence = 0x4;
pub const memptrs_bv_fence = 0xc;
pub const marker_offset = 0x0;

const thread_sync: u32 = 1 << 31;
const thread_br: u32 = 1;
const thread_bv: u32 = 2;
const thread_both: u32 = 3;
const event_write_enabled: u32 = 1 << 27;
const event_irq: u32 = 1 << 31;
const event_cache_clean: u32 = 0x31;

pub const code = struct {
    pub const wait_timestamp: u32 = 0x14;
    pub const mem_write: u32 = 0x3d;
    pub const indirect_buffer: u32 = 0x3f;
    pub const event_write7: u32 = 0x46;
    pub const set_marker: u32 = 0x65;
};

fn packet4(register: u32, count: u32) u32 {
    return 0x4000_0000 | count | parity(count) << 7 | (register & 0x3ffff) << 8 | parity(register) << 27;
}

fn emit64(ring: *Ring, value: u64) void {
    ring.emit(@truncate(value));
    ring.emit(@intCast(value >> 32));
}

fn thread(ring: *Ring, value: u32) void {
    ring.emit(packet7(op.thread_control, 1));
    ring.emit(value);
}

fn event(ring: *Ring, id: u32) void {
    ring.emit(packet7(code.event_write7, 1));
    ring.emit(id);
}

/// Writes the indirect buffer: one memory write of a value to an address.
pub fn fillMarkerBuffer(words: *[1024]u32, destination: u64, value: u32) u32 {
    words[0] = packet7(code.mem_write, 3);
    words[1] = @truncate(destination);
    words[2] = @intCast(destination >> 32);
    words[3] = value;
    return 4;
}

pub fn submitWords(streams: usize) usize {
    return 37 + 4 * streams;
}

/// A one ring submit of indirect buffers from the kernel address space.
pub fn emitSubmit(ring: *Ring, ib_address: u64, ib_words: u32, sequence: u32) void {
    const stream = [1]Stream{.{ .address = ib_address, .dwords = ib_words }};
    emitSubmitStreams(ring, &stream, sequence);
}

pub const Stream = struct { address: u64, dwords: u32 };

pub fn emitSubmitStreams(ring: *Ring, streams: []const Stream, sequence: u32) void {
    const fence = kernel_base + va.memptrs + memptrs_fence;
    const bv_fence = kernel_base + va.memptrs + memptrs_bv_fence;
    thread(ring, thread_sync | thread_br);
    thread(ring, thread_both);
    ring.emit(packet7(code.set_marker, 1));
    ring.emit(0x101);
    for (streams) |stream| {
        ring.emit(packet7(code.indirect_buffer, 3));
        emit64(ring, stream.address);
        ring.emit(stream.dwords);
    }
    ring.emit(packet4(a7xx.cp_scratch_2, 1));
    ring.emit(sequence);
    thread(ring, thread_br);
    event(ring, 0x18);
    event(ring, 0x19);
    thread(ring, thread_bv);
    ring.emit(packet7(code.event_write7, 4));
    ring.emit(event_write_enabled | event_cache_clean);
    emit64(ring, bv_fence);
    ring.emit(sequence);
    thread(ring, thread_br);
    ring.emit(packet7(code.wait_timestamp, 4));
    ring.emit(0);
    emit64(ring, bv_fence);
    ring.emit(sequence);
    ring.emit(packet7(code.event_write7, 4));
    ring.emit(event_irq | event_write_enabled | event_cache_clean);
    emit64(ring, fence);
    ring.emit(sequence);
    thread(ring, thread_both);
    ring.emit(packet7(code.set_marker, 1));
    ring.emit(0x100);
}

test "submit has the packet count of a one ring submit" {
    var words: [ring_words]u32 = @splat(0);
    var shadow: [1024]u32 = @splat(0);
    var ring: Ring = .{ .words = &words, .shadow = &shadow };
    emitSubmit(&ring, kernel_base + va.ib, 4, 1);
    try std.testing.expectEqual(@as(u32, 41), ring.wptr);
}

test "submit words carry the right addresses and headers" {
    var words: [ring_words]u32 = @splat(0);
    var shadow: [1024]u32 = @splat(0);
    var ring: Ring = .{ .words = &words, .shadow = &shadow, .wptr = 12 };
    emitSubmit(&ring, kernel_base + va.ib, 4, 0xffff_ff01);
    try std.testing.expectEqual(@as(u32, 53), ring.wptr);
    try std.testing.expectEqual(@as(u32, 0x703d_8003), packet7(code.mem_write, 3));
    var found = false;
    for (words[12..53], 0..) |value, index| {
        if (value == packet7(code.indirect_buffer, 3)) {
            try std.testing.expectEqual(@as(u32, 0x0001_f000), words[12 + index + 1]);
            try std.testing.expectEqual(@as(u32, 0x0001_0000), words[12 + index + 2]);
            try std.testing.expectEqual(@as(u32, 4), words[12 + index + 3]);
            found = true;
        }
    }
    try std.testing.expect(found);
    try std.testing.expectEqual(@as(u32, 0), words[53]);
}

test "marker buffer is a memory write" {
    var words: [1024]u32 = @splat(0);
    const count = fillMarkerBuffer(&words, kernel_base + va.data + marker_offset, 0x600d_f00d);
    try std.testing.expectEqual(@as(u32, 4), count);
    try std.testing.expectEqual(@as(u32, 0x703d_8003), words[0]);
    try std.testing.expectEqual(@as(u32, 0x0002_0000), words[1]);
    try std.testing.expectEqual(@as(u32, 0x0001_0000), words[2]);
}
