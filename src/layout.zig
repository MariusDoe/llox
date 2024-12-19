const std = @import("std");

pub const true_encoding = 0xfffffffffffffffd;
pub const false_encoding = 0xfffffffffffffffe;
pub const nil_encoding = 0xffffffffffffffff;
// heap_tag == largest integer representation of double that is not NaN (positive infinity)
pub const heap_tag = 0xfff0000000000000;
pub const object_tag = 0;
pub const array_tag = 1;
pub const closure_tag = 2;
pub const class_tag = 3;
pub const string_tag = 4;
pub const object_heap_tag = heap_tag | object_tag;
pub const array_heap_tag = heap_tag | array_tag;
pub const closure_heap_tag = heap_tag | closure_tag;
pub const class_heap_tag = heap_tag | class_tag;
pub const string_heap_tag = heap_tag | string_tag;
pub const heap_tag_mask = object_heap_tag | array_heap_tag | closure_heap_tag | class_heap_tag | string_heap_tag;
pub const address_mask = ~@as(usize, heap_tag_mask);

pub fn isNumber(value: Dyn) bool {
    return value <= heap_tag;
}

pub const word_size = @sizeOf(usize);

fn bytesToWords(comptime num_bytes: usize) usize {
    comptime std.debug.assert(num_bytes % word_size == 0);
    return num_bytes / word_size;
}

pub fn fieldIndex(comptime T: type, comptime name: []const u8) usize {
    return bytesToWords(@offsetOf(T, name));
}

pub fn numFields(comptime T: type) usize {
    return bytesToWords(@sizeOf(T));
}

pub const Dyn = usize;

pub const Properties = std.AutoHashMapUnmanaged(usize, Dyn);

// can't be packed or extern because Properties isn't
pub const Object = struct {
    class: *ClassHeader,
    properties: Properties,

    pub fn init(this: *Object, class: *ClassHeader) void {
        this.class = class;
        this.properties = .{};
    }
};

pub const Array = struct {
    len: usize,
    capacity: usize,
    elements: [*]Dyn,
};

pub const String = packed struct {
    len: LenType,

    const LenType = usize;
    pub const len_field_size = @sizeOf(LenType);

    pub fn lenForSize(size: usize) usize {
        return size - len_field_size - 1;
    }

    pub fn sizeForLen(len: usize) usize {
        return len_field_size + len + 1;
    }

    pub fn init(len: usize, allocator: std.mem.Allocator) !*String {
        const allocation = try allocator.alignedAlloc(u8, len_field_size, sizeForLen(len));
        return fromAllocation(allocation);
    }

    pub fn deinit(this: *String, allocator: std.mem.Allocator) void {
        allocator.free(this.allocatedSlice());
    }

    pub fn from(string: []const u8, allocator: std.mem.Allocator) !*String {
        const this = try init(string.len, allocator);
        @memcpy(this.data(), string);
        return this;
    }

    pub fn fromAllocation(allocation: []align(len_field_size) u8) *String {
        const this: *String = @ptrCast(allocation.ptr);
        allocation[allocation.len - 1] = 0;
        this.len = lenForSize(allocation.len);
        return this;
    }

    pub fn data(this: *String) []u8 {
        const array: [*]String = @ptrCast(this);
        const unbounded_data: [*]u8 = @ptrCast(array[1..]);
        return unbounded_data[0..this.len];
    }

    pub fn allocatedSlice(this: *String) []align(word_size) u8 {
        return @as([*]align(word_size) u8, @ptrCast(this))[0..this.allocatedSize()];
    }

    pub fn allocatedSize(this: *String) usize {
        return sizeForLen(this.len);
    }
};

pub const ClosureHeader = packed struct {
    code: *const fn (closure: *ClosureHeader, ...) callconv(.C) Dyn,

    pub fn metadata(this: *ClosureHeader) *ClosureMetadata {
        return @ptrFromInt(@intFromPtr(this.code) - @sizeOf(ClosureMetadata));
    }
};

pub const MethodClosure = packed struct {
    header: ClosureHeader,
    this: *Object,
    class: *ClassHeader,
};

pub const FunctionClosure = packed struct {
    header: ClosureHeader,
    first_upvalue: *Dyn,
};

pub const ClosureMetadata = packed struct {
    name: *String,
    num_parameters: usize,

    comptime {
        std.debug.assert(@sizeOf(ClosureMetadata) % word_size == 0); // should only have word-sized fields
    }
};

pub const ClassNames = packed struct {
    class_name: *String,
    instance_name: *String,
};

pub const ClassHeader = packed struct {
    header: ClosureHeader,
    constructor_class: *ClassHeader,
    names: *ClassNames,
    vtable: *const fn (class: *ClassHeader, object: *Object, property: usize) callconv(.C) ?*ClosureHeader,
};

pub const ClassWithoutSuper = packed struct {
    header: ClassHeader,
    first_upvalue: *Dyn,
};

pub const ClassWithSuper = packed struct {
    header: ClassHeader,
    superclass: *ClassHeader,
    first_upvalue: *Dyn,
};

pub const function_context_parameter_index = 0;
pub const function_parameters_start_index = 1;
