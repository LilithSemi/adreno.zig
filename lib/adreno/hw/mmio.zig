//! Volatile 32 bit access to memory mapped registers at physical addresses.

pub fn read32(address: usize) u32 {
    const register: *const volatile u32 = @ptrFromInt(address);
    return register.*;
}

pub fn write32(address: usize, value: u32) void {
    const register: *volatile u32 = @ptrFromInt(address);
    register.* = value;
}

/// Reads the register, sets the bits in `mask` to the matching bits of `value`, and writes it back.
pub fn update32(address: usize, mask: u32, value: u32) void {
    write32(address, (read32(address) & ~mask) | (value & mask));
}
