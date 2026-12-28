//! Secure monitor calls through the SMC calling convention.

const builtin = @import("builtin");

pub const Result = struct {
    x0: u64,
    x1: u64,
    x2: u64,
    x3: u64,
    x6: u64,
};

pub const Final = struct { status: i64, resumes: u32 };

pub const Failure = struct { function: u64, status: i64, resumes: u32 };

/// State of the calls made to the secure monitor. The caller owns it.
pub const Monitor = struct {
    /// Called with the arguments before every call, so a hang leaves a log line.
    trace: ?*const fn ([7]u64) void = null,
    /// Set before the first call that changes the secure world. The system needs a reset after that.
    dirty: bool = false,
    /// Status word of the last call.
    last_status: u64 = 0,
    /// The last call that returned an error status through `callResuming`.
    failure: ?Failure = null,

    pub fn call(self: *Monitor, args: [7]u64) Result {
        if (self.trace) |hook| hook(args);
        const result = raw(args);
        self.last_status = result.x0;
        return result;
    }

    /// Repeats an interrupted call until it returns a final status.
    pub fn callResuming(self: *Monitor, args: [7]u64) Final {
        var input = args;
        var result = self.call(input);
        var resumes: u32 = 0;
        while (result.x0 == 1 and resumes < resume_limit) : (resumes += 1) {
            input[0] = 1;
            input[6] = result.x6;
            result = self.call(input);
        }
        const final: Final = .{ .status = @bitCast(result.x0), .resumes = resumes };
        if (final.status != 0) self.failure = .{ .function = args[0], .status = final.status, .resumes = resumes };
        return final;
    }
};

pub const resume_limit = 1000;

const not_supported: u64 = @bitCast(@as(i64, -1));

fn raw(args: [7]u64) Result {
    if (builtin.cpu.arch != .aarch64) return .{ .x0 = not_supported, .x1 = 0, .x2 = 0, .x3 = 0, .x6 = 0 };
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
