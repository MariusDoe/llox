const std = @import("std");
const layout = @import("layout.zig");

const allocator = std.heap.c_allocator;

export fn fail(reason: [*c]const u8) noreturn {
    std.io.getStdErr().writer().print("{s}", .{reason}) catch {};
    std.process.exit(1);
}

export fn assert(condition: bool, reason: [*c]const u8) void {
    if (!condition) {
        fail(reason);
    }
}

fn printStdout(comptime format: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(format, args) catch fail("failed to print");
}

fn printDouble(value: f64) void {
    printStdout("{d}\n", .{value});
}

fn printLiteral(comptime literal: []const u8) void {
    printStdout("{s}\n", .{literal});
}

fn printObject(object: *layout.Object) void {
    printStdout("{s} instance\n", .{object.class.name});
}

fn printString(string: *layout.String) void {
    printStdout("{s}\n", .{string.data()});
}

fn printClosure(closure: *layout.ClosureHeader) void {
    const metadata: *const layout.ClosureMetadata = @ptrFromInt(@intFromPtr(closure.code) - @sizeOf(layout.ClosureMetadata));
    printStdout("{s}\n", .{metadata.name});
}

fn printClass(class: *layout.ClassHeader) void {
    printStdout("{s}\n", .{class.name});
}

export fn print(value: layout.Dyn) void {
    if (value <= layout.heap_tag) {
        return printDouble(@bitCast(value));
    }
    switch (value) {
        layout.nil_encoding => return printLiteral("nil"),
        layout.true_encoding => return printLiteral("true"),
        layout.false_encoding => return printLiteral("false"),
        else => {},
    }
    const tag = value & layout.heap_tag_mask;
    const address = value & layout.address_mask;
    switch (tag) {
        layout.object_heap_tag => printObject(@ptrFromInt(address)),
        layout.string_heap_tag => printString(@ptrFromInt(address)),
        layout.closure_heap_tag => printClosure(@ptrFromInt(address)),
        layout.class_heap_tag => printClass(@ptrFromInt(address)),
        else => unreachable,
    }
}

export fn allocateObject(class: *layout.ClassHeader) *layout.Object {
    const object = allocator.create(layout.Object) catch fail("failed to allocate an object\n");
    object.init(class);
    return object;
}

export fn getProperty(object: *layout.Object, property: usize) layout.Dyn {
    if (object.properties.get(property)) |value| {
        return value;
    }
    if (object.class.vtable(object.class, object, property)) |method| {
        return @intFromPtr(method) | layout.closure_heap_tag;
    }
    fail("unknown property\n");
}

export fn setProperty(object: *layout.Object, property: usize, value: layout.Dyn) void {
    object.properties.put(allocator, property, value) catch fail("failed to allocate memory while setting a property\n");
}

export fn addStrings(lhs: *layout.String, rhs: *layout.String) *layout.String {
    const new_len = lhs.len + rhs.len;
    const len_field_size = layout.String.len_field_size;
    const new_size = len_field_size + new_len + 1;
    const allocation = allocator.alignedAlloc(u8, len_field_size, new_size) catch fail("failed to allocate memory while adding two strings\n");
    const sum: *layout.String = @ptrCast(@alignCast(allocation));
    sum.len = new_len;
    const data = sum.data();
    @memcpy(data[0..lhs.len], lhs.data());
    @memcpy(data[lhs.len..][0..rhs.len], rhs.data());
    allocation[allocation.len - 1] = 0;
    return @ptrCast(sum);
}
