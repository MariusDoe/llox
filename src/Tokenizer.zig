const std = @import("std");
const Span = @import("Span.zig");
const Token = @import("Token.zig");

source: []const u8,
index: usize,
peeked: ?Token,

const Tokenizer = @This();

pub const Error = error{
    unexpected_end_of_file,
    unexpected_character,
    missing_digits_after_decimal_point,
};

pub fn init(source: []const u8) Tokenizer {
    return .{
        .source = source,
        .index = 0,
        .peeked = null,
    };
}

pub fn next(this: *Tokenizer) Error!Token {
    if (this.peeked) |token| {
        this.peeked = null;
        return token;
    }
    return this.nextToken();
}

pub fn peek(this: *Tokenizer) Error!Token {
    if (this.peeked) |token| {
        return token;
    }
    const token = try this.nextToken();
    this.peeked = token;
    return token;
}

pub fn printErrorMessage(this: Tokenizer, err: Error, path: []u8, writer: anytype) !void {
    try this.printErrorMessageLocation(this.index, path, writer);
    try printErrorMessageDetail(err, writer);
}

pub fn printErrorMessageDetail(err: Error, writer: anytype) !void {
    switch (err) {
        Error.unexpected_end_of_file => try writer.print("unexpected end of file\n", .{}),
        Error.unexpected_character => try writer.print("unexpected character\n", .{}),
        Error.missing_digits_after_decimal_point => try writer.print("missing digits after decimal point\n", .{}),
    }
}

pub fn printErrorMessageLocation(this: Tokenizer, start: usize, path: []u8, writer: anytype) !void {
    const before = this.source[0..start];
    const line = std.mem.count(u8, before, "\n") + 1;
    const column = start - (std.mem.lastIndexOf(u8, before, "\n") orelse 0);
    try writer.print("parse error at {s}:{}:{}: ", .{ path, line, column });
}

fn nextToken(this: *Tokenizer) !Token {
    this.skipWhitespace();
    if (this.parseEndOfFile()) |token| {
        return token;
    }
    if (try this.parseNumber()) |token| {
        return token;
    }
    if (try this.parseString()) |token| {
        return token;
    }
    if (this.parseTwoCharacterOperator()) |token| {
        return token;
    }
    if (this.parseSingleCharacterOperator()) |token| {
        return token;
    }
    if (this.parseWord()) |token| {
        return token;
    }
    return Error.unexpected_character;
}

fn skipWhitespace(this: *Tokenizer) void {
    while (this.index < this.source.len) {
        if (std.ascii.isWhitespace(this.source[this.index])) {
            this.index += 1;
            continue;
        }
        if (this.source[this.index] == '/' and this.index + 1 < this.source.len and this.source[this.index + 1] == '/') {
            // comment
            this.index += 2;
            while (this.index < this.source.len and this.source[this.index] != '\n') {
                this.index += 1;
            }
            continue;
        }
        break;
    }
}

fn parseEndOfFile(this: *Tokenizer) ?Token {
    if (this.index != this.source.len) {
        return null;
    }
    return .{ .kind = .end_of_file, .span = this.emptySpan() };
}

fn parseNumber(this: *Tokenizer) !?Token {
    const start = this.index;
    this.parseWhile(std.ascii.isDigit);
    if (this.index == start) {
        return null;
    }
    if (this.index == this.source.len or this.source[this.index] != '.') {
        return .{ .kind = .lit_number, .span = this.spanFrom(start) };
    }
    this.index += 1;
    const after_decimal_point = this.index;
    this.parseWhile(std.ascii.isDigit);
    if (this.index == after_decimal_point) {
        return Error.missing_digits_after_decimal_point;
    }
    return .{ .kind = .lit_number, .span = this.spanFrom(start) };
}

fn parseString(this: *Tokenizer) !?Token {
    const start = this.index;
    if (this.source[start] != '"') {
        return null;
    }
    this.index += 1;
    this.parseWhile(isInString);
    if (this.index == this.source.len) {
        return Error.unexpected_end_of_file;
    }
    this.index += 1;
    return .{ .kind = .lit_string, .span = this.spanFrom(start) };
}

fn isInString(character: u8) bool {
    return character != '"';
}

fn parseTwoCharacterOperator(this: *Tokenizer) ?Token {
    if (this.index + 1 == this.source.len or this.source[this.index + 1] != '=') {
        return null;
    }
    const kind: Token.Kind = switch (this.source[this.index]) {
        '<' => .op_le,
        '>' => .op_ge,
        '=' => .op_eq,
        '!' => .op_ne,
        else => return null,
    };
    return .{ .kind = kind, .span = this.advanceBy(2) };
}

fn parseSingleCharacterOperator(this: *Tokenizer) ?Token {
    const kind = single_character_lookup[this.source[this.index]] orelse return null;
    return .{ .kind = kind, .span = this.advanceBy(1) };
}

fn parseWord(this: *Tokenizer) ?Token {
    const start = this.index;
    if (!std.ascii.isAlphabetic(this.source[start])) {
        return null;
    }
    this.parseWhile(std.ascii.isAlphanumeric);
    const kind = keywords.get(this.source[start..this.index]) orelse .identifier;
    return .{ .kind = kind, .span = this.spanFrom(start) };
}

fn emptySpan(this: *Tokenizer) Span {
    return .{ .start = this.index, .end = this.index };
}

fn spanFrom(this: *Tokenizer, start: usize) Span {
    return .{ .start = start, .end = this.index };
}

fn advanceBy(this: *Tokenizer, distance: usize) Span {
    const start = this.index;
    this.index += distance;
    return this.spanFrom(start);
}

fn parseWhile(this: *Tokenizer, predicate: fn (character: u8) bool) void {
    while (this.index < this.source.len and predicate(this.source[this.index])) {
        this.index += 1;
    }
}

const keywords = std.StaticStringMap(Token.Kind).initComptime(.{
    .{ "nil", .keyword_nil },
    .{ "false", .keyword_false },
    .{ "true", .keyword_true },
    .{ "and", .keyword_and },
    .{ "or", .keyword_or },
    .{ "var", .keyword_var },
    .{ "if", .keyword_if },
    .{ "else", .keyword_else },
    .{ "while", .keyword_while },
    .{ "for", .keyword_for },
    .{ "fun", .keyword_fun },
    .{ "return", .keyword_return },
    .{ "class", .keyword_class },
    .{ "this", .keyword_this },
    .{ "super", .keyword_super },
    .{ "print", .keyword_print },
});

const single_character_lookup = block: {
    var lookup = [_]?Token.Kind{null} ** 256;
    lookup['+'] = .op_add;
    lookup['-'] = .op_sub;
    lookup['*'] = .op_mul;
    lookup['/'] = .op_div;
    lookup['<'] = .op_lt;
    lookup['>'] = .op_gt;
    lookup['!'] = .op_not;
    lookup['.'] = .op_dot;
    lookup['='] = .op_assign;
    lookup['('] = .paren_open;
    lookup[')'] = .paren_close;
    lookup['{'] = .brace_open;
    lookup['}'] = .brace_close;
    lookup[','] = .punct_comma;
    lookup[';'] = .punct_semicolon;
    break :block lookup;
};
