const std = @import("std");
const Span = @import("Span.zig");

const This = @This();

content: []u8,
path: []u8,
error_writer: std.io.AnyWriter,

pub fn printMessage(this: This, span: Span, comptime format: []const u8, args: anytype) anyerror!void {
    var line_start: usize = 0;
    var line_end: usize = 0;
    var line: usize = 0;
    while (line_end <= this.content.len) : (line_end += 1) {
        if (line_end < this.content.len and this.content[line_end] != '\n') continue;
        line += 1;
        if (span.start > line_end) {
            line_start = line_end + 1;
            continue;
        }
        if (span.start >= line_start) {
            const column = span.start - line_start + 1;
            try this.error_writer.print("{s}:{}:{}: ", .{ this.path, line, column });
            try this.error_writer.print(format, args);
            try this.error_writer.writeByte('\n');
        }
        try this.error_writer.print("{:>7}  {s}\n", .{ line, this.content[line_start..line_end] });
        const indent = 9;
        try this.error_writer.writeByteNTimes(' ', indent);
        var tilde_start = @max(line_start, span.start);
        const tilde_end = @min(line_end, span.end);
        try this.error_writer.writeByteNTimes(' ', tilde_start - line_start);
        if (tilde_start == span.start) {
            try this.error_writer.writeByte('^');
            tilde_start += 1;
        }
        if (tilde_start < tilde_end) {
            try this.error_writer.writeByteNTimes('~', tilde_end - tilde_start);
        }
        try this.error_writer.writeByte('\n');
        if (line_end >= span.end) break;
        line_start = line_end + 1;
    }
}

pub fn fail(this: This, span: Span, comptime format: []const u8, args: anytype) anyerror!noreturn {
    try this.printMessage(span, format, args);
    return error.compiler_error;
}

pub fn len(this: This) usize {
    return this.content.len;
}

pub fn get(this: This, index: usize) ?u8 {
    if (index >= this.content.len) {
        return null;
    }
    return this.content[index];
}

pub fn getSpan(this: This, span: Span) []const u8 {
    return span.get(this.content);
}
