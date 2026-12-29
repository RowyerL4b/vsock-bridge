// vsock-bridge
// Copyright (c) 2026 Rowyer L4b (https://github.com/RowyerL4b)
// Licensed under the MIT License

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .none,
    });

    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .ReleaseFast,
    });

    // 1. Host Bridge Binary
    const host_exe = b.addExecutable(.{
        .name = "vsock-bridge-host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("vsock-bridge-host.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
        }),
    });
    b.installArtifact(host_exe);

    // 2. Guest Bridge Binary
    const guest_exe = b.addExecutable(.{
        .name = "vsock-bridge-guest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("vsock-bridge-guest.zig"),
            .target = target,
            .optimize = optimize,
            .strip = true,
        }),
    });
    b.installArtifact(guest_exe);

    // 3. Unit & Kernel Splice Tests
    const core_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("vsock-bridge-core.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_core_tests = b.addRunArtifact(core_tests);
    const test_step = b.step("test", "Run unit and kernel splice tests");
    test_step.dependOn(&run_core_tests.step);
}
