//! Secure monitor calls through the SMC calling convention.

const builtin = @import("builtin");

pub const Result = struct {
    x0: u64,
    x1: u64,
    x2: u64,
    x3: u64,
    x6: u64,
};

/// Called with the arguments before every call, so a hang leaves a log line.
pub var trace: ?*const fn ([7]u64) void = null;

pub fn call(args: [7]u64) Result {
    if (trace) |hook| hook(args);
    if (builtin.cpu.arch != .aarch64) return .{ .x0 = std_not_supported, .x1 = 0, .x2 = 0, .x3 = 0, .x6 = 0 };
    var x0 = args[0];
    var x1 = args[1];
    var x2 = args[2];
    var x3 = args[3];
    var x4 = args[4];
    var x5 = args[5];
    var x6 = args[6];
    asm volatile (".inst 0xd4000003"
        : [x0] "+{x0}" (x0),
          [x1] "+{x1}" (x1),
          [x2] "+{x2}" (x2),
          [x3] "+{x3}" (x3),
          [x4] "+{x4}" (x4),
          [x5] "+{x5}" (x5),
          [x6] "+{x6}" (x6),
        :
        : .{ .memory = true, .x7 = true, .x8 = true, .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .x15 = true, .x16 = true, .x17 = true });
    return .{ .x0 = x0, .x1 = x1, .x2 = x2, .x3 = x3, .x6 = x6 };
}

const std_not_supported: u64 = @bitCast(@as(i64, -1));

pub const resume_limit = 1000;

pub const Final = struct { status: i64, resumes: u32 };

/// Repeats an interrupted call until it returns a final status.
pub fn callResuming(args: [7]u64) Final {
    var input = args;
    var result = call(input);
    var resumes: u32 = 0;
    while (result.x0 == 1 and resumes < resume_limit) : (resumes += 1) {
        input[0] = 1;
        input[6] = result.x6;
        result = call(input);
    }
    return .{ .status = @bitCast(result.x0), .resumes = resumes };
}
