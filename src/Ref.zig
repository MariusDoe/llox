pub fn Ref(T: type) type {
    return struct {
        // starts at 1
        index: usize,

        const This = @This();

        pub const Target = T;

        pub const Optional = struct {
            index_or_zero: usize,

            pub fn initNull() Optional {
                return .{ .index_or_zero = 0 };
            }

            pub fn isNull(this: Optional) bool {
                return this.index_or_zero == 0;
            }

            pub fn asNullable(this: Optional) ?This {
                if (this.isNull()) {
                    return null;
                } else {
                    return .{ .index = this.index_or_zero };
                }
            }
        };

        pub fn asOptional(this: This) Optional {
            return .{ .index_or_zero = this.index };
        }
    };
}
