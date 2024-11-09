const std = @import("std");
const GenericRef = @import("Ref.zig").Ref;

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

        pub fn newListBuilder(this: *This) ListBuilder {
            return .{
                .list = this,
                .start = ListStart.initEmpty(),
                .end = OptionalRef.initNull(),
            };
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

        pub const Ref = GenericRef(T);

        pub const OptionalRef = Ref.Optional;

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
            list: *This,
            start: ListStart,
            end: OptionalRef,

            pub fn append(this: *ListBuilder, value: T) !void {
                const index = (try this.list.add(value)).index;
                if (this.list.getElement(this.end.index_or_zero)) |element| {
                    element.next.index_or_zero = index;
                }
                this.end.index_or_zero = index;
                if (this.start.start_or_zero == 0) {
                    this.start.start_or_zero = index;
                }
            }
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
