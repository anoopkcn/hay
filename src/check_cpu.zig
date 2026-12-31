const std = @import("std");

pub fn main(init: std.process.Init) u8 {
    const target = std.zig.system.resolveTargetQuery(init.io, .{}) catch return 1;
    const supported = std.Target.x86.featureSetHasAll(target.cpu.features, .{
        .cx16,  .sahf,  .popcnt, .sse3, .ssse3, .sse4_1, .sse4_2,
        .avx,   .avx2,  .bmi,    .bmi2, .f16c,  .fma,    .lzcnt,
        .movbe, .xsave,
    });
    return @intFromBool(!supported);
}
