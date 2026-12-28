//! The OS seam. Linux and Darwin reach the GPU through the msm render node.
//! UEFI and freestanding drive the hardware directly.

const builtin = @import("builtin");

pub const Error = error{
    NoDevice,
    InvalidArgument,
    AccessDenied,
    Busy,
    TimedOut,
    NotSupported,
    Unexpected,
};

pub const Options = switch (builtin.os.tag) {
    .linux, .macos => @import("transport/kernel.zig").Options,
    .uefi, .freestanding => @import("transport/freestanding.zig").Options,
    else => |t| @compileError("adreno has no transport for " ++ @tagName(t)),
};

pub const Transport = switch (builtin.os.tag) {
    .linux, .macos => @import("transport/kernel.zig").Transport,
    .uefi, .freestanding => @import("transport/freestanding.zig").Transport,
    else => |t| @compileError("adreno has no transport for " ++ @tagName(t)),
};
