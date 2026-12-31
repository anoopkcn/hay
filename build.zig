const std = @import("std");
const package = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // "zig build --release" builds for speed.
    const optimize = b.option(std.builtin.Optimize, "optimize", "Optimization mode for the library and CLI") orelse switch (b.graph.release_mode) {
        .safe => .safe,
        .small => .small,
        else => b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast }),
    };

    // The version is set in build.zig.zon, and "hay --version" prints it.
    const options = b.addOptions();
    options.addOption([]const u8, "version", package.version);

    const lib_root = b.path("src/libhay/root.zig");
    const cli_root = b.path("src/cli/main.zig");
    const lib = b.addModule("hay", .{
        .root_source_file = lib_root,
        .target = target,
        .optimize = optimize,
    });
    const example = b.addExecutable(.{
        .name = "hay-example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/search.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "hay", .module = lib }},
        }),
    });
    const run_example = b.addRunArtifact(example);
    run_example.setCwd(b.path("."));
    b.step("example", "Run the Zig library example").dependOn(&run_example.step);

    const exe = b.addExecutable(.{
        .name = "hay",
        .root_module = b.createModule(.{
            .root_source_file = cli_root,
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "build_options", .module = options.createModule() }, .{ .name = "hay", .module = lib } },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run hay").dependOn(&run.step);

    const bench = b.addExecutable(.{
        .name = "hay-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bench.zig"),
            .imports = &.{.{ .name = "hay", .module = b.createModule(.{ .root_source_file = lib_root }) }},
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("bench", "Time searches over a file of lines").dependOn(&run_bench.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lib })).step);

    const libraries = b.step("lib", "Install static and shared libhay and the C header");
    const test_lib = b.step("test-lib", "Test the Zig and C examples and both C libraries");
    test_lib.dependOn(&run_example.step);
    libraries.dependOn(&b.addInstallHeaderFile(b.path("include/hay.h"), "hay.h").step);
    for ([_]std.builtin.LinkMode{ .static, .dynamic }) |linkage| {
        const library = b.addLibrary(.{
            .name = "hay",
            .linkage = linkage,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/libhay/c.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "hay", .module = lib }},
            }),
        });
        if (linkage == .static) library.bundle_compiler_rt = true;
        libraries.dependOn(&b.addInstallArtifact(library, .{}).step);
        for ([_][]const u8{ "tests/library.c", "examples/search.c" }) |file| {
            const consumer = b.addExecutable(.{
                .name = b.fmt("hay-{s}-{s}", .{ std.fs.path.stem(file), @tagName(linkage) }),
                .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
            });
            consumer.root_module.addIncludePath(b.path("include"));
            consumer.root_module.addCSourceFile(.{ .file = b.path(file), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" } });
            consumer.root_module.linkLibrary(library);
            const check = b.addRunArtifact(consumer);
            check.setCwd(b.path("."));
            test_lib.dependOn(&check.step);
        }
    }

    const release = b.step("release", "Pack a binary for each platform in zig-out/releases");
    const v3: std.Target.Query.CpuModel = .{ .explicit = &std.Target.x86.cpu.x86_64_v3 };
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux },
        .{ .cpu_arch = .aarch64, .os_tag = .linux },
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .cpu_model = v3 },
        .{ .cpu_arch = .x86_64, .os_tag = .macos, .cpu_model = v3 },
    }) |query| {
        const release_target = b.resolveTargetQuery(query);
        const release_exe = b.addExecutable(.{
            .name = "hay",
            .root_module = b.createModule(.{
                .root_source_file = cli_root,
                .target = release_target,
                .optimize = .ReleaseFast,
                .strip = true,
                .imports = &.{ .{ .name = "build_options", .module = options.createModule() }, .{ .name = "hay", .module = b.createModule(.{ .root_source_file = lib_root }) } },
            }),
        });
        const t = release_target.result;
        const specialized = query.cpu_model == .explicit;
        const arch = if (specialized) t.cpu.model.name else @tagName(t.cpu.arch);
        const name = b.fmt("hay-{s}-{t}.tar.gz", .{ arch, t.os.tag });
        const tar = b.addSystemCommand(&.{ "tar", "-czf" });
        const archive = tar.addOutputFileArg(name);
        tar.addArg("-C");
        if (specialized) {
            const check = b.addExecutable(.{
                .name = "hay-check-cpu",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/check_cpu.zig"),
                    .target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = t.os.tag }),
                    .optimize = .ReleaseSmall,
                    .strip = true,
                }),
            });
            const files = b.addWriteFiles();
            _ = files.addCopyFile(release_exe.getEmittedBin(), "hay");
            _ = files.addCopyFile(check.getEmittedBin(), "hay-check-cpu");
            tar.addDirectoryArg(files.getDirectory());
            tar.addArgs(&.{ "hay", "hay-check-cpu" });
        } else {
            tar.addDirectoryArg(release_exe.getEmittedBinDirectory());
            tar.addArg("hay");
        }
        release.dependOn(&b.addInstallFileWithDir(archive, .{ .custom = "releases" }, name).step);
    }
}
