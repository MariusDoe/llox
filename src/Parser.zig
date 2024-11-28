const std = @import("std");
const AST = @import("AST.zig");
const Span = @import("Span.zig");
const Token = @import("Token.zig");
const Tokenizer = @import("Tokenizer.zig");

tokenizer: Tokenizer,
tree: AST.Tree,
identifiers: std.StringArrayHashMap(usize),
expected: Token.KindSet,

const Parser = @This();

pub const ParseError = error{
    unexpected_token,
    expected_expression,
    expected_statement,
    expected_declaration,
    cannot_assign,
};

pub const Error = Tokenizer.Error || std.mem.Allocator.Error || ParseError;

pub fn init(source: []const u8, allocator: std.mem.Allocator) Parser {
    return .{
        .tokenizer = Tokenizer.init(source),
        .tree = AST.Tree.init(source, allocator),
        .identifiers = std.StringArrayHashMap(usize).init(allocator),
        .expected = Token.KindSet.initEmpty(),
    };
}

pub fn deinit(this: *Parser) void {
    this.identifiers.deinit();
}

pub fn printErrorMessage(this: *Parser, err: Error, path: []u8, writer: anytype) !void {
    switch (err) {
        error.OutOfMemory => |alloc_err| return alloc_err,
        error.unexpected_end_of_file,
        error.unexpected_character,
        error.missing_digits_after_decimal_point,
        => |tokenizer_err| return try this.tokenizer.printErrorMessage(tokenizer_err, path, writer),
        else => |parse_error| return try this.printParseErrorMessage(parse_error, path, writer),
    }
}

pub fn parse(this: *Parser) Error!AST.Tree {
    const list_start = try this.parseDeclarations();
    _ = try this.expect(.end_of_file);
    this.tree.program = list_start;
    return this.tree;
}

fn printParseErrorMessage(this: *Parser, err: ParseError, path: []u8, writer: anytype) !void {
    const token = this.tokenizer.peek() catch unreachable;
    try this.tokenizer.printErrorMessageLocation(token.span.start, path, writer);
    switch (err) {
        ParseError.cannot_assign => try writer.print("cannot assign to left-hand side\n", .{}),
        ParseError.expected_expression => try writer.print("unexpected token, expected expression\n", .{}),
        ParseError.expected_statement => try writer.print("unexpected token, expected statement\n", .{}),
        ParseError.expected_declaration => try writer.print("unexpected token, expected declaration\n", .{}),
        ParseError.unexpected_token => {
            var iter = this.expected.iterator();
            if (this.expected.count() == 1) {
                const kind = iter.next() orelse unreachable;
                try writer.print("unexpected token, expected {s}\n", .{kind.name()});
                return;
            }
            try writer.print("unexpected token, expected one of ", .{});
            var first = true;
            while (iter.next()) |kind| {
                if (!first) {
                    try writer.print(", ", .{});
                }
                first = false;
                try writer.print("{s}", .{kind.name()});
            }
            try writer.print("\n", .{});
        },
    }
}

fn parseDeclarations(this: *Parser) Error!AST.Tree.Statements.ListStart {
    var list = this.tree.statements.newListBuilder();
    while (true) {
        const declaration = this.parseDeclaration() catch |err| {
            if (err == ParseError.expected_declaration) {
                break;
            } else {
                return err;
            }
        };
        _ = try list.append(declaration);
    }
    return list.start;
}

fn parseDeclaration(this: *Parser) !AST.Statement {
    return switch (try this.peekKind()) {
        .keyword_class => try this.parseClass(),
        .keyword_fun => try this.parseFunction(),
        .keyword_var => try this.parseVariable(),
        else => this.parseStatement() catch |err| {
            if (err == ParseError.expected_statement) {
                return ParseError.expected_declaration;
            } else {
                return err;
            }
        },
    };
}

fn parseClass(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_class);
    const name = try this.parseIdentifier();
    const super_class = if (try this.nextIf(.op_lt)) |_|
        (try this.parseIdentifier()).asOptional()
    else
        AST.Identifier.Optional.initNull();
    const methods = try this.parseMethods();
    return .{ .decl_class = .{
        .name = name,
        .super_class = super_class,
        .methods = methods,
    } };
}

fn parseMethods(this: *Parser) !AST.Tree.Methods.ListStart {
    _ = try this.expect(.brace_open);
    var list = this.tree.methods.newListBuilder();
    while (try this.peekKind() == .identifier) {
        const function = try this.parseMethod();
        _ = try list.append(function);
    }
    _ = try this.expect(.brace_close);
    return list.start;
}

fn parseMethod(this: *Parser) !AST.Function {
    const name = try this.parseIdentifier();
    const parameters = try this.parseParameters();
    const body = try this.parseBlock();
    return .{
        .name = name,
        .parameters = parameters,
        .body = body,
    };
}

fn parseParameters(this: *Parser) !AST.Tree.Parameters.ListStart {
    _ = try this.expect(.paren_open);
    var list = this.tree.parameters.newListBuilder();
    var first = true;
    while (true) {
        const name = try this.expectOneOf(if (first) &.{ .identifier, .paren_close } else &.{.identifier});
        first = false;
        if (name.kind == .paren_close) {
            break;
        }
        const parameter = try this.lookupIdentifier(name.span);
        _ = try list.append(parameter);
        const next = try this.expectOneOf(&.{ .punct_comma, .paren_close });
        if (next.kind == .paren_close) {
            break;
        }
    }
    return list.start;
}

fn parseFunction(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_fun);
    const function = try this.parseMethod();
    return .{ .decl_function = function };
}

fn parseVariable(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_var);
    const name = try this.parseIdentifier();
    var rhs = AST.ExpressionRef.Optional.initNull();
    if (try this.nextIf(.op_assign)) |_| {
        const expression = try this.parseExpression();
        rhs = (try this.addExpression(expression)).asOptional();
    }
    _ = try this.expect(.punct_semicolon);
    return .{ .decl_variable = .{
        .lhs = name,
        .rhs = rhs,
    } };
}

fn parseStatement(this: *Parser) Error!AST.Statement {
    return switch (try this.peekKind()) {
        .brace_open => .{ .stmt_block = try this.parseBlock() },
        .keyword_for => try this.parseFor(),
        .keyword_if => try this.parseIf(),
        .keyword_print => try this.parsePrint(),
        .keyword_return => try this.parseReturn(),
        .keyword_while => try this.parseWhile(),
        else => this.parseExpressionStatement() catch |err| {
            if (err == ParseError.expected_expression) {
                return ParseError.expected_statement;
            } else {
                return err;
            }
        },
    };
}

fn parseBlock(this: *Parser) !AST.Block {
    _ = try this.expect(.brace_open);
    const list = try this.parseDeclarations();
    _ = try this.expect(.brace_close);
    return .{ .statements = list };
}

fn parseFor(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_for);
    _ = try this.expect(.paren_open);
    const initialization = try this.parseForInitialization();
    const condition = try this.parseForCondition();
    const advancement = try this.parseForAdvancement();
    _ = try this.expect(.paren_close);
    const body = try this.addStatement(try this.parseStatement());
    return .{ .stmt_for = .{
        .initialization = initialization,
        .condition = condition,
        .advancement = advancement,
        .body = body,
    } };
}

fn parseForInitialization(this: *Parser) !AST.StatementRef.Optional {
    if (try this.nextIf(.punct_semicolon)) |_| {
        return AST.StatementRef.Optional.initNull();
    }
    if (try this.peekIf(.keyword_var)) |_| {
        const variable = try this.parseVariable();
        return (try this.addStatement(variable)).asOptional();
    }
    const expression = try this.parseExpressionStatement();
    return (try this.addStatement(expression)).asOptional();
}

fn parseForCondition(this: *Parser) !AST.ExpressionRef.Optional {
    if (try this.nextIf(.punct_semicolon)) |_| {
        return AST.ExpressionRef.Optional.initNull();
    }
    const expression = try this.parseExpression();
    _ = try this.expect(.punct_semicolon);
    return (try this.addExpression(expression)).asOptional();
}

fn parseForAdvancement(this: *Parser) !AST.ExpressionRef.Optional {
    if (try this.peekKind() == .paren_close) {
        return AST.ExpressionRef.Optional.initNull();
    }
    const expression = try this.parseExpression();
    return (try this.addExpression(expression)).asOptional();
}

fn parseIf(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_if);
    _ = try this.expect(.paren_open);
    const condition = try this.addExpression(try this.parseExpression());
    const true_body = try this.addStatement(try this.parseStatement());
    var false_body = AST.StatementRef.Optional.initNull();
    if (try this.nextIf(.keyword_else)) |_| {
        false_body = (try this.addStatement(try this.parseStatement())).asOptional();
    }
    return .{ .stmt_if = .{
        .condition = condition,
        .true_body = true_body,
        .false_body = false_body,
    } };
}

fn parsePrint(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_print);
    const rhs = try this.addExpression(try this.parseExpression());
    _ = try this.expect(.punct_semicolon);
    return .{ .stmt_print = .{ .rhs = rhs } };
}

fn parseReturn(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_return);
    if (try this.nextIf(.punct_semicolon)) |_| {
        return .{ .stmt_return = .{ .rhs = AST.ExpressionRef.Optional.initNull() } };
    }
    const rhs = try this.addExpression(try this.parseExpression());
    _ = try this.expect(.punct_semicolon);
    return .{ .stmt_return = .{ .rhs = rhs.asOptional() } };
}

fn parseWhile(this: *Parser) !AST.Statement {
    _ = try this.expect(.keyword_while);
    _ = try this.expect(.paren_open);
    const condition = try this.addExpression(try this.parseExpression());
    const body = try this.addStatement(try this.parseStatement());
    return .{ .stmt_while = .{
        .condition = condition,
        .body = body,
    } };
}

fn parseExpressionStatement(this: *Parser) !AST.Statement {
    const expression = try this.parseExpression();
    _ = try this.expect(.punct_semicolon);
    return .{ .stmt_expression = try this.addExpression(expression) };
}

fn parseExpression(this: *Parser) Error!AST.Expression {
    return try this.parseAssignment();
}

fn parseAssignment(this: *Parser) !AST.Expression {
    const lhs = try this.parseOr();
    if (try this.nextIf(.op_assign)) |_| {
        const rhs = try this.addExpression(try this.parseAssignment());
        return switch (lhs) {
            .leaf_identifier => |identifier| .{
                .expr_assign_identifier = .{
                    .lhs = identifier,
                    .rhs = rhs,
                },
            },
            .expr_dot => |dot| .{
                .expr_assign_dot = .{
                    .object = dot.lhs,
                    .property = dot.rhs,
                    .rhs = rhs,
                },
            },
            else => return ParseError.cannot_assign,
        };
    } else {
        return lhs;
    }
}

fn parseBinary(
    this: *Parser,
    kinds: []const Token.Kind,
    lower: fn (parser: *Parser) Error!AST.Expression,
    join: fn (kind: Token.Kind, binary: AST.Binary) AST.Expression,
) !AST.Expression {
    var current = try lower(this);
    while (try this.nextIfOneOf(kinds)) |operator| {
        const rhs = try this.addExpression(try lower(this));
        const lhs = try this.addExpression(current);
        current = join(operator.kind, .{
            .lhs = lhs,
            .rhs = rhs,
        });
    }
    return current;
}

fn parseOr(this: *Parser) !AST.Expression {
    return this.parseBinary(&.{.keyword_or}, parseAnd, joinOr);
}

fn joinOr(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    _ = operator;
    return .{ .expr_or = binary };
}

fn parseAnd(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{.keyword_and}, parseEquality, joinAnd);
}

fn joinAnd(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    _ = operator;
    return .{ .expr_and = binary };
}

fn parseEquality(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_eq, .op_ne }, parseComparison, joinEquality);
}

fn joinEquality(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    return if (operator == .op_eq) .{ .expr_eq = binary } else .{ .expr_ne = binary };
}

fn parseComparison(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_gt, .op_ge, .op_lt, .op_le }, parseSum, joinComparison);
}

fn joinComparison(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    return switch (operator) {
        .op_gt => .{ .expr_gt = binary },
        .op_ge => .{ .expr_ge = binary },
        .op_lt => .{ .expr_lt = binary },
        .op_le => .{ .expr_le = binary },
        else => unreachable,
    };
}

fn parseSum(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_add, .op_sub }, parseProduct, joinSum);
}

fn joinSum(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    return if (operator == .op_add) .{ .expr_add = binary } else .{ .expr_sub = binary };
}

fn parseProduct(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_mul, .op_div }, parseUnary, joinProduct);
}

fn joinProduct(operator: Token.Kind, binary: AST.Binary) AST.Expression {
    return if (operator == .op_mul) .{ .expr_mul = binary } else .{ .expr_div = binary };
}

fn parseUnary(this: *Parser) !AST.Expression {
    if (try this.nextIfOneOf(&.{ .op_not, .op_sub })) |operator| {
        const inner = try this.parseUnary();
        const rhs = try this.addExpression(inner);
        const unary = .{ .rhs = rhs };
        return if (operator.kind == .op_not) .{ .expr_not = unary } else .{ .expr_neg = unary };
    }
    return try this.parseDotCallChain();
}

fn parseDotCallChain(this: *Parser) !AST.Expression {
    var current = try this.parsePrimary();
    while (try this.peekIfOneOf(&.{ .paren_open, .op_dot })) |token| {
        const lhs = try this.addExpression(current);
        current = if (token.kind == .paren_open)
            try this.parseCallAfter(lhs)
        else
            try this.parseDotAfter(lhs);
    }
    return current;
}

fn parseCallAfter(this: *Parser, lhs: AST.ExpressionRef) !AST.Expression {
    const arguments = try this.parseArguments();
    return .{ .expr_call = .{
        .lhs = lhs,
        .arguments = arguments,
    } };
}

fn parseArguments(this: *Parser) !AST.Tree.Expressions.ListStart {
    _ = try this.expect(.paren_open);
    var list = this.tree.expressions.newListBuilder();
    if (try this.nextIf(.paren_close)) |_| {
        return list.start;
    }
    while (true) {
        const argument = try this.parseExpression();
        _ = try list.append(argument);
        const next = try this.expectOneOf(&.{ .punct_comma, .paren_close });
        if (next.kind == .paren_close) {
            break;
        }
    }
    return list.start;
}

fn parseDotAfter(this: *Parser, lhs: AST.ExpressionRef) !AST.Expression {
    _ = try this.expect(.op_dot);
    const rhs = try this.parseIdentifier();
    return .{ .expr_dot = .{ .lhs = lhs, .rhs = rhs } };
}

fn parsePrimary(this: *Parser) !AST.Expression {
    const token = try this.tokenizer.peek();
    const expression: AST.Expression = switch (token.kind) {
        .identifier => return .{ .leaf_identifier = try this.parseIdentifier() },
        .keyword_false => .{ .leaf_boolean = .{ .value = false } },
        .keyword_nil => .{ .leaf_nil = void{} },
        .keyword_super => return try this.parseSuper(),
        .keyword_this => .{ .leaf_this = void{} },
        .keyword_true => .{ .leaf_boolean = .{ .value = true } },
        .lit_number => return try this.parseNumber(),
        .lit_string => .{ .leaf_string = .{ .span = token.span } },
        .paren_open => return try this.parseParen(),
        else => return ParseError.expected_expression,
    };
    try this.skip();
    return expression;
}

fn parseSuper(this: *Parser) !AST.Expression {
    _ = try this.expect(.keyword_super);
    _ = try this.expect(.op_dot);
    const rhs = try this.parseIdentifier();
    return .{ .leaf_super = .{ .rhs = rhs } };
}

fn parseNumber(this: *Parser) !AST.Expression {
    const span = (try this.expect(.lit_number)).span;
    const source = this.tokenizer.source;
    var index = span.start;
    var value: f64 = 0.0;
    while (index < span.end and source[index] != '.') {
        value *= 10.0;
        value += @floatFromInt(source[index] - '0');
        index += 1;
    }
    index += 1;
    var factor: f64 = 1.0;
    while (index < span.end) {
        factor *= 0.1;
        value += factor * @as(f64, @floatFromInt(source[index] - '0'));
        index += 1;
    }
    return .{ .leaf_number = .{ .value = value } };
}

fn parseParen(this: *Parser) !AST.Expression {
    _ = try this.expect(.paren_open);
    const expression = try this.parseExpression();
    _ = try this.expect(.paren_close);
    return expression;
}

fn parseIdentifier(this: *Parser) !AST.Identifier {
    const name = try this.expect(.identifier);
    return this.lookupIdentifier(name.span);
}

fn lookupIdentifier(this: *Parser, span: Span) !AST.Identifier {
    const name = this.tokenizer.source[span.start..span.end];
    const result = try this.identifiers.getOrPutValue(name, this.identifiers.count() + 1);
    const id = result.value_ptr.*;
    return .{ .index = id };
}

fn peekKind(this: *Parser) !Token.Kind {
    const token = try this.tokenizer.peek();
    return token.kind;
}

fn skip(this: *Parser) !void {
    _ = try this.tokenizer.next();
}

fn addStatement(this: *Parser, statement: AST.Statement) !AST.StatementRef {
    return try this.tree.statements.add(statement);
}

fn addExpression(this: *Parser, expression: AST.Expression) !AST.ExpressionRef {
    return try this.tree.expressions.add(expression);
}

fn singleKind(kind: Token.Kind) Token.KindSet {
    return Token.KindSet.initOne(kind);
}

fn manyKinds(kinds: []const Token.Kind) Token.KindSet {
    return Token.KindSet.initMany(kinds);
}

fn checkIfInSet(this: *Parser, kinds: Token.KindSet, consume: bool) !?Token {
    const token = try this.tokenizer.peek();
    if (!kinds.contains(token.kind)) {
        return null;
    }
    if (consume) {
        try this.skip();
    }
    return token;
}

fn nextIf(this: *Parser, kind: Token.Kind) !?Token {
    return this.checkIfInSet(singleKind(kind), true);
}

fn nextIfOneOf(this: *Parser, kinds: []const Token.Kind) !?Token {
    return this.checkIfInSet(manyKinds(kinds), true);
}

fn peekIf(this: *Parser, kind: Token.Kind) !?Token {
    return this.checkIfInSet(singleKind(kind), false);
}

fn peekIfOneOf(this: *Parser, kinds: []const Token.Kind) !?Token {
    return this.checkIfInSet(manyKinds(kinds), false);
}

fn expectation(this: *Parser, kinds: Token.KindSet, consume: bool) !Token {
    const token = try this.checkIfInSet(kinds, consume);
    if (token) |found| {
        return found;
    }
    this.expected = kinds;
    return ParseError.unexpected_token;
}

fn expect(this: *Parser, kind: Token.Kind) !Token {
    return this.expectation(singleKind(kind), true);
}

fn expectOneOf(this: *Parser, kinds: []const Token.Kind) !Token {
    return this.expectation(manyKinds(kinds), true);
}

fn expectToPeek(this: *Parser, kind: Token.Kind) !Token {
    return this.expectation(singleKind(kind), false);
}

fn expectToPeekOneOf(this: *Parser, kinds: []const Token.Kind) !Token {
    return this.expectation(manyKinds(kinds), false);
}
