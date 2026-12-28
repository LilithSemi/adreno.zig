//! Time source for bounded polls, from the generic timer.

const builtin = @import("builtin");

pub fn ticks() u64 {
    if (builtin.cpu.arch != .aarch64) return 0;
    return asm volatile ("mrs %[result], cntvct_el0"
        : [result] "=r" (-> u64),
    );
}

pub fn frequency() u64 {
    if (builtin.cpu.arch != .aarch64) return 1;
    return asm volatile ("mrs %[result], cntfrq_el0"
        : [result] "=r" (-> u64),
    );
}

/// Returns the tick count at which a wait of the given microseconds is over.
pub fn deadline(microseconds: u64) u64 {
    return ticks() + frequency() * microseconds / 1_000_000;
}

pub fn expired(limit: u64) bool {
    return ticks() >= limit;
}

/// Nanoseconds since the counter started.
pub fn nanoseconds() u64 {
    const frequency_hz = frequency();
    const count = ticks();
    return @intCast(@as(u128, count) * 1_000_000_000 / frequency_hz);
}
