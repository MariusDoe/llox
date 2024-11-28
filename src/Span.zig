start: usize,
end: usize,

const This = @This();

pub fn join(a: This, b: This) This {
    return .{
        .start = @min(a.start, b.start),
        .end = @max(a.end, b.end),
    };
}

pub fn inset(this: This, distance: usize) This {
    return .{
        .start = this.start + distance,
        .end = this.end - distance,
    };
}

pub fn get(this: This, source: []const u8) []const u8 {
    return source[this.start..this.end];
}
