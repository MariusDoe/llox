const std = @import("std");
const AST = @import("AST.zig");
const MIR = @import("MIR.zig");
const Span = @import("Span.zig");

const Transformer = @This();

ast: AST.Tree,
mir: MIR.Tree,
allocator: std.mem.Allocator,
scopes: std.ArrayList(Scope),
statements_lists: std.ArrayList(MIR.Tree.Statements.ListBuilder),
properties: Properties,

const Properties = std.StringHashMap(MIR.Property);

const Scope = struct {
    // null symbol:
    // - "super": class without superclass
    // - other identifier: variable declared but not initialized
    const Symbols = std.StringHashMap(MIR.SymbolRef.Optional);

    symbols: Symbols,
    function: MIR.FunctionRef.Optional,
    class: MIR.ClassRef.Optional,

    pub fn init(allocator: std.mem.Allocator) Scope {
        return .{
            .symbols = Symbols.init(allocator),
            .function = MIR.FunctionRef.Optional.initNull(),
            .class = MIR.ClassRef.Optional.initNull(),
        };
    }

    pub fn deinit(this: *Scope) void {
        this.symbols.deinit();
    }
};

pub fn transform(ast: AST.Tree, allocator: std.mem.Allocator) !MIR.Tree {
    var transformer = try Transformer.init(ast, allocator);
    defer transformer.deinit();
    try transformer.transformProgram();
    return transformer.mir;
}

fn init(ast: AST.Tree, allocator: std.mem.Allocator) !Transformer {
    var properties = Properties.init(allocator);
    try properties.put("init", MIR.Tree.init_property);
    try properties.put("length", MIR.Tree.length_property);
    return .{
        .ast = ast,
        .mir = MIR.Tree.init(ast.source, allocator),
        .allocator = allocator,
        .scopes = std.ArrayList(Scope).init(allocator),
        .statements_lists = std.ArrayList(MIR.Tree.Statements.ListBuilder).init(allocator),
        .properties = properties,
    };
}

fn deinit(this: *Transformer) void {
    this.scopes.deinit();
    this.properties.deinit();
}

const StatementsList = MIR.Tree.Statements.ListStart;

fn transformProgram(this: *Transformer) !void {
    try this.pushScope();
    defer this.popScope();
    try this.pushNewStatementsList();
    try this.declareBuiltins();
    try this.transformStatementsIntoCurrentList(this.ast.program);
    this.mir.program = try this.popStatementsList(false);
}

fn declareBuiltins(this: *Transformer) !void {
    try this.declareBuiltin("clock", .clock);
    try this.declareBuiltin("String", .String);
}

fn fail(this: Transformer, span: Span, comptime format: []const u8, args: anytype) !noreturn {
    return try this.ast.source.fail(span, format, args);
}

fn transformStatements(this: *Transformer, statements: AST.Tree.Statements.ListStart) !StatementsList {
    try this.pushNewStatementsList();
    try this.transformStatementsIntoCurrentList(statements);
    return try this.popStatementsList(false);
}

fn transformStatementsIntoCurrentList(this: *Transformer, statements: AST.Tree.Statements.ListStart) !void {
    var iterator = this.ast.statements.iterate(statements);
    while (iterator.next()) |statement| {
        try this.transformStatementIntoCurrentList(statement.*);
    }
}

fn transformStatementRef(this: *Transformer, statement: AST.StatementRef) !StatementsList {
    return try this.transformStatement(this.ast.statements.at(statement).*);
}

fn transformStatement(this: *Transformer, statement: AST.Statement) !StatementsList {
    try this.pushNewStatementsList();
    try this.transformStatementIntoCurrentList(statement);
    return try this.popStatementsList(false);
}

fn transformStatementRefIntoCurrentList(this: *Transformer, statement: AST.StatementRef) !void {
    try this.transformStatementIntoCurrentList(this.ast.statements.at(statement).*);
}

fn transformStatementIntoCurrentList(this: *Transformer, statement: AST.Statement) anyerror!void {
    switch (statement.kind) {
        .decl_class => |class| try this.transformClass(class, statement.span),
        .decl_function => |function| try this.transformFunction(function, statement.span),
        .decl_variable => |variable| try this.transformVariable(variable, statement.span),
        .stmt_empty => {},
        .stmt_if => |if_statement| try this.transformIf(if_statement, statement.span),
        .stmt_for => |for_statement| try this.transformFor(for_statement, statement.span),
        .stmt_while => |while_statement| try this.transformWhile(while_statement, statement.span),
        .stmt_return => |return_statement| try this.transformReturn(return_statement, statement.span),
        .stmt_print => |unary| try this.transformPrint(unary, statement.span),
        .stmt_block => |block| try this.transformBlock(block),
        .stmt_expression => |expression| try this.transformExpressionStatement(expression, statement.span),
    }
}

fn transformClass(this: *Transformer, ast_class: AST.Class, span: Span) !void {
    var mir_methods = this.mir.methods.newListBuilder();
    const superclass = if (ast_class.super_class.isNull())
        MIR.SymbolRef.Optional.initNull()
    else
        (try this.lookupIdentifier(ast_class.super_class)).asOptional();
    const mir_class = MIR.Class{
        .name = ast_class.name,
        .upvalues = MIR.Tree.Symbols.ListStart.initEmpty(),
        .methods = undefined, // replaced below
        .superclass = superclass,
    };
    const ref = try this.mir.classes.add(mir_class);
    _ = try this.addAndDeclareSymbol(ast_class.name, .{
        .kind = .{ .class = ref },
        .flags = MIR.SymbolFlags.initOne(.read_only),
    }, span);
    var ast_methods_iter = this.ast.methods.iterate(ast_class.methods);
    while (ast_methods_iter.next()) |ast_method| {
        const mir_method = try this.transformMethod(ast_method.*, ref);
        _ = try mir_methods.append(mir_method);
    }
    this.mir.classes.at(ref).methods = mir_methods.start;
}

fn transformMethod(this: *Transformer, ast_method: AST.Function, class: MIR.ClassRef) !MIR.Method {
    const ref = try this.transformFunctionOrMethod(ast_method, class.asOptional());
    const name = try this.lookupProperty(ast_method.name);
    return .{
        .name = name,
        .function = ref,
    };
}

fn transformFunction(this: *Transformer, function: AST.Function, span: Span) !void {
    const symbol = try this.addAndDeclareSymbol(function.name, .{
        .kind = .{
            .function = undefined, // replaced below
        },
        .flags = MIR.SymbolFlags.initOne(.read_only),
    }, span);
    const ref = try this.transformFunctionOrMethod(function, MIR.ClassRef.Optional.initNull());
    this.mir.symbols.at(symbol).kind.function = ref;
}

fn transformFunctionOrMethod(this: *Transformer, function: AST.Function, containing_class: MIR.ClassRef.Optional) !MIR.FunctionRef {
    try this.pushScope();
    defer this.popScope();
    const scope = this.currentScope();
    const context = try this.mir.symbols.add(.{
        .kind = .{ .context = {} },
        .flags = MIR.SymbolFlags.initOne(.read_only),
    });
    const optional_context = context.asOptional();
    try this.pushNewStatementsList();
    if (this.mir.classes.get(containing_class)) |class| {
        const symbols = &scope.symbols;
        try symbols.put("this", optional_context);
        try symbols.put("super", if (class.superclass.isNull())
            MIR.SymbolRef.Optional.initNull()
        else
            optional_context);
        _ = try this.addAndDeclareSymbol(class.name, .{
            .kind = .{ .method_class = .{ .context = context } },
            .flags = MIR.SymbolFlags.initEmpty(),
        }, class.name);
    } else {
        _ = try this.addAndDeclareSymbol(function.name, .{
            .kind = .{ .function_closure = .{ .context = context } },
            .flags = MIR.SymbolFlags.initEmpty(),
        }, function.name);
    }
    var parameters_iter = this.ast.parameters.iterate(function.parameters);
    var parameters = this.mir.symbols.newListBuilder();
    while (parameters_iter.next()) |parameter| {
        const ref = try parameters.append(.{
            .kind = .{ .variable = .{ .name = parameter.* } },
            .flags = MIR.SymbolFlags.initEmpty(),
        });
        try this.bindIdentifier(parameter.*, ref.asOptional());
    }
    const ref = try this.mir.functions.add(.{
        .name = function.name,
        .context = context,
        .parameters = parameters.start,
        .upvalues = MIR.Tree.Symbols.ListStart.initEmpty(), // filled during transformation of body
        .body = undefined, // replaced below
    });
    scope.function = ref.asOptional();
    scope.class = containing_class;
    _ = try this.transformStatementsIntoCurrentList(function.body.statements);
    const body = try this.popStatementsList(true);
    this.mir.functions.at(ref).body = body;
    return ref;
}

fn transformVariable(this: *Transformer, variable: AST.Variable, span: Span) !void {
    try this.reserveSymbol(variable.lhs);
    const rhs: MIR.Expression = if (this.ast.expressions.get(variable.rhs)) |rhs|
        try this.transformDynExpression(rhs.*)
    else
        transformNil();
    const rhs_added = try this.addExpression(rhs);
    const symbol = try this.addAndDeclareSymbol(variable.lhs, .{
        .kind = .{ .variable = .{ .name = variable.lhs } },
        .flags = MIR.SymbolFlags.initEmpty(),
    }, span);
    const assignment = try this.addExpression(.{
        .dyn_assign_symbol_dyn = .{
            .lhs = symbol,
            .rhs = rhs_added,
        },
    });
    try this.addStatement(.{ .stmt_expr = assignment }, span);
}

fn markWritten(this: *Transformer, symbol_ref: MIR.SymbolRef, span: Span) !void {
    const symbol = this.mir.symbols.at(symbol_ref);
    switch (symbol.kind) {
        .variable => |_| {}, // TODO: insert flag
        .upvalue => |upvalue| try this.markWritten(upvalue.original, span),
        else => try this.fail(span, "cannot assign to left-hand side", .{}),
    }
}

fn transformIf(this: *Transformer, if_statement: AST.If, span: Span) !void {
    const condition = try this.transformCondition(if_statement.condition);
    const true_body = try this.transformStatementRef(if_statement.true_body);
    const false_body = if (if_statement.false_body.asNullable()) |statements|
        try this.transformStatementRef(statements)
    else
        StatementsList.initEmpty();
    try this.addStatement(.{ .stmt_if = .{
        .condition = condition,
        .true_body = true_body,
        .false_body = false_body,
    } }, span);
}

fn transformFor(this: *Transformer, for_statement: AST.For, span: Span) !void {
    try this.pushScope();
    defer this.popScope();
    if (this.ast.statements.get(for_statement.initialization)) |initialization| {
        try this.transformStatementIntoCurrentList(initialization.*);
    }
    const condition = if (for_statement.condition.asNullable()) |condition|
        try this.transformCondition(condition)
    else
        try this.addExpression(.{ .bool_literal = .{ .value = true } });
    try this.pushNewStatementsList();
    try this.transformStatementRefIntoCurrentList(for_statement.body);
    if (for_statement.advancement.asNullable()) |advancement| {
        try this.transformStatementIntoCurrentList(.{
            .kind = .{ .stmt_expression = advancement },
            .span = this.ast.expressions.at(advancement).span,
        });
    }
    const body = try this.popStatementsList(false);
    try this.addStatement(.{ .stmt_while = .{
        .condition = condition,
        .body = body,
    } }, span);
}

fn transformWhile(this: *Transformer, while_statement: AST.While, span: Span) !void {
    const condition = try this.transformCondition(while_statement.condition);
    const body = try this.transformStatementRef(while_statement.body);
    try this.addStatement(.{ .stmt_while = .{
        .condition = condition,
        .body = body,
    } }, span);
}

fn transformCondition(this: *Transformer, expression: AST.ExpressionRef) !MIR.ExpressionRef {
    const condition = try this.transformAndAddDynExpressionRef(expression);
    return try this.addExpression(.{ .bool_is_truthy_dyn = .{ .rhs = condition } });
}

fn transformReturn(this: *Transformer, return_statement: AST.Return, span: Span) !void {
    var is_method = false;
    const function_ref = this.currentFunction(&is_method) orelse try this.fail(span, "cannot return outside of a function", .{});
    const function = this.mir.functions.at(function_ref);
    const is_init = is_method and std.mem.eql(u8, this.mir.source.getSpan(function.name), "init");
    const rhs = if (return_statement.rhs.asNullable()) |rhs|
        if (is_init)
            try this.fail(span, "init should not return a value", .{})
        else
            try this.transformAndAddDynExpressionRef(rhs)
    else
        try this.addExpression(if (is_init)
            try this.transformThis(span)
        else
            transformNil());
    try this.addStatement(.{
        .stmt_return = .{ .rhs = rhs },
    }, span);
}

fn currentFunction(this: *Transformer, is_method: *bool) ?MIR.FunctionRef {
    var index = this.scopes.items.len;
    while (index > 0) {
        index -= 1;
        const scope = this.scopes.items[index];
        if (scope.function.asNullable()) |function| {
            is_method.* = !scope.class.isNull();
            return function;
        }
    }
    return null;
}

fn transformPrint(this: *Transformer, unary: AST.Unary, span: Span) !void {
    try this.addStatement(.{ .stmt_print = .{
        .rhs = try this.transformAndAddDynExpressionRef(unary.rhs),
    } }, span);
}

fn transformBlock(this: *Transformer, block: AST.Block) !void {
    try this.pushScope();
    defer this.popScope();
    return try this.transformStatementsIntoCurrentList(block.statements);
}

fn transformExpressionStatement(this: *Transformer, ref: AST.ExpressionRef, span: Span) !void {
    const expression = try this.transformAndAddDynExpressionRef(ref);
    try this.addStatement(.{ .stmt_expr = expression }, span);
}

fn transformAndAddDynExpressionRef(this: *Transformer, ref: AST.ExpressionRef) !MIR.ExpressionRef {
    return try this.addExpression(try this.transformDynExpressionRef(ref));
}

fn transformDynExpressionRef(this: *Transformer, ref: AST.ExpressionRef) !MIR.Expression {
    return try this.transformDynExpression(this.ast.expressions.at(ref).*);
}

fn transformDynExpression(this: *Transformer, expression: AST.Expression) anyerror!MIR.Expression {
    return switch (expression.kind) {
        .expr_assign_identifier => |assign_identifier| this.transformAssignIdentifier(assign_identifier),
        .expr_assign_dot => |assign_dot| this.transformAssignDot(assign_dot),
        .expr_assign_index => |assign_index| this.transformAssignIndex(assign_index),
        .expr_or => |binary| this.transformOr(binary),
        .expr_and => |binary| this.transformAnd(binary),
        .expr_eq => |binary| this.transformEq(binary),
        .expr_ne => |binary| this.transformNe(binary),
        .expr_gt => |binary| this.transformGt(binary),
        .expr_ge => |binary| this.transformGe(binary),
        .expr_lt => |binary| this.transformLt(binary),
        .expr_le => |binary| this.transformLe(binary),
        .expr_add => |binary| this.transformAdd(binary),
        .expr_sub => |binary| this.transformSub(binary),
        .expr_mul => |binary| this.transformMul(binary),
        .expr_div => |binary| this.transformDiv(binary),
        .expr_not => |unary| this.transformNot(unary),
        .expr_neg => |unary| this.transformNeg(unary),
        .expr_call => |call| this.transformCall(call),
        .expr_dot => |dot| this.transformDot(dot),
        .expr_index => |binary| this.transformIndex(binary),
        .leaf_boolean => |boolean| this.transformBoolean(boolean),
        .leaf_nil => transformNil(),
        .leaf_this => this.transformThis(expression.span),
        .leaf_number => |number| this.transformNumber(number),
        .leaf_string => |string| this.transformString(string),
        .leaf_identifier => this.transformIdentifier(expression.span),
        .leaf_super => |super| this.transformSuper(super, expression.span),
        .leaf_array => |array| this.transformArray(array),
    };
}

fn transformAndAddObjExpressionRef(this: *Transformer, expression: AST.ExpressionRef) !MIR.ExpressionRef {
    const rhs = try this.transformAndAddDynExpressionRef(expression);
    return try this.addExpression(.{ .obj_from_dyn = .{
        .checked = true,
        .rhs = rhs,
    } });
}

fn transformAndAddArrayExpressionRef(this: *Transformer, expression: AST.ExpressionRef) !MIR.ExpressionRef {
    const rhs = try this.transformAndAddDynExpressionRef(expression);
    return try this.addExpression(.{ .arr_from_dyn = .{
        .checked = true,
        .rhs = rhs,
    } });
}

fn transformAndAddNumExpressionRef(this: *Transformer, expression: AST.ExpressionRef) !MIR.ExpressionRef {
    const rhs = try this.transformAndAddDynExpressionRef(expression);
    return try this.addExpression(.{ .num_from_dyn = .{
        .checked = true,
        .rhs = rhs,
    } });
}

fn transformAssignIdentifier(this: *Transformer, assign: AST.AssignIdentifier) !MIR.Expression {
    const symbol = try this.lookupIdentifier(assign.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(assign.rhs);
    try this.markWritten(symbol, assign.lhs);
    return .{ .dyn_assign_symbol_dyn = .{
        .lhs = symbol,
        .rhs = rhs,
    } };
}

fn transformAssignDot(this: *Transformer, assign: AST.AssignDot) !MIR.Expression {
    const object = try this.transformAndAddObjExpressionRef(assign.object);
    const property = try this.lookupProperty(assign.property);
    const rhs = try this.transformAndAddDynExpressionRef(assign.rhs);
    return .{ .dyn_assign_dot_obj_dyn = .{
        .lhs = .{
            .lhs = object,
            .rhs = property,
        },
        .rhs = rhs,
    } };
}

fn transformAssignIndex(this: *Transformer, assign: AST.AssignIndex) !MIR.Expression {
    const array = try this.transformAndAddArrayExpressionRef(assign.array);
    const index = try this.transformAndAddNumExpressionRef(assign.index);
    const rhs = try this.transformAndAddDynExpressionRef(assign.rhs);
    return .{ .dyn_assign_index_arr_num_dyn = .{
        .lhs = .{
            .lhs = array,
            .rhs = index,
        },
        .rhs = rhs,
    } };
}

fn transformOr(this: *Transformer, or_node: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(or_node.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(or_node.rhs);
    return .{ .dyn_or_dyn_dyn = .{
        .lhs = lhs,
        .rhs = rhs,
    } };
}

fn transformAnd(this: *Transformer, and_node: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(and_node.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(and_node.rhs);
    return .{ .dyn_and_dyn_dyn = .{
        .lhs = lhs,
        .rhs = rhs,
    } };
}

fn transformEq(this: *Transformer, eq: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(eq.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(eq.rhs);
    return try this.boolToDyn(.{ .bool_eq_dyn_dyn = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformNe(this: *Transformer, ne: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(ne.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(ne.rhs);
    return try this.boolToDyn(.{ .bool_ne_dyn_dyn = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformGt(this: *Transformer, gt: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(gt.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(gt.rhs);
    return try this.boolToDyn(.{ .bool_gt_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformGe(this: *Transformer, ge: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(ge.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(ge.rhs);
    return try this.boolToDyn(.{ .bool_ge_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformLt(this: *Transformer, lt: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(lt.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(lt.rhs);
    return try this.boolToDyn(.{ .bool_lt_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformLe(this: *Transformer, le: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(le.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(le.rhs);
    return try this.boolToDyn(.{ .bool_le_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformAdd(this: *Transformer, add: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(add.lhs);
    const rhs = try this.transformAndAddDynExpressionRef(add.rhs);
    return .{ .dyn_add_dyn_dyn = .{
        .lhs = lhs,
        .rhs = rhs,
    } };
}

fn transformSub(this: *Transformer, sub: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(sub.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(sub.rhs);
    return try this.numToDyn(.{ .num_sub_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformMul(this: *Transformer, mul: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(mul.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(mul.rhs);
    return try this.numToDyn(.{ .num_mul_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformDiv(this: *Transformer, div: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddNumExpressionRef(div.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(div.rhs);
    return try this.numToDyn(.{ .num_div_num_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } });
}

fn transformNot(this: *Transformer, not: AST.Unary) !MIR.Expression {
    const rhs = try this.transformAndAddDynExpressionRef(not.rhs);
    return try this.boolToDyn(.{ .bool_not_dyn = .{
        .rhs = rhs,
    } });
}

fn transformNeg(this: *Transformer, neg: AST.Unary) !MIR.Expression {
    const rhs = try this.transformAndAddNumExpressionRef(neg.rhs);
    return try this.numToDyn(.{ .num_neg_num = .{
        .rhs = rhs,
    } });
}

fn transformCall(this: *Transformer, call: AST.Call) !MIR.Expression {
    const lhs = try this.transformAndAddDynExpressionRef(call.lhs);
    var arguments = this.mir.expressions.newListBuilder();
    var num_arguments: usize = 0;
    var iterator = this.ast.expressions.iterate(call.arguments);
    while (iterator.next()) |argument| {
        _ = try arguments.append(try this.transformDynExpression(argument.*));
        num_arguments += 1;
    }
    const closure = try this.addExpression(.{ .closure_from_dyn = .{
        .rhs = lhs,
        .checked = true,
        .num_arguments = num_arguments,
    } });
    return .{ .dyn_call_closure_dyn = .{
        .lhs = closure,
        .arguments = arguments.start,
    } };
}

fn transformDot(this: *Transformer, dot: AST.Dot) !MIR.Expression {
    const rhs = try this.lookupProperty(dot.rhs);
    if (std.meta.eql(rhs, MIR.Tree.length_property)) {
        const lhs = try this.transformAndAddDynExpressionRef(dot.lhs);
        return .{ .dyn_length_dyn = .{
            .lhs = lhs,
        } };
    }
    const lhs = try this.transformAndAddObjExpressionRef(dot.lhs);
    return .{ .dyn_dot_obj = .{
        .lhs = lhs,
        .rhs = rhs,
    } };
}

fn transformIndex(this: *Transformer, index: AST.Binary) !MIR.Expression {
    const lhs = try this.transformAndAddArrayExpressionRef(index.lhs);
    const rhs = try this.transformAndAddNumExpressionRef(index.rhs);
    return .{ .dyn_index_arr_num = .{
        .lhs = lhs,
        .rhs = rhs,
    } };
}

fn transformBoolean(this: *Transformer, boolean: AST.Boolean) !MIR.Expression {
    return this.boolToDyn(.{ .bool_literal = boolean });
}

fn transformNil() MIR.Expression {
    return .{ .dyn_nil_literal = {} };
}

fn transformThis(this: *Transformer, span: Span) !MIR.Expression {
    const symbol = try this.lookupSymbol("this", span, .this);
    return this.objToDyn(.{ .obj_this = .{
        .context = symbol,
    } });
}

fn transformNumber(this: *Transformer, number: AST.Number) !MIR.Expression {
    return this.numToDyn(.{ .num_literal = number });
}

fn transformString(this: *Transformer, string: AST.String) !MIR.Expression {
    return this.strToDyn(.{ .str_literal = string });
}

fn transformIdentifier(this: *Transformer, identifier: Span) !MIR.Expression {
    const symbol = try this.lookupIdentifier(identifier);
    return .{ .dyn_symbol = symbol };
}

fn transformSuper(this: *Transformer, super: AST.Super, span: Span) !MIR.Expression {
    const symbol = try this.lookupSymbol("super", span, .super);
    const property = try this.lookupProperty(super.rhs);
    return this.closureToDyn(.{ .closure_super = .{
        .method_context = symbol,
        .rhs = property,
    } });
}

fn transformArray(this: *Transformer, array: AST.Array) !MIR.Expression {
    var elements = this.mir.expressions.newListBuilder();
    var iterator = this.ast.expressions.iterate(array.elements);
    while (iterator.next()) |element| {
        _ = try elements.append(try this.transformDynExpression(element.*));
    }
    return this.arrToDyn(.{ .arr_literal = .{
        .elements = elements.start,
    } });
}

fn arrToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_arr = .{
        .rhs = rhs,
    } };
}

fn boolToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_bool = .{
        .rhs = rhs,
    } };
}

fn numToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_num = .{
        .rhs = rhs,
    } };
}

fn objToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_obj = .{
        .rhs = rhs,
    } };
}

fn closureToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_closure = .{
        .rhs = rhs,
    } };
}

fn strToDyn(this: *Transformer, expression: MIR.Expression) !MIR.Expression {
    const rhs = try this.addExpression(expression);
    return .{ .dyn_from_str = .{
        .rhs = rhs,
    } };
}

fn currentScope(this: *Transformer) *Scope {
    return &this.scopes.items[this.scopes.items.len - 1];
}

fn pushScope(this: *Transformer) !void {
    try this.scopes.append(Scope.init(this.allocator));
}

fn popScope(this: *Transformer) void {
    var scope = this.scopes.pop();
    scope.deinit();
}

fn reserveSymbol(this: *Transformer, identifier: Span) !void {
    try this.bindIdentifier(identifier, MIR.SymbolRef.Optional.initNull());
}

fn declareSymbol(this: *Transformer, identifier: Span, symbol: MIR.SymbolRef, span: Span) !void {
    try this.bindIdentifier(identifier, symbol.asOptional());
    try this.addStatement(.{ .decl_symbol = symbol }, span);
}

fn addAndDeclareSymbol(this: *Transformer, identifier: Span, symbol: MIR.Symbol, span: Span) !MIR.SymbolRef {
    const ref = try this.addSymbol(symbol);
    try this.declareSymbol(identifier, ref, span);
    return ref;
}

fn declareBuiltin(this: *Transformer, name: []const u8, builtin: MIR.Builtin) !void {
    const symbol = try this.addSymbol(.{
        .kind = .{ .builtin = builtin },
        .flags = MIR.SymbolFlags.initEmpty(),
    });
    try this.addStatement(.{ .decl_symbol = symbol }, Span.initNull());
    const symbols = &this.currentScope().symbols;
    try symbols.put(name, symbol.asOptional());
}

fn bindIdentifier(this: *Transformer, span: Span, symbol: MIR.SymbolRef.Optional) !void {
    try this.bindName(this.ast.source.getSpan(span), span, symbol);
}

fn bindName(this: *Transformer, name: []const u8, span: Span, symbol: MIR.SymbolRef.Optional) !void {
    const symbols = &this.currentScope().symbols;
    try this.ensureNoShadowing(symbols.*, name, span);
    try symbols.put(name, symbol);
}

fn ensureNoShadowing(this: Transformer, symbols: Scope.Symbols, name: []const u8, span: Span) !void {
    const existing = symbols.get(name) orelse return;
    const symbol = this.mir.symbols.get(existing) orelse return; // ignore reserved
    const firstDeclaration = switch (symbol.kind) {
        .variable => |variable| variable.name,
        .function => |function| this.mir.functions.at(function).name,
        .class => |class| this.mir.classes.at(class).name,
        // shadowable
        .upvalue => return,
        .context => return,
        .method_class => return,
        .function_closure => return,
        .builtin => return,
    };
    try this.ast.source.printMessage(span, "cannot shadow an existing declaration in the same scope", .{});
    try this.ast.source.fail(firstDeclaration, "hint: the first declaration was here", .{});
}

const LookupKind = enum {
    identifier,
    this,
    super,
};

fn lookupIdentifier(this: *Transformer, span: Span) !MIR.SymbolRef {
    const name = this.ast.source.getSpan(span);
    return try this.lookupSymbol(name, span, .identifier);
}

fn lookupSymbol(this: *Transformer, name: []const u8, span: Span, kind: LookupKind) !MIR.SymbolRef {
    const resolved = try this.findSymbol(name, span, kind);
    return try this.getUpvalue(resolved, name);
}

const FoundSymbol = struct {
    symbol: MIR.SymbolRef,
    scope_index: usize,
};

fn findSymbol(this: Transformer, name: []const u8, span: Span, kind: LookupKind) !FoundSymbol {
    var index = this.scopes.items.len;
    while (index > 0) {
        index -= 1;
        const scope = this.scopes.items[index];
        if (scope.symbols.get(name)) |optional_symbol| {
            if (optional_symbol.asNullable()) |symbol| {
                return .{ .symbol = symbol, .scope_index = index };
            } else {
                try this.fail(span, "{s}", .{switch (kind) {
                    .identifier => "cannot use a variable during is initialization",
                    .super => "cannot use super in a class without a superclass",
                    .this => unreachable,
                }});
            }
        }
    }
    try this.fail(span, "{s}", .{switch (kind) {
        .identifier => "cannot resolve identifier",
        .this => "cannot use this outside of a class",
        .super => "cannot use super outside of a class",
    }});
}

fn getUpvalue(this: *Transformer, resolved: FoundSymbol, name: []const u8) !MIR.SymbolRef {
    var upvalue = resolved.symbol;
    var index = resolved.scope_index + 1; // skip source scope
    while (index < this.scopes.items.len) : (index += 1) {
        const scope = &this.scopes.items[index];
        const upvalues = if (this.mir.classes.get(scope.class)) |class|
            &class.upvalues
        else if (this.mir.functions.get(scope.function)) |function|
            &function.upvalues
        else
            continue;
        this.mir.symbols.at(upvalue).flags.insert(.downvalue);
        upvalue = try upvalues.prepend(.{
            .kind = .{ .upvalue = .{ .original = upvalue } },
            .flags = MIR.SymbolFlags.initEmpty(),
        }, &this.mir.symbols);
        try scope.symbols.put(name, upvalue.asOptional());
    }
    return upvalue;
}

fn lookupProperty(this: *Transformer, span: Span) !MIR.Property {
    const entry = try this.properties.getOrPutValue(
        this.ast.source.getSpan(span),
        .{ .id = this.properties.count() },
    );
    return entry.value_ptr.*;
}

fn pushStatementsList(this: *Transformer, builder: MIR.Tree.Statements.ListBuilder) !void {
    try this.statements_lists.append(builder);
}

fn pushNewStatementsList(this: *Transformer) !void {
    try this.pushStatementsList(this.mir.statements.newListBuilder());
}

fn popStatementsList(this: *Transformer, needs_terminator: bool) !StatementsList {
    const list = this.statements_lists.getLast();
    if (needs_terminator and !this.isTerminated(list)) {
        try this.transformReturn(.{
            .rhs = AST.ExpressionRef.Optional.initNull(),
        }, Span.initNull());
    }
    _ = this.statements_lists.pop();
    return list.start;
}

fn addSymbol(this: *Transformer, symbol: MIR.Symbol) !MIR.SymbolRef {
    return try this.mir.symbols.add(symbol);
}

fn isTerminated(this: *Transformer, list: MIR.Tree.Statements.ListBuilder) bool {
    return if (this.mir.statements.get(list.last)) |last|
        last.* == .stmt_return
    else
        false;
}

fn addStatement(this: *Transformer, statement: MIR.Statement, span: Span) !void {
    const items = this.statements_lists.items;
    const list = &items[items.len - 1];
    if (this.isTerminated(list.*)) {
        try this.fail(span, "unreachable code", .{});
    }
    _ = try list.append(statement);
}

fn addExpression(this: *Transformer, expression: MIR.Expression) !MIR.ExpressionRef {
    return try this.mir.expressions.add(expression);
}
