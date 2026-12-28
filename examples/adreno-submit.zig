//! Submits one command stream that writes a marker word into a buffer, then
//! waits for the fence and reads the marker back.

const std = @import("std");
const builtin = @import("builtin");
const adreno = @import("adreno");
const uefi_support = @import("uefi");

const is_uefi = builtin.os.tag == .uefi;

pub const std_options: std.Options = if (is_uefi) uefi_support.std_options else .{};
pub const panic = if (is_uefi) uefi_support.panic else std.debug.FullPanic(std.debug.defaultPanic);

pub const main = if (is_uefi) uefiMain else hostedMain;

const marker: u32 = 0x600dc0de;
const marker_offset = 0x800;
const wait_ns = 2 * std.time.ns_per_s;

fn say(comptime format: []const u8, args: anytype) void {
    if (is_uefi) return @import("uefi_run.zig").say(format, args);
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch return;
    switch (builtin.os.tag) {
        .linux => _ = std.os.linux.write(1, text.ptr, text.len),
        .macos => _ = @import("darwin").sys.write(1, text) catch {},
        else => comptime unreachable,
    }
}

const gpa: std.mem.Allocator = if (builtin.os.tag == .macos) @import("darwin").page.allocator else std.heap.page_allocator;

fn fail(step: []const u8, err: anyerror) void {
    say("RESULT: FAIL {s} {s}\n", .{ step, @errorName(err) });
}

fn hostedMain() void {
    var device = adreno.Device.open(gpa) catch |err| {
        say("RESULT: SKIP no-adreno-device ({s})\n", .{@errorName(err)});
        return;
    };
    defer device.close();
    run(&device);
}

fn uefiMain() std.os.uefi.Status {
    const support = @import("uefi_run.zig");
    support.begin();
    const firmware = support.firmware() orelse return support.finish("SKIP firmware files missing");
    var device = adreno.Device.openWith(support.allocator(), .{ .firmware = firmware, .hooks = support.hooks(), .monitor = support.secureMonitor() }) catch |err| {
        say("open: {s}\n", .{@errorName(err)});
        return support.finish("SKIP no-adreno-device");
    };
    run(&device);
    device.close();
    return support.finish("DONE");
}

fn run(device: *adreno.Device) void {
    const buffer = adreno.bo.create(device, 4096, adreno.uapi.Bo.write_combine) catch |err| return fail("gem_new", err);
    defer adreno.bo.destroy(device, buffer) catch {};
    const address = adreno.bo.iova(device, buffer) catch |err| return fail("get_iova", err);
    const mapping = adreno.bo.map(device, buffer) catch |err| return fail("mmap", err);
    defer adreno.bo.unmap(device, mapping);

    @memset(mapping, 0);
    const stream = adreno.cmd.memWrite(address + marker_offset, marker);
    @memcpy(mapping[0..@sizeOf(@TypeOf(stream))], std.mem.sliceAsBytes(&stream));

    const queue = adreno.submit.createQueue(device, 0, 0) catch |err| return fail("queue_new", err);
    defer adreno.submit.destroyQueue(device, queue) catch {};

    say("submit: stream at 0x{x}, marker at 0x{x}\n", .{ address, address + marker_offset });
    const bos = [_]adreno.uapi.SubmitBo{.{ .flags = adreno.uapi.SubmitBo.read | adreno.uapi.SubmitBo.write, .handle = buffer.handle }};
    const cmds = [_]adreno.uapi.SubmitCmd{.{ .size = @sizeOf(@TypeOf(stream)) }};
    const fence = adreno.submit.submit(device, queue, &bos, &cmds, 0) catch |err| return fail("submit", err);
    say("submit: fence {d}\n", .{fence});

    adreno.submit.waitFence(device, queue, fence, adreno.submit.deadline(wait_ns)) catch |err| return fail("wait_fence", err);

    const read_back = std.mem.readInt(u32, mapping[marker_offset..][0..4], .little);
    if (read_back != marker) {
        say("RESULT: FAIL marker 0x{x}\n", .{read_back});
        return;
    }
    say("RESULT: PASS\n", .{});
}
