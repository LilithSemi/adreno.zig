//! Shared setup for the UEFI builds of the examples: console and file log,
//! firmware files from the boot volume, a static heap and the final reset.

const std = @import("std");
const adreno = @import("adreno");
const uefi_support = @import("uefi");

var out: ?*std.Io.Writer = null;
var log_file: ?*std.os.uefi.protocol.File = null;
var volume_root: ?*std.os.uefi.protocol.File = null;

var heap_buffer: [32 * 1024 * 1024]u8 align(4096) = undefined;
var heap_state: std.heap.FixedBufferAllocator = .init(&heap_buffer);

var monitor: adreno.smc.Monitor = .{ .trace = traceSmc };

pub fn secureMonitor() *adreno.smc.Monitor {
    return &monitor;
}

var gmu_buffer: [96 * 1024]u8 align(4) = undefined;
var sqe_buffer: [80 * 1024]u8 align(4) = undefined;
var zap_buffer: [16 * 1024]u8 align(4) = undefined;
var memory_map: [64 * 1024]u8 align(@alignOf(std.os.uefi.tables.MemoryDescriptor)) = undefined;

pub fn allocator() std.mem.Allocator {
    return heap_state.allocator();
}

pub fn begin() void {
    out = uefi_support.init();
    const uefi = std.os.uefi;
    const boot = uefi.system_table.boot_services orelse return;
    const image = (boot.handleProtocol(uefi.protocol.LoadedImage, uefi.handle) catch return) orelse return;
    const device = image.device_handle orelse return;
    const file_system = (boot.handleProtocol(uefi.protocol.SimpleFileSystem, device) catch return) orelse return;
    const root = file_system.openVolume() catch return;
    volume_root = root;
    log_file = root.open(std.unicode.utf8ToUtf16LeStringLiteral("\\EFI\\adreno\\log.txt"), .read_write_create, .{}) catch null;

}

/// Prints to the console and appends to the log file, flushing after each line.
pub fn say(comptime format: []const u8, args: anytype) void {
    if (out) |writer| writer.print(format, args) catch {};
    var buffer: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch return;
    const file = log_file orelse return;
    _ = file.write(text) catch return;
    file.flush() catch {};
}

fn traceSmc(args: [7]u64) void {
    say("smc 0x{x:0>8} x1 0x{x} x2 0x{x} x3 0x{x}\n", .{ args[0], args[1], args[2], args[3] });
}

fn logLine(line: []const u8) void {
    say("{s}\n", .{line});
}

fn loadInto(comptime path: []const u8, buffer: []u8) ?[]const u8 {
    const root = volume_root orelse return null;
    const file = root.open(std.unicode.utf8ToUtf16LeStringLiteral(path), .read, .{}) catch return null;
    defer file.close() catch {};
    const length = file.read(buffer) catch return null;
    return buffer[0..length];
}

pub fn firmware() ?adreno.session.Firmware {
    return .{
        .gmu = loadInto("\\EFI\\adreno\\gmu.bin", &gmu_buffer) orelse return null,
        .sqe = loadInto("\\EFI\\adreno\\sqe.fw", &sqe_buffer) orelse return null,
        .zap = loadInto("\\EFI\\adreno\\zap.mbn", &zap_buffer) orelse return null,
    };
}

/// True when the firmware memory map has a descriptor for the page at the address.
fn mapCovers(address: u64) bool {
    const boot = std.os.uefi.system_table.boot_services orelse return false;
    const slice = boot.getMemoryMap(&memory_map) catch return false;
    var it = slice.iterator();
    while (it.next()) |descriptor| {
        const end = descriptor.physical_start + descriptor.number_of_pages * 4096;
        if (address >= descriptor.physical_start and address < end) {
            say("memory map: 0x{x} +0x{x} type {s}\n", .{ descriptor.physical_start, descriptor.number_of_pages * 4096, @tagName(descriptor.type) });
            return true;
        }
    }
    say("memory map: no descriptor covers 0x{x}\n", .{address});
    return false;
}

pub fn hooks() adreno.session.Hooks {
    return .{ .log = logLine, .carve_out_mapped = mapCovers };
}

/// Closes the log. After a zap load the system resets, so no other OS finds the loaded state.
pub fn finish(result: []const u8) std.os.uefi.Status {
    say("RESULT: {s}\n", .{result});
    if (log_file) |file| file.close() catch {};
    log_file = null;
    if (std.os.uefi.system_table.boot_services) |boot| boot.stall(5_000_000) catch {};
    if (monitor.dirty) std.os.uefi.system_table.runtime_services.resetSystem(.cold, .success, null);
    return .success;
}
