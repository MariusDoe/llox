const std = @import("std");

pub fn LinkedArrayList(T: type) type {
    return struct {
        const This = @This();

        const Element = struct {
            value: T,
            next: OptionalRef,
        };

        const Array = std.ArrayList(Element);

        array: Array,

        pub fn init(allocator: std.mem.Allocator) This {
            return .{ .array = Array.init(allocator) };
        }

        pub fn deinit(this: This) void {
            this.array.deinit();
        }

        pub fn add(this: *This, value: T) !Ref {
            try this.array.append(.{
                .value = value,
                .next = OptionalRef.initNull(),
            });
            return .{ .index = this.array.items.len };
        }

        pub fn newListBuilder() ListBuilder {
            return .{
                .start = ListStart.initEmpty(),
                .end = OptionalRef.initNull(),
            };
        }

        pub fn appendTo(this: *This, list: *ListBuilder, value: T) !void {
            const index = (try this.add(value)).index;
            if (this.getElement(list.end.index_or_zero)) |element| {
                element.next.index_or_zero = index;
            }
            list.end.index_or_zero = index;
            if (list.start.start_or_zero == 0) {
                list.start.start_or_zero = index;
            }
        }

        fn elementAt(this: This, index: usize) *Element {
            return &this.array.items[index - 1];
        }

        fn getElement(this: This, index: usize) ?*Element {
            if (index == 0) {
                return null;
            }
            return this.elementAt(index);
        }

        pub fn get(this: This, index: OptionalRef) ?*T {
            const element = this.getElement(index.index_or_zero) orelse return null;
            return &element.value;
        }

        pub fn at(this: This, index: Ref) *T {
            return &this.elementAt(index.index).value;
        }

        pub fn iterate(this: This, list: ListStart) ListIterator {
            return .{
                .array = this,
                .index = list.start_or_zero,
            };
        }

        pub const Ref = struct {
            // starts at 1
            index: usize,

            pub fn asOptional(this: Ref) OptionalRef {
                return .{ .index_or_zero = this.index };
            }
        };

        pub const OptionalRef = struct {
            index_or_zero: usize,

            pub fn initNull() OptionalRef {
                return .{ .index_or_zero = 0 };
            }

            pub fn isNull(this: OptionalRef) bool {
                return this.index_or_zero == 0;
            }
        };

        pub const ListStart = struct {
            start_or_zero: usize,

            pub fn initEmpty() ListStart {
                return .{ .start_or_zero = 0 };
            }

            pub fn isEmpty(this: ListStart) bool {
                return this.start_or_zero == 0;
            }
        };

        pub const ListBuilder = struct {
            start: ListStart,
            end: OptionalRef,
        };

        const ListIterator = struct {
            array: This,
            index: usize,

            pub fn next(this: *ListIterator) ?*T {
                const element = this.array.getElement(this.index) orelse return null;
                this.index = element.next.index_or_zero;
                return &element.value;
            }
        };
    };
}
