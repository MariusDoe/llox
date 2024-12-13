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
