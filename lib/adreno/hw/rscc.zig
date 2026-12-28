//! RSCC and PDC setup that runs once per boot, before the first GMU start.

const mmio = @import("mmio.zig");

pub const rscc_base: usize = 0x03d50000;
pub const pdc_base: usize = 0x0b280000;

pub const Write = struct {
    base: usize,
    offset: usize,
    value: u32,
};

pub const writes = [_]Write{
    .{ .base = rscc_base, .offset = 0x10, .value = 0x0100_0000 },
    .{ .base = rscc_base, .offset = 0x2c, .value = 1 },
    .{ .base = rscc_base, .offset = 0x38, .value = 0 },
    .{ .base = rscc_base, .offset = 0x34, .value = 0 },
    .{ .base = rscc_base, .offset = 0x40, .value = 0 },
    .{ .base = rscc_base, .offset = 0x3c, .value = 0 },
    .{ .base = rscc_base, .offset = 0x48, .value = 0x8000_0021 },
    .{ .base = rscc_base, .offset = 0x44, .value = 0 },
    .{ .base = rscc_base, .offset = 0x400, .value = 0 },
    .{ .base = rscc_base, .offset = 0x20, .value = 0x4520 },
    .{ .base = rscc_base, .offset = 0x24, .value = 0x4510 },
    .{ .base = rscc_base, .offset = 0x28, .value = 0x4514 },
    .{ .base = rscc_base, .offset = 0x550, .value = 0xeaaae5a0 },
    .{ .base = rscc_base, .offset = 0x554, .value = 0xe1a1ebab },
    .{ .base = rscc_base, .offset = 0x558, .value = 0xa2e0a581 },
    .{ .base = rscc_base, .offset = 0x55c, .value = 0xecac82e2 },
    .{ .base = rscc_base, .offset = 0x560, .value = 0x0020edad },
    .{ .base = pdc_base, .offset = 0x4520, .value = 0 },
    .{ .base = pdc_base, .offset = 0x4500, .value = 0x8000_0001 },
};

pub fn read(entry: Write) u32 {
    return mmio.read(u32, entry.base + entry.offset);
}

pub fn apply() void {
    for (writes) |entry| mmio.write(u32, entry.base + entry.offset, entry.value);
}

/// Writes saved values back, in reverse order.
pub fn restore(saved: *const [writes.len]u32) void {
    var index: usize = writes.len;
    while (index > 0) {
        index -= 1;
        mmio.write(u32, writes[index].base + writes[index].offset, saved[index]);
    }
}
