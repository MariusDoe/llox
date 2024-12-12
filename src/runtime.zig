const std = @import("std");
const Compiler = @import("../src/Compiler.zig");

const Function = *opaque {};
const Dyn = usize;

const Class = extern struct {
    constructor: Function,
    constructor_class: *Class,
    vtable: *const fn (class: *Class, object: *Object, property: usize) callconv(.C) ?Function,
};

const Properties = std.AutoHashMapUnmanaged(usize, Dyn);

const Object = struct {
    class: *Class,
    properties: Properties,
};

const String = struct {
    len: usize,

    fn data(this: *String) []u8 {
        const array: [*]String = @ptrCast(this);
        const unbounded_data: [*]u8 = @ptrCast(array[1..]);
        return unbounded_data[0..this.len];
    }
};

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

export fn allocateObject(class: *Class) *Object {
    const object = allocator.create(Object) catch fail("failed to allocate an object\n");
    object.class = class;
    object.properties = Properties{};
    return object;
}

export fn getProperty(object: *Object, property: usize) Dyn {
    if (object.properties.get(property)) |value| {
        return value;
    }
    if (object.class.vtable(object.class, object, property)) |method| {
        return @intFromPtr(method) | Compiler.closure_heap_tag;
    }
    fail("unknown property\n");
}

export fn setProperty(object: *Object, property: usize, value: Dyn) void {
    object.properties.put(allocator, property, value) catch fail("failed to allocate memory while setting a property\n");
}

export fn addStrings(lhs: *String, rhs: *String) *String {
    const new_len = lhs.len + rhs.len;
    const new_size = @sizeOf(usize) + new_len + 1;
    const allocation = allocator.alignedAlloc(u8, @sizeOf(usize), new_size) catch fail("failed to allocate memory while adding two strings\n");
    const sum: *String = @ptrCast(@alignCast(allocation));
    sum.len = new_len;
    const data = sum.data();
    @memcpy(data[0..lhs.len], lhs.data());
    @memcpy(data[lhs.len..][0..rhs.len], rhs.data());
    allocation[allocation.len - 1] = 0;
    return @ptrCast(sum);
}
