const std = @import("std");
const Source = @import("Source.zig");
const Span = @import("Span.zig");
const Ref = @import("Ref.zig").Ref;
const Token = @import("Token.zig");
const LinkedRefStore = @import("store.zig").LinkedRefStore;

pub const Tree = struct {
    pub const Statements = LinkedRefStore(Statement);
    pub const Expressions = LinkedRefStore(Expression);
    pub const Methods = LinkedRefStore(Function);
    pub const Parameters = LinkedRefStore(Span);

    source: *const Source,
    statements: Statements,
    expressions: Expressions,
    methods: Methods,
    parameters: Parameters,
    program: Statements.ListStart,

    pub fn init(source: *const Source, allocator: std.mem.Allocator) Tree {
        return .{
            .source = source,
            .statements = Statements.init(allocator),
            .expressions = Expressions.init(allocator),
            .methods = Methods.init(allocator),
            .parameters = Parameters.init(allocator),
            .program = Statements.ListStart.initEmpty(),
        };
    }

    pub fn deinit(this: Tree) void {
        this.statements.deinit();
        this.expressions.deinit();
        this.methods.deinit();
        this.parameters.deinit();
    }

    pub fn print(this: Tree, value: anytype, writer: anytype, comptime options: std.json.StringifyOptions) !void {
        const stream = std.json.writeStream(writer, options);
        var printer = Printer(@TypeOf(stream)){ .jws = stream, .tree = &this };
        try printer.print(value);
    }

    pub fn printProgram(this: Tree, writer: anytype, comptime options: std.json.StringifyOptions) !void {
        try this.print(this.program, writer, options);
    }

    fn Printer(JWS: type) type {
        return struct {
            tree: *const Tree,
            jws: JWS,

            const This = @This();

            pub fn print(this: *This, value: anytype) anyerror!void {
                const T = @TypeOf(value);
                inline for (
                    .{ Statements, Expressions, Methods, Parameters },
                    .{ this.tree.statements, this.tree.expressions, this.tree.methods, this.tree.parameters },
                ) |List, list| {
                    if (T == List.Ref) {
                        try this.print(list.at(value));
                        return;
                    }
                    if (T == List.Ref.Optional) {
                        try this.print(list.get(value));
                        return;
                    }
                    if (T == List.ListStart) {
                        try this.jws.beginArray();
                        var iter = list.iterate(value);
                        while (iter.next()) |element| {
                            try this.print(element);
                        }
                        try this.jws.endArray();
                        return;
                    }
                }
                if (T == Span) {
                    if (value.isNull()) {
                        try this.jws.write(null);
                    } else {
                        try this.jws.write(this.tree.source.getSpan(value));
                    }
                    return;
                }
                if (T == String) {
                    try this.jws.write(struct { value: []const u8 }{
                        .value = value.get(this.tree.source.content),
                    });
                    return;
                }
                // largely copied from https://github.com/ziglang/zig/blob/cf90dfd3098bef5b3c22d5ab026173b3c357f2dd/lib/std/json/stringify.zig#L461-L579
                switch (@typeInfo(T)) {
                    .Optional => {
                        if (value) |non_null| {
                            try this.print(non_null);
                        } else {
                            try this.jws.write(null);
                        }
                    },
                    .Union => |info| {
                        if (info.tag_type) |UnionTagType| {
                            try this.jws.beginObject();
                            inline for (info.fields) |field| {
                                if (value == @field(UnionTagType, field.name)) {
                                    try this.jws.objectField(field.name);
                                    if (field.type == void) {
                                        // void value is {}
                                        try this.jws.beginObject();
                                        try this.jws.endObject();
                                    } else {
                                        try this.print(@field(value, field.name));
                                    }
                                    break;
                                }
                            } else {
                                unreachable; // No active tag?
                            }
                            try this.jws.endObject();
                        } else {
                            @compileError("Unable to stringify untagged union '" ++ @typeName(T) ++ "'");
                        }
                    },
                    .Struct => |info| {
                        if (std.meta.hasFn(T, "jsonStringify")) {
                            return value.jsonStringify(this.jws);
                        }

                        if (info.is_tuple) {
                            try this.jws.beginArray();
                        } else {
                            try this.jws.beginObject();
                        }
                        inline for (info.fields) |field| {
                            // don't include void fields
                            if (field.type == void) continue;

                            var emit_field = true;

                            // don't include optional fields that are null when emit_null_optional_fields is set to false
                            if (@typeInfo(field.type) == .Optional) {
                                if (this.jws.options.emit_null_optional_fields == false) {
                                    if (@field(value, field.name) == null) {
                                        emit_field = false;
                                    }
                                }
                            }

                            if (emit_field) {
                                if (!info.is_tuple) {
                                    try this.jws.objectField(field.name);
                                }
                                try this.print(@field(value, field.name));
                            }
                        }
                        if (info.is_tuple) {
                            try this.jws.endArray();
                        } else {
                            try this.jws.endObject();
                        }
                    },
                    .Pointer => |info| switch (info.size) {
                        .One => switch (@typeInfo(info.child)) {
                            .Array => {
                                // Coerce `*[N]T` to `[]const T`.
                                const Slice = []const std.meta.Elem(info.child);
                                try this.print(@as(Slice, value));
                            },
                            else => {
                                try this.print(value.*);
                            },
                        },
                        .Many, .Slice => {
                            if (info.size == .Many and info.sentinel == null)
                                @compileError("unable to stringify type '" ++ @typeName(T) ++ "' without sentinel");
                            const slice = if (info.size == .Many) std.mem.span(value) else value;

                            if (info.child == u8) {
                                // This is a []const u8, or some similar Zig string.
                                if (!this.jws.options.emit_strings_as_arrays and std.unicode.utf8ValidateSlice(slice)) {
                                    try this.jws.stringValue(slice);
                                    return;
                                }
                            }

                            try this.jws.beginArray();
                            for (slice) |x| {
                                try this.print(x);
                            }
                            try this.jws.endArray();
                        },
                        else => @compileError("Unable to stringify type '" ++ @typeName(T) ++ "'"),
                    },
                    .Array => {
                        // Coerce `[N]T` to `*const [N]T` (and then to `[]const T`).
                        return this.print(&value);
                    },
                    else => {
                        try this.jws.write(value);
                    },
                }
            }
        };
    }
};

pub const StatementRef = Tree.Statements.Ref;
pub const ExpressionRef = Tree.Expressions.Ref;

pub const Statement = struct {
    kind: StatementKind,
    span: Span,
};

pub const StatementKind = union(enum) {
    decl_class: Class,
    decl_function: Function,
    decl_variable: Variable,
    stmt_if: If,
    stmt_for: For,
    stmt_while: While,
    stmt_return: Return,
    stmt_print: Unary,
    stmt_empty: void,
    stmt_block: Block,
    stmt_expression: ExpressionRef,
};

pub const Expression = struct {
    kind: ExpressionKind,
    span: Span,
};

pub const ExpressionKind = union(enum) {
    expr_assign_identifier: AssignIdentifier,
    expr_assign_dot: AssignDot,
    expr_assign_index: AssignIndex,
    expr_or: Binary,
    expr_and: Binary,
    expr_eq: Binary,
    expr_ne: Binary,
    expr_gt: Binary,
    expr_ge: Binary,
    expr_lt: Binary,
    expr_le: Binary,
    expr_add: Binary,
    expr_sub: Binary,
    expr_mul: Binary,
    expr_div: Binary,
    expr_not: Unary,
    expr_neg: Unary,
    expr_call: Call,
    expr_dot: Dot,
    expr_index: Binary,
    leaf_boolean: Boolean,
    leaf_nil: void,
    leaf_this: void,
    leaf_number: Number,
    leaf_string: String,
    leaf_identifier: void,
    leaf_super: Super,
    leaf_array: Array,
};

pub const Class = struct {
    name: Span,
    super_class: Span,
    methods: Tree.Methods.ListStart,
};

pub const Block = struct {
    statements: Tree.Statements.ListStart,

    pub fn initEmpty() Block {
        return .{ .statements = Tree.Statements.ListStart.initEmpty() };
    }

    pub fn isEmpty(this: Block) bool {
        return this.statements.isEmpty();
    }
};

pub const Function = struct {
    name: Span,
    parameters: Tree.Parameters.ListStart,
    body: Block,
};

pub const Variable = struct {
    lhs: Span,
    rhs: ExpressionRef.Optional,
};

pub const For = struct {
    initialization: StatementRef.Optional,
    condition: ExpressionRef.Optional,
    advancement: ExpressionRef.Optional,
    body: StatementRef,
};

pub const If = struct {
    condition: ExpressionRef,
    true_body: StatementRef,
    false_body: StatementRef.Optional,
};

pub const While = struct {
    condition: ExpressionRef,
    body: StatementRef,
};

pub const Return = struct {
    rhs: ExpressionRef.Optional,
};

pub const Binary = struct {
    lhs: ExpressionRef,
    rhs: ExpressionRef,
};

pub const AssignIdentifier = struct {
    lhs: Span,
    rhs: ExpressionRef,
};

pub const AssignDot = struct {
    object: ExpressionRef,
    property: Span,
    rhs: ExpressionRef,
};

pub const AssignIndex = struct {
    array: ExpressionRef,
    index: ExpressionRef,
    rhs: ExpressionRef,
};

pub const Call = struct {
    lhs: ExpressionRef,
    arguments: Tree.Expressions.ListStart,
};

pub const Dot = struct {
    lhs: ExpressionRef,
    rhs: Span,
};

pub const Unary = struct {
    rhs: ExpressionRef,
};

pub const Boolean = struct {
    value: bool,
};

pub const Number = struct {
    value: f64,
};

pub const String = struct {
    span: Span,

    pub fn valueSpan(this: String) Span {
        return this.span.inset(1);
    }

    pub fn get(this: String, source: []const u8) []const u8 {
        return this.valueSpan().get(source);
    }
};

pub const Super = struct {
    rhs: Span,
};

pub const Array = struct {
    elements: Tree.Expressions.ListStart,
};
