//! One powered GPU on a bare metal target: bring-up, buffer mapping, command
//! submission and teardown. Buffers live in the kernel half of the GPU address space.

const std = @import("std");
const a7xx = @import("a7xx.zig");
const cache = @import("cache.zig");
const cx = @import("cx.zig");
const gmu = @import("gmu.zig");
const gmu_fw = @import("gmu_fw.zig");
const gpu = @import("gpu.zig");
const hfi = @import("hfi.zig");
const pagetable = @import("pagetable.zig");
const rscc = @import("rscc.zig");
const smmu = @import("smmu.zig");
const timer = @import("timer.zig");
const zap = @import("zap.zig");

pub const Firmware = struct {
    gmu: []const u8,
    sqe: []const u8,
    zap: []const u8,
};

pub const Hooks = struct {
    /// Receives progress lines.
    log: ?*const fn ([]const u8) void = null,
    /// Tells whether the zap carve-out is mapped. Without it the carve-out is written unchecked.
    carve_out_mapped: ?*const fn (address: u64) bool = null,
};

pub const Options = struct {
    firmware: Firmware,
    hooks: Hooks = .{},
};

pub const Error = error{ NoDevice, BadFirmware, Hardware, Timeout, OutOfMemory, Busy, Unsupported, InvalidArgument };

pub const max_buffers = 64;
pub const zap_region: u64 = 0x8d9f_e000;
pub const chip_id: u64 = 0x0000_0007_4305_0c01;
const first_buffer_address: u64 = 0x0004_0000;
const data_attr = pagetable.attr_rw_ap1;

pub const Buffer = struct {
    handle: u32 = 0,
    memory: []align(4096) u8 = &.{},
    address: u64 = 0,
};

var gmu_pages: [4200]pagetable.Page align(pagetable.page_size) = undefined;
var kernel_tables: [256]pagetable.Page align(pagetable.page_size) = undefined;
var k_memptrs: [4096]u8 align(4096) = undefined;
var k_ring: [gpu.ring_bytes]u8 align(4096) = undefined;
var k_sqe: [gpu.sqe_bytes]u8 align(4096) = undefined;
var k_shadow: [4096]u8 align(4096) = undefined;
var k_reglist: [gpu.reglist_bytes]u8 align(4096) = undefined;
var k_ib: [4096]u8 align(4096) = undefined;
var k_data: [4096]u8 align(4096) = undefined;
/// Set once the secure world saw a PAS call. It outlives the session, so every exit path can reset the system.
var secure_dirty = false;

pub fn secureStateDirty() bool {
    return secure_dirty;
}

var zap_metadata: [8192]u8 align(4096) = undefined;

const Progress = struct {
    cx_on: bool = false,
    clocks_on: bool = false,
    gpll_bit: bool = false,
    rscc_applied: bool = false,
    smmu_up: bool = false,
    gmu_touched: bool = false,
    oob_held: bool = false,
    zap_loaded: bool = false,
};

pub const Session = struct {
    options: Options,
    gpa: std.mem.Allocator,
    gmu_builder: pagetable.Builder,
    kernel_builder: pagetable.Builder,
    ring: gpu.Ring,
    progress: Progress = .{},
    touched: [max_buffers]u32 = undefined,
    touched_count: usize = 0,
    saved_rscc: [rscc.writes.len]u32 = undefined,
    next_address: u64 = first_buffer_address,
    next_handle: u32 = 1,
    sequence: u32 = 0xffff_ff00,
    buffers: [max_buffers]Buffer = @splat(.{}),

    fn log(self: *const Session, comptime format: []const u8, args: anytype) void {
        const hook = self.options.hooks.log orelse return;
        var line: [192]u8 = undefined;
        hook(std.fmt.bufPrint(&line, format, args) catch return);
    }

    fn memptrs() *[1024]u32 {
        return @ptrCast(&k_memptrs);
    }

    /// Powers the GPU and brings the command processor to the running state.
    pub fn start(self: *Session) Error!void {
        self.start_inner() catch |err| {
            self.unwind();
            return err;
        };
    }

    fn start_inner(self: *Session) Error!void {
        const firmware = self.options.firmware;
        if (!cx.cfgAhbRunning() or !cx.pll1Pristine()) return error.NoDevice;

        self.gmu_builder = pagetable.Builder.init(&gmu_pages, @intFromPtr(&gmu_pages)) catch return error.OutOfMemory;
        self.kernel_builder = pagetable.Builder.init(&kernel_tables, @intFromPtr(&kernel_tables)) catch return error.OutOfMemory;
        try self.buildGmuTable(firmware.gmu);
        gpu.mapKernel(&self.kernel_builder, .{ .memptrs = &k_memptrs, .ring = &k_ring, .sqe = &k_sqe, .shadow = &k_shadow, .reglist = &k_reglist, .ib = &k_ib, .data = &k_data }) catch return error.OutOfMemory;
        gpu.loadSqe(&k_sqe, firmware.sqe) catch return error.BadFirmware;
        gpu.fillRegisterList(@ptrCast(&k_reglist));
        @memset(&k_memptrs, 0);
        @memset(&k_ring, 0);
        @memset(&k_shadow, 0);
        @memset(&k_ib, 0);
        @memset(&k_data, 0);
        memptrs()[gpu.memptrs_fence / 4] = 0xffff_ff00;
        memptrs()[gpu.memptrs_bv_fence / 4] = 0xffff_ff00;
        for ([_][]const u8{ &k_memptrs, &k_ring, &k_sqe, &k_shadow, &k_reglist, &k_ib, &k_data }) |region| {
            cache.cleanRange(@intFromPtr(region.ptr), region.len);
        }
        self.cleanTables();
        self.ring = .{ .words = @ptrCast(&k_ring), .shadow = @ptrCast(&k_shadow) };

        self.log("clocks and cx power", .{});
        cx.configure();
        cx.powerOn() catch return error.Hardware;
        self.progress.cx_on = true;
        cx.votesOn();
        cx.clocksRunning() catch return error.Timeout;
        cx.clocksOn() catch return error.Timeout;
        self.progress.clocks_on = true;
        self.progress.gpll_bit = cx.gpllVoteOn();

        for (rscc.writes, 0..) |entry, index| self.saved_rscc[index] = rscc.read(entry);
        rscc.apply();
        self.progress.rscc_applied = true;

        self.log("smmu", .{});
        self.progress.smmu_up = true;
        smmu.programGpu(self.kernel_builder.root);
        smmu.program(self.gmu_builder.root) catch return error.Timeout;

        self.log("gmu start", .{});
        self.progress.gmu_touched = true;
        gmu.unmask();
        _ = gmu.openTcm();
        var blocks = gmu_fw.iterate(firmware.gmu);
        while (blocks.next() catch return error.BadFirmware) |block| {
            if (block.size != 0) _ = gmu.copyTcm(block);
        }
        _ = gmu.boot(0x6000_4000) catch return error.Timeout;

        self.log("hfi", .{});
        try self.startHfi();
        self.log("gpu init", .{});
        try self.startGpu();
        self.log("running", .{});
    }

    fn buildGmuTable(self: *Session, image: []const u8) Error!void {
        const builder = &self.gmu_builder;
        builder.mapRun(0x4000, 0x00ff_c000, pagetable.attr_rw) catch return error.OutOfMemory;
        builder.mapRun(0x6000_0000, 0x4000, pagetable.attr_rw) catch return error.OutOfMemory;
        builder.mapRun(0x6000_4000, 0x8000, pagetable.attr_rw_ap1) catch return error.OutOfMemory;
        builder.mapRun(0x6040_0000, 0x7000, pagetable.attr_rw) catch return error.OutOfMemory;

        var blocks = gmu_fw.iterate(image);
        while (blocks.next() catch return error.BadFirmware) |block| {
            if (block.size == 0 or block.address < 0x4000 or block.address >= 0x0100_0000) continue;
            var copied: usize = 0;
            while (copied < block.data.len) {
                const address = block.address + copied;
                const page = builder.pageAt(address & ~@as(u64, pagetable.page_size - 1)) orelse return error.BadFirmware;
                const inside = address & (pagetable.page_size - 1);
                const count = @min(pagetable.page_size - inside, block.data.len - copied);
                @memcpy(page[inside..][0..count], block.data[copied..][0..count]);
                copied += count;
            }
        }
        const table = builder.pageAt(gmu.hfi_table) orelse return error.BadFirmware;
        gmu.initQueueTable(@ptrCast(@alignCast(table)));
        cache.cleanRange(@intFromPtr(&gmu_pages), @sizeOf(@TypeOf(gmu_pages)));
    }

    fn cleanTables(self: *Session) void {
        _ = self;
        cache.cleanRange(@intFromPtr(&kernel_tables), @sizeOf(@TypeOf(kernel_tables)));
    }

    fn startHfi(self: *Session) Error!void {
        const table = self.gmu_builder.pageAt(gmu.hfi_table) orelse return error.Hardware;
        const request = self.gmu_builder.pageAt(gmu.hfi_table + 0x1000) orelse return error.Hardware;
        const reply = self.gmu_builder.pageAt(gmu.hfi_table + 0x2000) orelse return error.Hardware;
        var queue: hfi.Hfi = .{
            .table = @ptrCast(@alignCast(table)),
            .request = @ptrCast(@alignCast(request)),
            .reply = @ptrCast(@alignCast(reply)),
        };
        gmu.startHfi() catch return error.Timeout;
        const steps = [_]struct { id: u32, payload: []const u32 }{
            .{ .id = hfi.Id.perf_table, .payload = &hfi.perf_table },
            .{ .id = hfi.Id.bw_table, .payload = &hfi.bw_table },
            .{ .id = hfi.Id.msg11, .payload = &hfi.msg11_a },
            .{ .id = hfi.Id.acd_table, .payload = &hfi.acd_table },
            .{ .id = hfi.Id.msg11, .payload = &hfi.msg11_b },
            .{ .id = hfi.Id.core_fw_start, .payload = &hfi.core_fw_start },
            .{ .id = hfi.Id.start, .payload = &.{} },
        };
        for (steps) |step| queue.send(step.id, step.payload) catch return error.Hardware;
        gmu.write(gmu.reg.gmu2host_intr_clr, 0xffff_ffff);
        gmu.write(gmu.reg.gmu2host_mask, 0xff7f_ffff);
        queue.send(hfi.Id.gx_bw_perf_vote, &hfi.lowest_vote) catch return error.Hardware;
        gmu.write(gmu.reg.gbif_scache1, 0x1294_a529);
        gmu.write(gmu.reg.gbif_scache0, 0x2500);
        gmu.oobRequest() catch return error.Timeout;
        self.progress.oob_held = true;
    }

    fn startGpu(self: *Session) Error!void {
        gpu.hardwareInit();
        _ = gpu.secureCalls() catch return error.Hardware;
        gpu.programCp();
        gpu.emitMeInit(&self.ring);
        self.ring.kick() catch return error.Timeout;
        self.ring.idle() catch return error.Timeout;

        if (secure_dirty) {
            gpu.emitSecureExit(&self.ring);
            self.ring.kick() catch return error.Timeout;
            self.ring.idle() catch return error.Timeout;
            return;
        }
        const plan = zap.plan(self.options.firmware.zap, 0x1000) catch return error.BadFirmware;
        const size = zap.metadataSize(self.options.firmware.zap, plan);
        if (size > zap_metadata.len) return error.BadFirmware;
        const mapped = self.options.hooks.carve_out_mapped orelse return error.Unsupported;
        if (!mapped(zap_region)) return error.Hardware;
        @memset(&zap_metadata, 0);
        zap.writeMetadata(self.options.firmware.zap, plan, &zap_metadata);
        secure_dirty = true;
        zap.prepare(@intFromPtr(&zap_metadata), size, zap_region, plan) catch return error.Hardware;
        zap.loadSegments(self.options.firmware.zap, plan, zap_region);
        cache.cleanRange(zap_region, 0x1000);
        _ = zap.authenticate() catch return error.Hardware;
        self.progress.zap_loaded = true;

        gpu.emitSecureExit(&self.ring);
        self.ring.kick() catch return error.Timeout;
        self.ring.idle() catch return error.Timeout;
    }

    fn gxOn() bool {
        return cx.gpuccRead(0x905c) & 0x8000_0000 != 0;
    }

    /// Stops the GPU and the GMU and puts the power state back.
    pub fn stop(self: *Session) void {
        self.unwind();
    }

    fn unwind(self: *Session) void {
        if (self.progress.smmu_up) {
            const g = smmu.gpuFault();
            const m = smmu.fault();
            self.log("stop: cb0 fsr 0x{x} cb1 fsr 0x{x} sgfsr 0x{x}", .{ g.fsr, m.fsr, m.sgfsr });
        }
        if (self.progress.oob_held and gxOn()) {
            self.log("stop: rptr {d} wptr {d} rbbm 0x{x}", .{ gpu.read(a7xx.cp_rb_rptr), gpu.read(a7xx.cp_rb_wptr), gpu.read(a7xx.rbbm_status) });
        }
        if (self.progress.oob_held) {
            gmu.oobRelease();
            self.progress.oob_held = false;
        }
        if (self.progress.gmu_touched) {
            gmu.stopCm3();
            if (gxOn()) gmu.rbbmHalt() catch {};
            gmu.gbifHalt(1, 1) catch {};
            gmu.gbifHalt(2, 2) catch {};
            gmu.gbifRelease();
            if (gxOn()) {
                gmu.write(gmu.reg.rbbm_sw_reset, 1);
                _ = gmu.read(gmu.reg.rbbm_sw_reset);
            }
            gmu.rsccHandshake() catch {};
            cx.gxGdscForceOff() catch {};
            cx.axiOff();
            self.progress.gmu_touched = false;
        }
        if (self.progress.smmu_up) {
            smmu.detach();
            smmu.disableBank();
            smmu.detachGpu();
            smmu.disableGpuBank();
            smmu.flush() catch {};
            self.progress.smmu_up = false;
        }
        for (&self.buffers) |*held| {
            if (held.handle != 0) self.release(held);
        }
        if (self.progress.rscc_applied) {
            rscc.restore(&self.saved_rscc);
            self.progress.rscc_applied = false;
        }
        if (self.progress.gpll_bit) cx.gpllVoteOff();
        if (self.progress.clocks_on) cx.clocksOff();
        if (self.progress.cx_on) {
            cx.votesOff();
            cx.powerOff() catch {};
            cx.restoreFirmwareVotes();
            self.log("stop: cx gdsc 0x{x} gx gdsc 0x{x}", .{ cx.gdscState(), cx.gpuccRead(0x905c) });
            self.progress = .{};
        }
    }

    pub fn createBuffer(self: *Session, size: u64) Error!*Buffer {
        if (size == 0 or size % 4096 != 0) return error.InvalidArgument;
        for (&self.buffers) |*slot| {
            if (slot.handle != 0) continue;
            const memory = self.gpa.alignedAlloc(u8, .fromByteUnits(4096), @intCast(size)) catch return error.OutOfMemory;
            @memset(memory, 0);
            const address = gpu.kernel_base + self.next_address;
            var offset: u64 = 0;
            while (offset < size) : (offset += 4096) {
                self.kernel_builder.map(self.next_address + offset, @intFromPtr(memory.ptr) + offset, data_attr) catch {
                    self.gpa.free(memory);
                    return error.OutOfMemory;
                };
            }
            self.next_address += size;
            cache.cleanRange(@intFromPtr(memory.ptr), memory.len);
            self.cleanTables();
            smmu.flush() catch {};
            slot.* = .{ .handle = self.next_handle, .memory = memory, .address = address };
            self.next_handle += 1;
            return slot;
        }
        return error.Busy;
    }

    pub fn find(self: *Session, handle: u32) ?*Buffer {
        for (&self.buffers) |*slot| {
            if (slot.handle == handle and handle != 0) return slot;
        }
        return null;
    }

    fn release(self: *Session, slot: *Buffer) void {
        var offset: u64 = 0;
        const start_address = slot.address - gpu.kernel_base;
        while (offset < slot.memory.len) : (offset += 4096) self.kernel_builder.unmap(start_address + offset);
        self.gpa.free(slot.memory);
        slot.* = .{};
    }

    pub fn destroyBuffer(self: *Session, handle: u32) Error!void {
        const slot = self.find(handle) orelse return error.InvalidArgument;
        self.release(slot);
        self.cleanTables();
        smmu.flush() catch {};
    }

    pub const Stream = gpu.Stream;

    /// Writes one submit to the ring and returns its fence value.
    pub fn submit(self: *Session, streams: []const Stream, touched: []const u32) Error!u32 {
        const words_needed = gpu.submitWords(streams.len);
        const rptr = self.ring.readPointer();
        const free = (rptr + gpu.ring_words - self.ring.wptr - 1) % gpu.ring_words;
        if (free < words_needed) return error.Busy;
        for (touched) |handle| {
            const slot = self.find(handle) orelse return error.InvalidArgument;
            cache.cleanRange(@intFromPtr(slot.memory.ptr), slot.memory.len);
        }
        self.sequence +%= 1;
        @memcpy(self.touched[0..touched.len], touched);
        self.touched_count = touched.len;
        const start_wptr = self.ring.wptr;
        gpu.emitSubmitStreams(&self.ring, streams, self.sequence);
        self.ring.kick() catch {
            self.ring.wptr = start_wptr;
            self.sequence -%= 1;
            return error.Timeout;
        };
        return self.sequence;
    }

    /// Waits until the GPU wrote `fence`. `limit_ns` is a deadline in `timer.nanoseconds` time.
    pub fn waitFence(self: *Session, fence: u32, limit_ns: u64) Error!void {
        while (true) {
            cache.flushRange(@intFromPtr(&k_memptrs), k_memptrs.len);
            const done: i32 = @bitCast(memptrs()[gpu.memptrs_fence / 4] -% fence);
            if (done >= 0) break;
            if (timer.nanoseconds() >= limit_ns) return error.Timeout;
        }
        const status = gpu.read(a7xx.rbbm_int_0_status);
        if (status != 0) gpu.write(a7xx.rbbm_int_clear_cmd, status);
        for (self.touched[0..self.touched_count]) |handle| {
            if (self.find(handle)) |slot| cache.flushRange(@intFromPtr(slot.memory.ptr), slot.memory.len);
        }
    }
};
