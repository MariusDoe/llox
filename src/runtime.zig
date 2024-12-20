const std = @import("std");
const layout = @import("layout.zig");

const Allocator = std.mem.Allocator;
pub const allocator = Allocator{
    .ptr = undefined,
    .vtable = &allocator_vtable,
};
const allocator_vtable = Allocator.VTable{
    .alloc = GCAllocator.alloc,
    .resize = GCAllocator.resize,
    .free = GCAllocator.free,
};

extern fn GC_init() void;
extern fn GC_deinit() void;
extern fn GC_memalign(alignment: usize, num_bytes: usize) ?[*]u8;
extern fn GC_free(pointer: [*]u8) void;

const GCAllocator = struct {
    fn alloc(
        _: *anyopaque,
        len: usize,
        log2_align: u8,
        return_address: usize,
    ) ?[*]u8 {
        _ = return_address;
        return GC_memalign(@as(usize, 1) << @intCast(log2_align), len);
    }

    fn resize(
        _: *anyopaque,
        buf: []u8,
        log2_buf_align: u8,
        new_len: usize,
        return_address: usize,
    ) bool {
        _ = log2_buf_align;
        _ = return_address;
        return new_len <= buf.len;
    }

    fn free(
        _: *anyopaque,
        buf: []u8,
        log2_buf_align: u8,
        return_address: usize,
    ) void {
        _ = log2_buf_align;
        _ = return_address;
        GC_free(buf.ptr);
    }
};

export fn startProgram() void {
    GC_init();
}

export fn endProgram() noreturn {
    GC_deinit();
    std.process.exit(0);
}

export fn fail(reason: [*c]const u8) noreturn {
    std.io.getStdErr().writer().print("{s}", .{reason}) catch {};
    std.process.exit(1);
}

export fn clock() layout.Dyn {
    const nano = std.time.nanoTimestamp();
    const seconds = @as(f64, @floatFromInt(nano)) / std.time.ns_per_s;
    return @bitCast(seconds);
}

fn numberToString(value: f64) !*layout.String {
    const format_float = std.fmt.format_float;
    var buffer: [format_float.bufferSize(.decimal, f64)]u8 = undefined;
    const used = try format_float.formatFloat(&buffer, value, .{
        .mode = .decimal,
        .precision = null,
    });
    return try layout.String.from(used, allocator);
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

fn arrayToString(array: *layout.Array) !*layout.String {
    var buffer = std.ArrayListAligned(u8, layout.word_size).init(allocator);
    const writer = buffer.writer();
    try writer.writeByteNTimes(0, layout.String.len_field_size);
    try printArray(writer.any(), array);
    try writer.writeByte(0); // null-terminator
    const allocation = try buffer.toOwnedSlice();
    return layout.String.fromAllocation(allocation);
}

extern var nil_literal_string: layout.String;
extern var true_literal_string: layout.String;
extern var false_literal_string: layout.String;

fn valueToString(value: layout.Dyn) !*layout.String {
    if (layout.isNumber(value)) {
        return try numberToString(@bitCast(value));
    }
    switch (value) {
        layout.nil_encoding => return &nil_literal_string,
        layout.true_encoding => return &true_literal_string,
        layout.false_encoding => return &false_literal_string,
        else => {},
    }
    const tag = value & layout.heap_tag_mask;
    const address = value & layout.address_mask;
    return switch (tag) {
        layout.object_heap_tag => objectToString(@ptrFromInt(address)),
        layout.string_heap_tag => stringToString(@ptrFromInt(address)),
        layout.closure_heap_tag => closureToString(@ptrFromInt(address)),
        layout.class_heap_tag => classToString(@ptrFromInt(address)),
        layout.array_heap_tag => try arrayToString(@ptrFromInt(address)),
        else => unreachable,
    };
}

fn printNumber(writer: std.io.AnyWriter, value: f64) !void {
    try writer.print("{d}", .{value});
}

fn printArray(writer: std.io.AnyWriter, array: *layout.Array) !void {
    try writer.print("[", .{});
    var first = true;
    for (array.elements[0..array.len]) |element| {
        if (first) {
            first = false;
        } else {
            try writer.print(", ", .{});
        }
        try printValue(writer, element);
    }
    try writer.print("]", .{});
}

fn printValue(writer: std.io.AnyWriter, value: layout.Dyn) anyerror!void {
    if (layout.isNumber(value)) {
        try printNumber(writer, @bitCast(value));
        return;
    }
    const tag = value & layout.heap_tag_mask;
    const address = value & layout.address_mask;
    if (tag == layout.array_heap_tag) {
        try printArray(writer, @ptrFromInt(address));
        return;
    }
    const string = try valueToString(value);
    try writer.print("{s}", .{string.data()});
}

fn printStdout(value: layout.Dyn) !void {
    const writer = std.io.getStdOut().writer();
    try printValue(writer.any(), value);
    try writer.print("\n", .{});
}

export fn print(value: layout.Dyn) void {
    printStdout(value) catch fail("failed to print a value");
}

export fn String(value: layout.Dyn) layout.Dyn {
    const string = valueToString(value) catch fail("failed to convert a value to a string\n");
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

export fn alloc(num_bytes: usize) [*]u8 {
    const slice = allocator.alignedAlloc(u8, layout.word_size, num_bytes) catch fail("failed to allocate memory");
    return slice.ptr;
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
