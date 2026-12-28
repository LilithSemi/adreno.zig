//! Prints the identity of the first Adreno GPU. On UEFI it powers the GPU
//! through the direct hardware backend and needs the firmware files in
//! \EFI\adreno on the boot volume.

const std = @import("std");
const builtin = @import("builtin");
const adreno = @import("adreno");
const uefi_support = @import("uefi");

const is_uefi = builtin.os.tag == .uefi;

pub const std_options: std.Options = if (is_uefi) uefi_support.std_options else .{};
pub const panic = if (is_uefi) uefi_support.panic else std.debug.FullPanic(std.debug.defaultPanic);

pub const main = if (is_uefi) uefiMain else hostedMain;

const printed_params = [_]adreno.uapi.Param{
    .gpu_id,
    .chip_id,
    .gmem_size,
    .gmem_base,
    .max_freq,
    .priorities,
    .va_start,
    .va_size,
};

/// Unbuffered output, so a crash still shows how far the probe got.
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

/// Prints the parameters and returns true when the chip id could be read.
fn report(device: *adreno.Device) bool {
    var chip_id_read = true;
    for (printed_params) |param| {
        if (device.getParam(param)) |value| {
            say("{s}: 0x{x}\n", .{ @tagName(param), value });
        } else |err| {
            if (param == .chip_id) chip_id_read = false;
            say("{s}: {s}\n", .{ @tagName(param), @errorName(err) });
        }
    }
    return chip_id_read;
}

fn hostedMain() void {
    var device = adreno.Device.open(gpa) catch |err| {
        say("RESULT: SKIP no-adreno-device ({s})\n", .{@errorName(err)});
        return;
    };
    defer device.close();
    if (report(&device)) say("RESULT: PASS\n", .{}) else say("RESULT: FAIL chip_id\n", .{});
}

fn uefiMain() std.os.uefi.Status {
    const run = @import("uefi_run.zig");
    run.begin();
    const firmware = run.firmware() orelse return run.finish("SKIP firmware files missing");
    var device = adreno.Device.openWith(run.allocator(), .{ .firmware = firmware, .hooks = run.hooks(), .monitor = run.secureMonitor() }) catch |err| {
        say("open: {s}\n", .{@errorName(err)});
        return run.finish("SKIP no-adreno-device");
    };
    const ok = report(&device);
    device.close();
    return run.finish(if (ok) "PASS" else "FAIL chip_id");
}
