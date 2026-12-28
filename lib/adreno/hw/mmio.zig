//! Volatile access to memory mapped registers at physical addresses. The
//! register type is an unsigned integer or a packed struct of 8, 16, 32 or 64 bits.

fn Bits(comptime T: type) type {
    const bits = @bitSizeOf(T);
    if (bits != 8 and bits != 16 and bits != 32 and bits != 64) @compileError("register type must be 8, 16, 32 or 64 bits");
    return @Int(.unsigned, bits);
}

pub fn read(comptime T: type, address: usize) T {
    const register: *const volatile Bits(T) = @ptrFromInt(address);
    return @bitCast(register.*);
}

pub fn write(comptime T: type, address: usize, value: T) void {
    const register: *volatile Bits(T) = @ptrFromInt(address);
    register.* = @bitCast(value);
}

/// Reads the register, sets the bits in `mask` to the matching bits of `value`, and writes it back.
pub fn update(comptime T: type, address: usize, mask: Bits(T), value: Bits(T)) void {
    const current: Bits(T) = @bitCast(read(T, address));
    write(T, address, @bitCast((current & ~mask) | (value & mask)));
}

test "typed access" {
    var word: u32 = 0x1234_5678;
    const address = @intFromPtr(&word);
    try @import("std").testing.expectEqual(@as(u32, 0x1234_5678), read(u32, address));
    try @import("std").testing.expectEqual(@as(u16, 0x5678), read(u16, address));
    write(u8, address, 0xff);
    update(u32, address, 0xff00, 0xab00);
    try @import("std").testing.expectEqual(@as(u32, 0x1234_abff), word);
}
