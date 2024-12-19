const std = @import("std");
const layout = @import("layout.zig");

const allocator = std.heap.c_allocator;

export fn fail(reason: [*c]const u8) noreturn {
    std.io.getStdErr().writer().print("{s}", .{reason}) catch {};
    std.process.exit(1);
}

export fn clock() layout.Dyn {
    const nano = std.time.nanoTimestamp();
    const seconds = @as(f64, @floatFromInt(nano)) / std.time.ns_per_s;
    return @bitCast(seconds);
}

fn printStdout(comptime format: []const u8, args: anytype) void {
    std.io.getStdOut().writer().print(format, args) catch fail("failed to print");
}

fn objectToString(object: *layout.Object) *layout.String {
    return object.class.names.instance_name;
}

fn stringToString(string: *layout.String) *layout.String {
    return string;
}

fn closureToString(closure: *layout.ClosureHeader) *layout.String {
    return closure.metadata().name;
}

fn classToString(class: *layout.ClassHeader) *layout.String {
    return class.names.class_name;
}

extern const nil_literal_string: *layout.String;
extern const true_literal_string: *layout.String;
extern const false_literal_string: *layout.String;

fn nonNumberToString(value: layout.Dyn) *layout.String {
    switch (value) {
        layout.nil_encoding => return nil_literal_string,
        layout.true_encoding => return true_literal_string,
        layout.false_encoding => return false_literal_string,
        else => {},
    }
    const tag = value & layout.heap_tag_mask;
    const address = value & layout.address_mask;
    return switch (tag) {
        layout.object_heap_tag => objectToString(@ptrFromInt(address)),
        layout.string_heap_tag => stringToString(@ptrFromInt(address)),
        layout.closure_heap_tag => closureToString(@ptrFromInt(address)),
        layout.class_heap_tag => classToString(@ptrFromInt(address)),
        else => unreachable,
    };
}

fn printNumber(value: f64) void {
    printStdout("{d}\n", .{value});
}

fn printNonNumber(value: layout.Dyn) void {
    printStdout("{s}\n", .{nonNumberToString(value).data()});
}

export fn print(value: layout.Dyn) void {
    if (layout.isNumber(value)) {
        printNumber(@bitCast(value));
    } else {
        printNonNumber(value);
    }
}

fn numberToString(value: f64) *layout.String {
    const format_float = std.fmt.format_float;
    var buffer: [format_float.bufferSize(.decimal, f64)]u8 = undefined;
    const used = format_float.formatFloat(&buffer, value, .{
        .mode = .decimal,
        .precision = null,
    }) catch fail("failed to format a number");
    return layout.String.from(used, allocator) catch fail("failed to allocate memory while converting a number to a string\n");
}

export fn String(value: layout.Dyn) layout.Dyn {
    const string = if (layout.isNumber(value))
        numberToString(@bitCast(value))
    else
        nonNumberToString(value);
    return @intFromPtr(string) | layout.string_heap_tag;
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

export fn alloc(num_bytes: usize) *opaque {} {
    const slice = allocator.alignedAlloc(u8, layout.word_size, num_bytes) catch fail("failed to allocate memory");
    return @ptrCast(slice.ptr);
}

export fn setIndex(array: *layout.Array, index: usize, value: layout.Dyn) void {
    const needed_len = index + 1;
    const new_len = @max(array.len, needed_len);
    if (array.capacity < needed_len) {
        const new_capacity = @max(needed_len, array.capacity * 3 / 2);
        const new_elements = allocator.alloc(layout.Dyn, new_capacity) catch fail("failed to allocate memory while growing an array");
        @memcpy(new_elements[0..array.len], array.elements[0..array.len]);
        @memset(new_elements[array.len..new_capacity], layout.nil_encoding);
        if (array.capacity != 0) {
            allocator.free(array.elements[0..array.capacity]);
        }
        array.capacity = new_capacity;
        array.elements = @ptrCast(new_elements);
    }
    array.len = new_len;
    array.elements[index] = value;
}

export fn addStrings(lhs: *layout.String, rhs: *layout.String) *layout.String {
    const new_len = lhs.len + rhs.len;
    const sum = layout.String.init(new_len, allocator) catch fail("failed to allocate memory while adding two strings\n");
    @memcpy(sum.data()[0..lhs.len], lhs.data());
    @memcpy(sum.data()[lhs.len..][0..rhs.len], rhs.data());
    return @ptrCast(sum);
}
