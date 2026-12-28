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
const smc = @import("smc.zig");
const zap = @import("zap.zig");

pub const Firmware = struct {
    gmu: []const u8,
    sqe: []const u8,
    zap: []const u8,
};

pub const Hooks = struct {
    /// Receives progress lines.
    log: ?*const fn ([]const u8) void = null,
    /// Tells whether the zap carve-out is mapped. The zap load needs it.
    carve_out_mapped: ?*const fn (address: u64) bool = null,
};

pub const Options = struct {
    /// Secure monitor state. The caller owns it and keeps it after the session closes, so it can reset the system.
    monitor: *smc.Monitor,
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

/// Memory the hardware reads or writes. It is page aligned and stays in place while the session lives.
const Memory = struct {
    gmu_pages: [4200]pagetable.Page align(pagetable.page_size),
    kernel_tables: [256]pagetable.Page align(pagetable.page_size),
    memptrs: [4096]u8 align(4096),
    ring: [gpu.ring_bytes]u8 align(4096),
    sqe: [gpu.sqe_bytes]u8 align(4096),
    shadow: [4096]u8 align(4096),
    reglist: [gpu.reglist_bytes]u8 align(4096),
    ib: [4096]u8 align(4096),
    data: [4096]u8 align(4096),
    zap_metadata: [8192]u8 align(4096),
};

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
    memory: *Memory,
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

    fn memptrs(self: *Session) *[1024]u32 {
        return @ptrCast(&self.memory.memptrs);
    }

    /// Allocates a session and powers the GPU. The monitor in `options` records secure world
    /// calls, also when this fails.
    pub fn create(gpa: std.mem.Allocator, options: Options) Error!*Session {
        const session = gpa.create(Session) catch return error.OutOfMemory;
        errdefer gpa.destroy(session);
        const memory = gpa.create(Memory) catch return error.OutOfMemory;
        errdefer gpa.destroy(memory);
        session.* = .{
            .options = options,
            .gpa = gpa,
            .memory = memory,
            .gmu_builder = undefined,
            .kernel_builder = undefined,
            .ring = undefined,
        };
        try session.start();
        return session;
    }

    /// Stops the GPU and frees the session.
    pub fn destroy(self: *Session) void {
        self.unwind();
        const gpa = self.gpa;
        gpa.destroy(self.memory);
        gpa.destroy(self);
    }

    /// Powers the GPU and brings the command processor to the running state.
    fn start(self: *Session) Error!void {
        self.startInner() catch |err| {
            self.unwind();
            return err;
        };
    }

    fn startInner(self: *Session) Error!void {
        const firmware = self.options.firmware;
        if (!cx.cfgAhbRunning() or !cx.pll1Pristine()) return error.NoDevice;

        self.gmu_builder = pagetable.Builder.init(&self.memory.gmu_pages, @intFromPtr(&self.memory.gmu_pages)) catch return error.OutOfMemory;
        self.kernel_builder = pagetable.Builder.init(&self.memory.kernel_tables, @intFromPtr(&self.memory.kernel_tables)) catch return error.OutOfMemory;
        try self.buildGmuTable(firmware.gmu);
        gpu.mapKernel(&self.kernel_builder, .{ .memptrs = &self.memory.memptrs, .ring = &self.memory.ring, .sqe = &self.memory.sqe, .shadow = &self.memory.shadow, .reglist = &self.memory.reglist, .ib = &self.memory.ib, .data = &self.memory.data }) catch return error.OutOfMemory;
        gpu.loadSqe(&self.memory.sqe, firmware.sqe) catch return error.BadFirmware;
        gpu.fillRegisterList(@ptrCast(&self.memory.reglist));
        @memset(&self.memory.memptrs, 0);
        @memset(&self.memory.ring, 0);
        @memset(&self.memory.shadow, 0);
        @memset(&self.memory.ib, 0);
        @memset(&self.memory.data, 0);
        self.memptrs()[gpu.memptrs_fence / 4] = 0xffff_ff00;
        self.memptrs()[gpu.memptrs_bv_fence / 4] = 0xffff_ff00;
        for ([_][]const u8{ &self.memory.memptrs, &self.memory.ring, &self.memory.sqe, &self.memory.shadow, &self.memory.reglist, &self.memory.ib, &self.memory.data }) |region| {
            cache.cleanRange(@intFromPtr(region.ptr), region.len);
        }
        self.cleanTables();
        self.ring = .{ .words = @ptrCast(&self.memory.ring), .shadow = @ptrCast(&self.memory.shadow) };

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
        cache.cleanRange(@intFromPtr(&self.memory.gmu_pages), @sizeOf(@TypeOf(self.memory.gmu_pages)));
    }

    fn cleanTables(self: *Session) void {
        cache.cleanRange(@intFromPtr(&self.memory.kernel_tables), @sizeOf(@TypeOf(self.memory.kernel_tables)));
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
        _ = gpu.secureCalls(self.options.monitor) catch return error.Hardware;
        gpu.programCp();
        gpu.emitMeInit(&self.ring);
        self.ring.kick() catch return error.Timeout;
        self.ring.idle() catch return error.Timeout;

        if (self.options.monitor.dirty) {
            gpu.emitSecureExit(&self.ring);
            self.ring.kick() catch return error.Timeout;
            self.ring.idle() catch return error.Timeout;
            return;
        }
        const plan = zap.plan(self.options.firmware.zap, 0x1000) catch return error.BadFirmware;
        const size = zap.metadataSize(self.options.firmware.zap, plan);
        if (size > self.memory.zap_metadata.len) return error.BadFirmware;
        const mapped = self.options.hooks.carve_out_mapped orelse return error.Unsupported;
        if (!mapped(zap_region)) return error.Hardware;
        @memset(&self.memory.zap_metadata, 0);
        zap.writeMetadata(self.options.firmware.zap, plan, &self.memory.zap_metadata);
        self.options.monitor.dirty = true;
        zap.prepare(self.options.monitor, @intFromPtr(&self.memory.zap_metadata), size, zap_region, plan) catch return error.Hardware;
        zap.loadSegments(self.options.firmware.zap, plan, zap_region);
        cache.cleanRange(zap_region, 0x1000);
        _ = zap.authenticate(self.options.monitor) catch return error.Hardware;
        self.progress.zap_loaded = true;

        gpu.emitSecureExit(&self.ring);
        self.ring.kick() catch return error.Timeout;
        self.ring.idle() catch return error.Timeout;
    }

    fn gxOn() bool {
        return cx.gpuccRead(0x905c) & 0x8000_0000 != 0;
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
            cache.flushRange(@intFromPtr(&self.memory.memptrs), self.memory.memptrs.len);
            const done: i32 = @bitCast(self.memptrs()[gpu.memptrs_fence / 4] -% fence);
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
