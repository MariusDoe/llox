const std = @import("std");
const Source = @import("Source.zig");
const Span = @import("Span.zig");
const Token = @import("Token.zig");

source: *const Source,
index: usize,
peeked: ?Token,

const Tokenizer = @This();

pub fn init(source: *const Source) Tokenizer {
    return .{
        .source = source,
        .index = 0,
        .peeked = null,
    };
}

pub fn next(this: *Tokenizer) !Token {
    if (this.peeked) |token| {
        this.peeked = null;
        return token;
    }
    return this.nextToken();
}

pub fn peek(this: *Tokenizer) !Token {
    if (this.peeked) |token| {
        return token;
    }
    const token = try this.nextToken();
    this.peeked = token;
    return token;
}

fn fail(this: Tokenizer, comptime format: []const u8, args: anytype) !noreturn {
    return try this.source.fail(this.emptySpan(), format, args);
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
    try this.fail("unexpected character", .{});
}

fn skipWhitespace(this: *Tokenizer) void {
    while (this.currentCharacter()) |current| {
        if (std.ascii.isWhitespace(current)) {
            this.index += 1;
            continue;
        }
        if (current == '/' and this.nextCharacter() == '/') {
            // comment
            this.index += 2;
            while (this.currentCharacter()) |comment| {
                this.index += 1;
                if (comment == '\n') {
                    break;
                }
            }
            continue;
        }
        break;
    }
}

fn parseEndOfFile(this: *Tokenizer) ?Token {
    if (this.currentCharacter() != null) {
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
    if (this.currentCharacter() != '.') {
        return .{ .kind = .lit_number, .span = this.spanFrom(start) };
    }
    this.index += 1;
    const after_decimal_point = this.index;
    this.parseWhile(std.ascii.isDigit);
    if (this.index == after_decimal_point) {
        try this.fail("missing digits after decimal point", .{});
    }
    return .{ .kind = .lit_number, .span = this.spanFrom(start) };
}

fn parseString(this: *Tokenizer) !?Token {
    const start = this.index;
    if (this.currentCharacter() != '"') {
        return null;
    }
    this.index += 1;
    this.parseWhile(isInString);
    if (this.currentCharacter() == null) {
        try this.fail("unexpected end of file while parsing string", .{});
    }
    this.index += 1;
    return .{ .kind = .lit_string, .span = this.spanFrom(start) };
}

fn isInString(character: u8) bool {
    return character != '"';
}

fn parseTwoCharacterOperator(this: *Tokenizer) ?Token {
    if (this.nextCharacter() != '=') {
        return null;
    }
    const kind: Token.Kind = switch (this.currentCharacter() orelse unreachable) {
        '<' => .op_le,
        '>' => .op_ge,
        '=' => .op_eq,
        '!' => .op_ne,
        else => return null,
    };
    return .{ .kind = kind, .span = this.advanceBy(2) };
}

fn parseSingleCharacterOperator(this: *Tokenizer) ?Token {
    const current = this.currentCharacter() orelse return null;
    const kind = single_character_lookup[current] orelse return null;
    return .{ .kind = kind, .span = this.advanceBy(1) };
}

fn parseWord(this: *Tokenizer) ?Token {
    const start = this.index;
    if (!isWordStartCharacter(this.currentCharacter() orelse return null)) {
        return null;
    }
    this.parseWhile(isWordCharacter);
    const kind = keywords.get(this.source.content[start..this.index]) orelse .identifier;
    return .{ .kind = kind, .span = this.spanFrom(start) };
}

fn isWordStartCharacter(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isWordCharacter(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn emptySpan(this: Tokenizer) Span {
    return .{ .start = this.index, .end = this.index };
}

fn spanFrom(this: Tokenizer, start: usize) Span {
    return .{ .start = start, .end = this.index };
}

fn isAtEnd(this: Tokenizer) bool {
    return this.index == this.source.len();
}

fn currentCharacter(this: Tokenizer) ?u8 {
    return this.source.get(this.index);
}

fn nextCharacter(this: Tokenizer) ?u8 {
    return this.source.get(this.index + 1);
}

fn advanceBy(this: *Tokenizer, distance: usize) Span {
    const start = this.index;
    this.index += distance;
    return this.spanFrom(start);
}

fn parseWhile(this: *Tokenizer, predicate: fn (character: u8) bool) void {
    while (predicate(this.currentCharacter() orelse return)) {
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
    lookup['['] = .bracket_open;
    lookup[']'] = .bracket_close;
    lookup['{'] = .brace_open;
    lookup['}'] = .brace_close;
    lookup[','] = .punct_comma;
    lookup[';'] = .punct_semicolon;
    break :block lookup;
};
