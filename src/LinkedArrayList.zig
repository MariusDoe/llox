const std = @import("std");
const GenericRef = @import("Ref.zig").Ref;

pub fn LinkedArrayList(T: type) type {
    return struct {
        const This = @This();

        const Element = struct {
            value: T,
            next: Ref.Optional,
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
                .next = Ref.Optional.initNull(),
            });
            return .{ .index = this.array.items.len };
        }

        pub fn newListBuilder(this: *This) ListBuilder {
            return .{
                .list = this,
                .start = ListStart.initEmpty(),
                .last = Ref.Optional.initNull(),
            };
        }

        fn elementAt(this: This, ref: Ref) *Element {
            return &this.array.items[ref.index - 1];
        }

        fn getElement(this: This, ref: Ref.Optional) ?*Element {
            return this.elementAt(ref.asNullable() orelse return null);
        }

        pub fn get(this: This, ref: Ref.Optional) ?*T {
            return &(this.getElement(ref) orelse return null).value;
        }

        pub fn at(this: This, ref: Ref) *T {
            return &this.elementAt(ref).value;
        }

        pub fn iterate(this: This, list: ListStart) ListIterator {
            return .{
                .array = this,
                .current = list.first,
            };
        }

        pub const Ref = GenericRef(T);

        pub const ListStart = struct {
            first: Ref.Optional,

            pub fn initEmpty() ListStart {
                return .{ .first = Ref.Optional.initNull() };
            }

            pub fn isEmpty(this: ListStart) bool {
                return this.first.isNull();
            }

            pub fn prepend(this: *ListStart, value: T, array: *This) !void {
                const ref = try array.add(value);
                array.elementAt(ref).next = this.first;
                this.first = ref.asOptional();
            }
        };

        pub const ListBuilder = struct {
            list: *This,
            start: ListStart,
            last: Ref.Optional,

            pub fn append(this: *ListBuilder, value: T) !void {
                const ref = (try this.list.add(value)).asOptional();
                if (this.list.getElement(this.last)) |element| {
                    element.next = ref;
                }
                this.last = ref;
                if (this.start.isEmpty()) {
                    this.start.first = ref;
                }
            }
        };

        const ListIterator = struct {
            array: This,
            current: Ref.Optional,

            pub fn next(this: *ListIterator) ?*T {
                const element = this.array.getElement(this.current) orelse return null;
                this.current = element.next;
                return &element.value;
            }
        };
    };
}
