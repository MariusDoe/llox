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

pub const word_size = @sizeOf(usize);

pub fn fieldIndex(comptime T: type, comptime name: []const u8) usize {
    const offset = @offsetOf(T, name);
    if (offset % word_size != 0) {
        @compileError("field is not aligned to word size");
    }
    return offset / word_size;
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

    pub fn data(this: *String) []u8 {
        const array: [*]String = @ptrCast(this);
        const unbounded_data: [*]u8 = @ptrCast(array[1..]);
        return unbounded_data[0..this.len];
    }
};

pub const ClosureHeader = packed struct {
    code: *const fn (closure: *ClosureHeader, ...) callconv(.C) Dyn,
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
    name: [*c]const u8,
    num_parameters: usize,

    comptime {
        if (@sizeOf(ClosureMetadata) % word_size != 0) {
            @compileError("ClosureMetadata should only have word-sized fields");
        }
    }
    pub const num_fields = @sizeOf(ClosureMetadata) / word_size;
};

pub const ClassHeader = packed struct {
    header: ClosureHeader,
    constructor_class: *ClassHeader,
    name: [*c]const u8,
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
