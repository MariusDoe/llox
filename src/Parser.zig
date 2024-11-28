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
    const class_token = try this.expect(.keyword_class);
    const name = try this.parseIdentifier();
    const super_class = if (try this.nextIf(.op_lt)) |_|
        (try this.parseIdentifier()).identifier.asOptional()
    else
        AST.Identifier.Optional.initNull();
    const methods = try this.parseMethods();
    return .{
        .kind = .{ .decl_class = .{
            .name = name.identifier,
            .super_class = super_class,
            .methods = methods.list,
        } },
        .span = Span.join(class_token.span, methods.span),
    };
}

const ParsedMethods = struct {
    list: AST.Tree.Methods.ListStart,
    span: Span,
};

fn parseMethods(this: *Parser) !ParsedMethods {
    const open = try this.expect(.brace_open);
    var list = this.tree.methods.newListBuilder();
    while (try this.peekKind() == .identifier) {
        const method = try this.parseMethod();
        _ = try list.append(method.function);
    }
    const close = try this.expect(.brace_close);
    return .{
        .list = list.start,
        .span = Span.join(open.span, close.span),
    };
}

const ParsedMethod = struct {
    function: AST.Function,
    span: Span,
};

fn parseMethod(this: *Parser) !ParsedMethod {
    const name = try this.parseIdentifier();
    const parameters = try this.parseParameters();
    const body = try this.parseBlock();
    return .{
        .function = .{
            .name = name.identifier,
            .parameters = parameters,
            .body = body.block,
        },
        .span = Span.join(name.span, body.span),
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
    const keyword = try this.expect(.keyword_fun);
    const method = try this.parseMethod();
    return .{
        .kind = .{ .decl_function = method.function },
        .span = Span.join(keyword.span, method.span),
    };
}

fn parseVariable(this: *Parser) !AST.Statement {
    const keyword = try this.expect(.keyword_var);
    const name = try this.parseIdentifier();
    var rhs = AST.ExpressionRef.Optional.initNull();
    if (try this.nextIf(.op_assign)) |_| {
        const expression = try this.parseExpression();
        rhs = (try this.addExpression(expression)).asOptional();
    }
    const semicolon = try this.expect(.punct_semicolon);
    return .{
        .kind = .{ .decl_variable = .{
            .lhs = name.identifier,
            .rhs = rhs,
        } },
        .span = Span.join(keyword.span, semicolon.span),
    };
}

fn parseStatement(this: *Parser) Error!AST.Statement {
    return switch (try this.peekKind()) {
        .brace_open => try this.parseBlockStatement(),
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

fn parseBlockStatement(this: *Parser) !AST.Statement {
    const parsed = try this.parseBlock();
    return .{
        .kind = .{ .stmt_block = parsed.block },
        .span = parsed.span,
    };
}

const ParsedBlock = struct {
    block: AST.Block,
    span: Span,
};

fn parseBlock(this: *Parser) !ParsedBlock {
    const open = try this.expect(.brace_open);
    const list = try this.parseDeclarations();
    const close = try this.expect(.brace_close);
    return .{
        .block = .{ .statements = list },
        .span = Span.join(open.span, close.span),
    };
}

fn parseFor(this: *Parser) !AST.Statement {
    const keyword = try this.expect(.keyword_for);
    _ = try this.expect(.paren_open);
    const initialization = try this.parseForInitialization();
    const condition = try this.parseForCondition();
    const advancement = try this.parseForAdvancement();
    _ = try this.expect(.paren_close);
    const body = try this.parseStatement();
    const body_added = try this.addStatement(body);
    return .{
        .kind = .{ .stmt_for = .{
            .initialization = initialization,
            .condition = condition,
            .advancement = advancement,
            .body = body_added,
        } },
        .span = Span.join(keyword.span, body.span),
    };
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
    const keyword = try this.expect(.keyword_if);
    _ = try this.expect(.paren_open);
    const condition = try this.addExpression(try this.parseExpression());
    const true_body = try this.parseStatement();
    const true_body_added = try this.addStatement(true_body);
    var span = Span.join(keyword.span, true_body.span);
    var false_body_added = AST.StatementRef.Optional.initNull();
    if (try this.nextIf(.keyword_else)) |_| {
        const false_body = try this.parseStatement();
        false_body_added = (try this.addStatement(false_body)).asOptional();
        span = Span.join(span, false_body.span);
    }
    return .{
        .kind = .{ .stmt_if = .{
            .condition = condition,
            .true_body = true_body_added,
            .false_body = false_body_added,
        } },
        .span = span,
    };
}

fn parsePrint(this: *Parser) !AST.Statement {
    const keyword = try this.expect(.keyword_print);
    const rhs = try this.addExpression(try this.parseExpression());
    const semicolon = try this.expect(.punct_semicolon);
    return .{
        .kind = .{ .stmt_print = .{
            .rhs = rhs,
        } },
        .span = Span.join(keyword.span, semicolon.span),
    };
}

fn parseReturn(this: *Parser) !AST.Statement {
    const keyword = try this.expect(.keyword_return);
    if (try this.nextIf(.punct_semicolon)) |semicolon| {
        return .{
            .kind = .{ .stmt_return = .{
                .rhs = AST.ExpressionRef.Optional.initNull(),
            } },
            .span = Span.join(keyword.span, semicolon.span),
        };
    }
    const rhs = try this.parseExpression();
    const rhs_added = try this.addExpression(rhs);
    const semicolon = try this.expect(.punct_semicolon);
    return .{
        .kind = .{ .stmt_return = .{
            .rhs = rhs_added.asOptional(),
        } },
        .span = Span.join(keyword.span, semicolon.span),
    };
}

fn parseWhile(this: *Parser) !AST.Statement {
    const keyword = try this.expect(.keyword_while);
    _ = try this.expect(.paren_open);
    const condition = try this.addExpression(try this.parseExpression());
    const body = try this.parseStatement();
    const body_added = try this.addStatement(body);
    return .{
        .kind = .{ .stmt_while = .{
            .condition = condition,
            .body = body_added,
        } },
        .span = Span.join(keyword.span, body.span),
    };
}

fn parseExpressionStatement(this: *Parser) !AST.Statement {
    const expression = try this.parseExpression();
    const expression_added = try this.addExpression(expression);
    const semicolon = try this.expect(.punct_semicolon);
    return .{
        .kind = .{ .stmt_expression = expression_added },
        .span = Span.join(expression.span, semicolon.span),
    };
}

fn parseExpression(this: *Parser) Error!AST.Expression {
    return try this.parseAssignment();
}

fn parseAssignment(this: *Parser) !AST.Expression {
    const lhs = try this.parseOr();
    if (try this.nextIf(.op_assign)) |_| {
        const rhs = try this.parseAssignment();
        const rhs_added = try this.addExpression(rhs);
        const kind: AST.ExpressionKind = switch (lhs.kind) {
            .leaf_identifier => |identifier| .{
                .expr_assign_identifier = .{
                    .lhs = identifier,
                    .rhs = rhs_added,
                },
            },
            .expr_dot => |dot| .{
                .expr_assign_dot = .{
                    .object = dot.lhs,
                    .property = dot.rhs,
                    .rhs = rhs_added,
                },
            },
            else => return ParseError.cannot_assign,
        };
        return .{
            .kind = kind,
            .span = Span.join(lhs.span, rhs.span),
        };
    } else {
        return lhs;
    }
}

fn parseBinary(
    this: *Parser,
    kinds: []const Token.Kind,
    lower: fn (parser: *Parser) Error!AST.Expression,
    join: fn (kind: Token.Kind, binary: AST.Binary) AST.ExpressionKind,
) !AST.Expression {
    var lhs = try lower(this);
    while (try this.nextIfOneOf(kinds)) |operator| {
        const rhs = try lower(this);
        const rhs_added = try this.addExpression(rhs);
        const lhs_added = try this.addExpression(lhs);
        lhs = .{
            .kind = join(operator.kind, .{
                .lhs = lhs_added,
                .rhs = rhs_added,
            }),
            .span = Span.join(lhs.span, rhs.span),
        };
    }
    return lhs;
}

fn parseOr(this: *Parser) !AST.Expression {
    return this.parseBinary(&.{.keyword_or}, parseAnd, joinOr);
}

fn joinOr(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
    _ = operator;
    return .{ .expr_or = binary };
}

fn parseAnd(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{.keyword_and}, parseEquality, joinAnd);
}

fn joinAnd(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
    _ = operator;
    return .{ .expr_and = binary };
}

fn parseEquality(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_eq, .op_ne }, parseComparison, joinEquality);
}

fn joinEquality(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
    return if (operator == .op_eq) .{ .expr_eq = binary } else .{ .expr_ne = binary };
}

fn parseComparison(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_gt, .op_ge, .op_lt, .op_le }, parseSum, joinComparison);
}

fn joinComparison(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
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

fn joinSum(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
    return if (operator == .op_add) .{ .expr_add = binary } else .{ .expr_sub = binary };
}

fn parseProduct(this: *Parser) !AST.Expression {
    return parseBinary(this, &.{ .op_mul, .op_div }, parseUnary, joinProduct);
}

fn joinProduct(operator: Token.Kind, binary: AST.Binary) AST.ExpressionKind {
    return if (operator == .op_mul) .{ .expr_mul = binary } else .{ .expr_div = binary };
}

fn parseUnary(this: *Parser) !AST.Expression {
    if (try this.nextIfOneOf(&.{ .op_not, .op_sub })) |operator| {
        const inner = try this.parseUnary();
        const rhs = try this.addExpression(inner);
        const unary = .{ .rhs = rhs };
        const kind: AST.ExpressionKind = if (operator.kind == .op_not)
            .{ .expr_not = unary }
        else
            .{ .expr_neg = unary };
        return .{
            .kind = kind,
            .span = Span.join(operator.span, inner.span),
        };
    }
    return try this.parseDotCallChain();
}

fn parseDotCallChain(this: *Parser) !AST.Expression {
    var current = try this.parsePrimary();
    while (try this.peekIfOneOf(&.{ .paren_open, .op_dot })) |token| {
        current = if (token.kind == .paren_open)
            try this.parseCallAfter(current)
        else
            try this.parseDotAfter(current);
    }
    return current;
}

fn parseCallAfter(this: *Parser, current: AST.Expression) !AST.Expression {
    const arguments = try this.parseArguments();
    const lhs = try this.addExpression(current);
    return .{
        .kind = .{ .expr_call = .{
            .lhs = lhs,
            .arguments = arguments.list,
        } },
        .span = Span.join(current.span, arguments.span),
    };
}

const ParsedArguments = struct {
    list: AST.Tree.Expressions.ListStart,
    span: Span,
};

fn parseArguments(this: *Parser) !ParsedArguments {
    const open = try this.expect(.paren_open);
    var span = open.span;
    var list = this.tree.expressions.newListBuilder();
    if (try this.nextIf(.paren_close)) |close| {
        span = Span.join(span, close.span);
        return .{
            .list = list.start,
            .span = span,
        };
    }
    while (true) {
        const argument = try this.parseExpression();
        _ = try list.append(argument);
        const next = try this.expectOneOf(&.{ .punct_comma, .paren_close });
        if (next.kind == .paren_close) {
            span = Span.join(span, next.span);
            break;
        }
    }
    return .{
        .list = list.start,
        .span = span,
    };
}

fn parseDotAfter(this: *Parser, current: AST.Expression) !AST.Expression {
    const lhs = try this.addExpression(current);
    _ = try this.expect(.op_dot);
    const rhs = try this.parseIdentifier();
    return .{
        .kind = .{ .expr_dot = .{
            .lhs = lhs,
            .rhs = rhs.identifier,
        } },
        .span = Span.join(current.span, rhs.span),
    };
}

fn parsePrimary(this: *Parser) !AST.Expression {
    const token = try this.tokenizer.peek();
    const kind: AST.ExpressionKind = switch (token.kind) {
        .identifier => return try this.parseLeafIdentifier(),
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
    return .{
        .kind = kind,
        .span = token.span,
    };
}

fn parseLeafIdentifier(this: *Parser) !AST.Expression {
    const parsed = try this.parseIdentifier();
    return .{
        .kind = .{
            .leaf_identifier = parsed.identifier,
        },
        .span = parsed.span,
    };
}

fn parseSuper(this: *Parser) !AST.Expression {
    const super = try this.expect(.keyword_super);
    _ = try this.expect(.op_dot);
    const rhs = try this.parseIdentifier();
    return .{
        .kind = .{ .leaf_super = .{
            .rhs = rhs.identifier,
        } },
        .span = Span.join(super.span, rhs.span),
    };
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
    return .{
        .kind = .{
            .leaf_number = .{ .value = value },
        },
        .span = span,
    };
}

fn parseParen(this: *Parser) !AST.Expression {
    _ = try this.expect(.paren_open);
    const expression = try this.parseExpression();
    _ = try this.expect(.paren_close);
    return expression;
}

const ParsedIdentifier = struct {
    identifier: AST.Identifier,
    span: Span,
};

fn parseIdentifier(this: *Parser) !ParsedIdentifier {
    const name = try this.expect(.identifier);
    const identifier = try this.lookupIdentifier(name.span);
    return .{
        .identifier = identifier,
        .span = name.span,
    };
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
