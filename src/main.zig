const std = @import("std");
const Source = @import("Source.zig");
const Parser = @import("Parser.zig");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();
    for (std.os.argv[1..]) |c_path| {
        const path = std.mem.span(c_path);
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const absolute_path = try std.fs.realpath(path, &path_buffer);
        const file = try std.fs.openFileAbsolute(absolute_path, .{ .mode = .read_only });
        defer file.close();
        const content = try file.readToEndAlloc(allocator, std.math.maxInt(usize));
        const source = Source{
            .content = content,
            .path = path,
            .error_writer = std.io.getStdErr().writer().any(),
        };
        defer allocator.free(content);
        var parser = Parser.init(&source, allocator);
        defer parser.deinit();
        const tree = parser.parse() catch |err| {
            if (err == error.compiler_error) continue;
            return err;
        };
        defer tree.deinit();
        try tree.printProgram(std.io.getStdErr().writer(), .{ .whitespace = .indent_2 });
        std.debug.print("\n", .{});
    }
}
