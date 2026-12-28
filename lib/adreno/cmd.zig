//! Command stream packets for the a6xx and a7xx command processor.

const std = @import("std");

pub const Opcode = enum(u7) {
    mem_write = 0x3d,
};

/// Odd parity bit: set when the value has an even number of one bits.
fn parity(value: u32) u32 {
    return @intFromBool(@popCount(value) % 2 == 0);
}

/// The header of a type 7 packet followed by `count` data words.
pub fn packet7(opcode: Opcode, count: u15) u32 {
    const code: u32 = @backingInt(opcode);
    return 0x70000000 | @as(u32, count) | parity(count) << 15 | code << 16 | parity(code) << 23;
}

pub const mem_write_words = 4;

/// Writes `value` to the GPU address `address`.
pub fn memWrite(address: u64, value: u32) [mem_write_words]u32 {
    return .{
        packet7(.mem_write, 3),
        @truncate(address),
        @truncate(address >> 32),
        value,
    };
}

test "mem_write header matches the packet in the x1-85 bring-up capture" {
    try std.testing.expectEqual(@as(u32, 0x703d8003), packet7(.mem_write, 3));
}

test "memWrite splits the address into low and high words" {
    const words = memWrite(0x1_0000_0800, 0x600dc0de);
    try std.testing.expectEqualSlices(u32, &.{ 0x703d8003, 0x800, 0x1, 0x600dc0de }, &words);
}
