const std = @import("std");
const package = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // "zig build --release" builds for speed.
    const optimize = switch (b.graph.release_mode) {
        .safe => .safe,
        .small => .small,
        else => b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast }),
    };

    // The version is set in build.zig.zon, and "hay --version" prints it.
    const options = b.addOptions();
    options.addOption([]const u8, "version", package.version);

    const exe = b.addExecutable(.{
        .name = "hay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "build_options", .module = options.createModule() }},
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
            .target = target,
            .optimize = .ReleaseFast,
        }),
    });
    const run_bench = b.addRunArtifact(bench);
    run_bench.addPassthruArgs();
    b.step("bench", "Time searches over a file of lines").dependOn(&run_bench.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);

    // The archives that install.sh downloads, named hay-<arch>-<os>.tar.gz.
    // Each is built for the baseline CPU of its architecture, so the x86_64
    // ones run without AVX2, at the cost of up to 20% of the search speed.
    const release = b.step("release", "Pack a binary for each platform in zig-out/releases");
    for ([_]std.Target.Query{
        .{ .cpu_arch = .x86_64, .os_tag = .linux },
        .{ .cpu_arch = .aarch64, .os_tag = .linux },
        .{ .cpu_arch = .x86_64, .os_tag = .macos },
        .{ .cpu_arch = .aarch64, .os_tag = .macos },
    }) |query| {
        const release_target = b.resolveTargetQuery(query);
        const release_exe = b.addExecutable(.{
            .name = "hay",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = release_target,
                .optimize = .ReleaseFast,
                .strip = true,
                .imports = &.{.{ .name = "build_options", .module = options.createModule() }},
            }),
        });
        const t = release_target.result;
        const name = b.fmt("hay-{t}-{t}.tar.gz", .{ t.cpu.arch, t.os.tag });
        const tar = b.addSystemCommand(&.{ "tar", "-czf" });
        const archive = tar.addOutputFileArg(name);
        tar.addArg("-C");
        tar.addDirectoryArg(release_exe.getEmittedBinDirectory());
        tar.addArg("hay");
        release.dependOn(&b.addInstallFileWithDir(archive, .{ .custom = "releases" }, name).step);
    }
}
