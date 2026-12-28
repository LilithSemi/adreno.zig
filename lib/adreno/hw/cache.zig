//! Data cache maintenance for memory that a device reads.

const builtin = @import("builtin");

const line = 64;

pub fn cleanRange(address: usize, length: usize) void {
    if (builtin.cpu.arch != .aarch64) return;
    var cursor = address & ~@as(usize, line - 1);
    const end = address + length;
    while (cursor < end) : (cursor += line) {
        asm volatile ("dc cvac, %[addr]"
            :
            : [addr] "r" (cursor),
            : .{ .memory = true });
    }
    asm volatile ("dsb sy" ::: .{ .memory = true });
}

/// Cleans and invalidates, so the CPU reads what a device wrote.
pub fn flushRange(address: usize, length: usize) void {
    if (builtin.cpu.arch != .aarch64) return;
    var cursor = address & ~@as(usize, line - 1);
    const end = address + length;
    while (cursor < end) : (cursor += line) {
        asm volatile ("dc civac, %[addr]"
            :
            : [addr] "r" (cursor),
            : .{ .memory = true });
    }
    asm volatile ("dsb sy" ::: .{ .memory = true });
}
