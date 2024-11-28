pub fn Ref(T: type) type {
    return struct {
        // starts at 1
        index: usize,

        const This = @This();

        pub const Target = T;

        pub fn cast(this: This, Other: type) Ref(Other) {
            return .{ .index = this.index };
        }

        pub fn get(this: This, slice: []Target) *Target {
            return &slice[this.index - 1];
        }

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

            pub fn cast(this: Optional, Other: type) Ref(Other).Optional {
                return .{ .index_or_zero = this.index_or_zero };
            }

            pub fn get(this: Optional, slice: []Target) ?*Target {
                return &slice[(this.asNullable() orelse return null).index];
            }
        };

        pub fn asOptional(this: This) Optional {
            return .{ .index_or_zero = this.index };
        }
    };
}
