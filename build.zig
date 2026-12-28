const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root_module = b.addModule("adreno", .{
        .root_source_file = b.path("lib/adreno.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The raw Darwin syscall layer, imported only by macOS targets.
    const darwin_module: ?*std.Build.Module = if (target.result.os.tag == .macos)
        b.dependency("darwin", .{ .target = target, .optimize = optimize }).module("darwin")
    else
        null;
    if (darwin_module) |module| root_module.addImport("darwin", module);

    if (target.result.os.tag == .linux or target.result.os.tag == .macos) {
        const drm_dep = b.dependency("drm", .{ .target = target, .optimize = optimize });
        root_module.addImport("drm", drm_dep.module("drm"));
    }

    // The shared EFI-console subproject (con_out writer + std.log/panic opt-in).
    const uefi_dep = b.dependency("uefi", .{
        .target = target,
        .optimize = optimize,
    });
    const uefi_module = uefi_dep.module("uefi");

    const tests = b.addTest(.{ .root_module = root_module });
    const test_step = b.step("test", "Run adreno subproject tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Compiles the library and its tests without running them, for cross targets.
    const check_step = b.step("check", "Compile the adreno module and tests without running");
    check_step.dependOn(&tests.step);

    // adreno-info is an executable on Linux and Darwin and a UEFI application on UEFI.
    const is_uefi = target.result.os.tag == .uefi;
    const has_probe = is_uefi or target.result.os.tag == .linux or target.result.os.tag == .macos;
    if (!has_probe) return;

    const exe_name = if (is_uefi) switch (target.result.cpu.arch) {
        .x86_64 => "BOOTX64",
        .aarch64 => "BOOTAA64",
        else => "BOOTEFI",
    } else "adreno-info";

    const info = b.addExecutable(.{
        .name = exe_name,
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/adreno-info.zig"),
            .target = target,
            .optimize = optimize,
            // dyld needs a libSystem load command. The probe still issues raw syscalls.
            .link_libc = if (target.result.os.tag == .macos) true else null,
            .imports = &.{
                .{ .name = "adreno", .module = root_module },
                .{ .name = "uefi", .module = uefi_module },
            },
        }),
    });

    if (darwin_module) |module| info.root_module.addImport("darwin", module);

    {
        const probe_names = [_][]const u8{ "adreno-gem", "adreno-submit" };
        for (probe_names) |name| {
            if (is_uefi and !std.mem.eql(u8, name, "adreno-submit")) continue;
            const probe = b.addExecutable(.{
                .name = name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = if (target.result.os.tag == .macos) true else null,
                    .imports = &.{
                        .{ .name = "adreno", .module = root_module },
                        .{ .name = "uefi", .module = uefi_module },
                    },
                }),
            });
            if (darwin_module) |module| probe.root_module.addImport("darwin", module);
            const probe_install = if (is_uefi)
                b.addInstallArtifact(probe, .{ .dest_dir = .{ .override = .{ .custom = "EFI/adreno" } } })
            else
                b.addInstallArtifact(probe, .{});
            b.getInstallStep().dependOn(&probe_install.step);
        }
    }
    // UEFI artifacts land in EFI/BOOT/ (the removable-media default boot path);
    // Linux artifacts land in bin/.
    const install = if (is_uefi)
        b.addInstallArtifact(info, .{
            .dest_dir = .{ .override = .{ .custom = "EFI/BOOT" } },
        })
    else
        b.addInstallArtifact(info, .{});

    b.getInstallStep().dependOn(&install.step);

    const probe_step = b.step("adreno-info", "Build the adreno-info probe (Linux bin / UEFI EFI/BOOT)");
    probe_step.dependOn(&install.step);

    // A convenience run step (Linux only - the UEFI build is run on the metal).
    if (!is_uefi) {
        const run_probe = b.addRunArtifact(info);
        run_probe.addPassthruArgs();
        const run_step = b.step("run-adreno-info", "Run the adreno-info probe (needs an Adreno GPU)");
        run_step.dependOn(&run_probe.step);
    }
}
