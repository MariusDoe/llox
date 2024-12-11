const std = @import("std");
const Compiler = @import("Compiler.zig");
const Source = @import("Source.zig");
const Parser = @import("Parser.zig");
const Transformer = @import("Transformer.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();
    for (std.os.argv[1..]) |c_path| {
        const path = std.mem.span(c_path);
        const PathBuffer = [std.fs.max_path_bytes]u8;
        var absolute_path_buffer: PathBuffer = undefined;
        const absolute_path = try std.fs.realpath(path, &absolute_path_buffer);
        const file = try std.fs.openFileAbsolute(absolute_path, .{ .mode = .read_only });
        defer file.close();
        const content = try file.readToEndAlloc(allocator, std.math.maxInt(usize));
        defer allocator.free(content);
        const source = Source{
            .content = content,
            .path = path,
            .error_writer = std.io.getStdErr().writer().any(),
        };
        var object_file_path_buffer: PathBuffer = undefined;
        const object_file_path = withExtension(absolute_path, ".o", &object_file_path_buffer);
        process(&source, object_file_path, allocator) catch |err| {
            if (err == error.compiler_error) continue;
            return err;
        };
    }
}

fn withExtension(source: []const u8, new_extension: []const u8, buffer: []u8) [:0]u8 {
    const old_extension = std.fs.path.extension(source);
    const old_extension_start = @intFromPtr(old_extension.ptr) - @intFromPtr(source.ptr);
    std.mem.copyForwards(u8, buffer, source[0..old_extension_start]);
    std.mem.copyForwards(u8, buffer[old_extension_start..], new_extension);
    const end = old_extension_start + new_extension.len;
    buffer[end] = 0;
    return buffer[0..end :0];
}

fn process(source: *const Source, object_file_path: [:0]const u8, allocator: std.mem.Allocator) anyerror!void {
    var parser = Parser.init(source, allocator);
    const ast = try parser.parse();
    defer ast.deinit();
    const mir = try Transformer.transform(ast, allocator);
    defer mir.deinit();
    var compiler = try Compiler.init(mir, object_file_path, allocator);
    defer compiler.deinit();
    compiler.compile() catch |err| {
        if (err == error.llvm_error) {
            try std.io.getStdErr().writer().print("LLVM error: {s}\n", .{compiler.llvm_error});
        } else {
            return err;
        }
    };
}
