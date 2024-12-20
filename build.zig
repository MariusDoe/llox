const std = @import("std");
const layout = @import("src/layout.zig");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const llvm19 = b.addStaticLibrary(.{
        .name = "llvm19",
        .target = target,
        .optimize = optimize,
    });
    llvm19.addCSourceFile(.{
        .file = b.path("src/llvm19.cpp"),
    });
    llvm19.linkLibCpp();

    const exe = b.addExecutable(.{
        .name = "llox",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    b.installArtifact(exe);
    exe.linkLibrary(llvm19);
    exe.linkSystemLibrary2("LLVM", .{ .needed = true });
    exe.linkSystemLibrary2("c", .{ .needed = true });

    const gc_flags: []const u8 = try std.fmt.allocPrint(b.allocator, "-DPOINTER_MASK={} -DDONT_USE_ATEXIT", .{layout.address_mask});
    defer b.allocator.free(gc_flags);
    const bdwgc = b.dependency("bdwgc", .{
        .CFLAGS_EXTRA = gc_flags,
        .BUILD_SHARED_LIBS = false,
        .enable_threads = false,
    });
    const gc = bdwgc.artifact("gc");
    const gc_include = gc.getEmittedIncludeTree();
    b.installArtifact(gc);

    const runtime = b.addStaticLibrary(.{
        .name = "llox_runtime",
        .root_source_file = b.path("src/runtime.zig"),
        .target = target,
        .optimize = optimize,
    });
    runtime.bundle_compiler_rt = true;
    b.installArtifact(runtime);
    runtime.linkSystemLibrary2("c", .{ .needed = true });
    runtime.addSystemIncludePath(gc_include);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run unit tests");
    _ = test_step;
}
