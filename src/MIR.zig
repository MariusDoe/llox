const std = @import("std");
const AST = @import("AST.zig");
const Span = @import("Span.zig");
const Source = @import("Source.zig");
const store = @import("store.zig");
const RefStore = store.RefStore;
const LinkedRefStore = store.LinkedRefStore;
const Ref = @import("Ref.zig").Ref;

// mid-level intermediate representation
pub const MIR = @This();

pub const Tree = struct {
    pub const Statements = LinkedRefStore(Statement);
    pub const Symbols = LinkedRefStore(Symbol);
    pub const Expressions = LinkedRefStore(Expression);
    pub const Classes = RefStore(Class);
    pub const Methods = LinkedRefStore(Method);
    pub const Functions = RefStore(Function);

    source: *const Source,
    statements: Statements,
    symbols: Symbols,
    expressions: Expressions,
    classes: Classes,
    methods: Methods,
    functions: Functions,
    program: Statements.ListStart,

    pub const init_property = Property{ .id = 0 };
    pub const length_property = Property{ .id = 1 };

    pub fn init(source: *const Source, allocator: std.mem.Allocator) Tree {
        return .{
            .source = source,
            .statements = Statements.init(allocator),
            .symbols = Symbols.init(allocator),
            .expressions = Expressions.init(allocator),
            .classes = Classes.init(allocator),
            .methods = Methods.init(allocator),
            .functions = Functions.init(allocator),
            .program = Statements.ListStart.initEmpty(),
        };
    }

    pub fn deinit(this: Tree) void {
        this.statements.deinit();
        this.symbols.deinit();
        this.expressions.deinit();
        this.classes.deinit();
        this.methods.deinit();
        this.functions.deinit();
    }
};

pub const StatementsList = Tree.Statements.ListStart;
pub const ExpressionRef = Tree.Expressions.Ref;
pub const SymbolRef = Tree.Symbols.Ref;
pub const FunctionRef = Tree.Functions.Ref;
pub const ClassRef = Tree.Classes.Ref;

pub const Symbol = struct {
    kind: SymbolKind,
    flags: SymbolFlags,
};

pub const SymbolKind = union(enum) {
    variable: Variable,
    function: FunctionRef,
    class: ClassRef,
    upvalue: Upvalue,
    context: void,
    method_class: ContextDerivative,
    function_closure: ContextDerivative,
    builtin: Builtin,
};

pub const Variable = struct {
    name: Span,
};

pub const Upvalue = struct {
    original: SymbolRef,
};

pub const ContextDerivative = struct {
    context: SymbolRef,
};

pub const Builtin = enum {
    clock,
    String,
};

pub const SymbolFlag = enum {
    read_only,
    downvalue,
};

pub const SymbolFlags = std.EnumSet(SymbolFlag);

pub const Statement = union(enum) {
    decl_symbol: SymbolRef,
    stmt_if: If,
    stmt_while: While,
    stmt_return: Unary,
    stmt_print: Unary,
    stmt_block: Block,
    stmt_expr: ExpressionRef,
};

pub const Expression = union(enum) {
    arr_from_dyn: Cast,
    arr_literal: Array,
    bool_eq_dyn_dyn: Binary,
    bool_ne_dyn_dyn: Binary,
    bool_lt_num_num: Binary,
    bool_le_num_num: Binary,
    bool_gt_num_num: Binary,
    bool_ge_num_num: Binary,
    bool_not_dyn: Unary,
    bool_literal: Boolean,
    bool_is_truthy_dyn: Unary,
    closure_super: Super,
    closure_from_dyn: CastToClosure,
    dyn_add_dyn_dyn: Binary,
    dyn_and_dyn_dyn: Binary,
    dyn_or_dyn_dyn: Binary,
    dyn_call_closure_dyn: Call,
    dyn_dot_obj: Dot,
    dyn_index_arr_num: Binary,
    dyn_length_dyn: Length,
    dyn_assign_symbol_dyn: AssignSymbol,
    dyn_assign_dot_obj_dyn: AssignDot,
    dyn_assign_index_arr_num_dyn: AssignIndex,
    dyn_nil_literal: void,
    dyn_from_arr: Unary,
    dyn_from_bool: Unary,
    dyn_from_closure: Unary,
    dyn_from_obj: Unary,
    dyn_from_num: Unary,
    dyn_from_str: Unary,
    dyn_symbol: SymbolRef,
    num_sub_num_num: Binary,
    num_mul_num_num: Binary,
    num_div_num_num: Binary,
    num_literal: Number,
    num_from_dyn: Cast,
    num_neg_num: Unary,
    obj_from_dyn: Cast,
    obj_this: ContextMember,
    str_literal: String,
};

pub const Array = struct {
    elements: Tree.Expressions.ListStart,
};

pub const If = struct {
    condition: ExpressionRef,
    true_body: StatementsList,
    false_body: StatementsList,
};

pub const While = struct {
    condition: ExpressionRef,
    body: StatementsList,
};

pub const Block = struct {
    statements: StatementsList,
};

pub const Unary = struct {
    rhs: ExpressionRef,
};

pub const Binary = struct {
    lhs: ExpressionRef,
    rhs: ExpressionRef,
};

pub const Cast = struct {
    checked: bool,
    rhs: ExpressionRef,
};

pub const CastToClosure = struct {
    checked: bool,
    num_arguments: usize,
    rhs: ExpressionRef,
};

pub const Dot = struct {
    lhs: ExpressionRef,
    rhs: Property,
};

pub const Length = struct {
    lhs: ExpressionRef,
};

pub const AssignSymbol = struct {
    lhs: SymbolRef,
    rhs: ExpressionRef,
};

pub const AssignDot = struct {
    lhs: Dot,
    rhs: ExpressionRef,
};

pub const AssignIndex = struct {
    lhs: Binary,
    rhs: ExpressionRef,
};

pub const Call = struct {
    lhs: ExpressionRef,
    arguments: Tree.Expressions.ListStart,
};

pub const ContextMember = struct {
    context: SymbolRef,
};

pub const Super = struct {
    method_context: SymbolRef,
    rhs: Property,
};

pub const Class = struct {
    name: Span,
    methods: Tree.Methods.ListStart,
    upvalues: Tree.Symbols.ListStart,
    superclass: SymbolRef.Optional,
};

pub const Method = struct {
    name: Property,
    function: FunctionRef,
};

pub const Function = struct {
    name: Span,
    context: SymbolRef,
    parameters: Tree.Symbols.ListStart,
    upvalues: Tree.Symbols.ListStart,
    body: Tree.Statements.ListStart,
};

pub const Property = struct {
    id: usize,
};

pub const Boolean = AST.Boolean;

pub const Number = AST.Number;

pub const String = AST.String;
