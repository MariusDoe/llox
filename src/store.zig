const std = @import("std");
const GenericRef = @import("Ref.zig").Ref;

pub fn RefStore(T: type) type {
    return struct {
        const This = @This();

        const Array = std.ArrayList(T);

        pub const Ref = GenericRef(T);

        array: Array,

        pub fn init(allocator: std.mem.Allocator) This {
            return .{ .array = Array.init(allocator) };
        }

        pub fn deinit(this: This) void {
            this.array.deinit();
        }

        pub fn len(this: This) usize {
            return this.array.items.len;
        }

        pub fn add(this: *This, value: T) !Ref {
            try this.array.append(value);
            return .{ .index = this.array.items.len };
        }

        pub fn at(this: This, ref: Ref) *T {
            return ref.get(this.array.items);
        }

        pub fn get(this: This, ref: Ref.Optional) ?*T {
            return this.at(ref.asNullable() orelse return null);
        }
    };
}

pub fn LinkedRefStore(T: type) type {
    return struct {
        const This = @This();

        const Element = struct {
            value: T,
            next: Ref.Optional,
        };

        const Inner = RefStore(Element);
        pub const Ref = GenericRef(T);

        inner: Inner,

        pub fn init(allocator: std.mem.Allocator) This {
            return .{ .inner = Inner.init(allocator) };
        }

        pub fn deinit(this: This) void {
            this.inner.deinit();
        }

        pub fn len(this: This) usize {
            return this.inner.len();
        }

        pub fn add(this: *This, value: T) !Ref {
            const ref = try this.inner.add(.{
                .value = value,
                .next = Ref.Optional.initNull(),
            });
            return ref.cast(T);
        }

        pub fn newListBuilder(this: *This) ListBuilder {
            return .{
                .store = this,
                .start = ListStart.initEmpty(),
                .last = Ref.Optional.initNull(),
            };
        }

        fn elementAt(this: This, ref: Ref) *Element {
            return this.inner.at(ref.cast(Element));
        }

        fn getElement(this: This, ref: Ref.Optional) ?*Element {
            return this.inner.get(ref.cast(Element));
        }

        pub fn get(this: This, ref: Ref.Optional) ?*T {
            return &(this.getElement(ref) orelse return null).value;
        }

        pub fn at(this: This, ref: Ref) *T {
            return &this.elementAt(ref).value;
        }

        pub fn listLen(this: This, list: ListStart) usize {
            var list_len: usize = 0;
            var iter = This.iterate(this, list);
            while (iter.next()) |_| {
                list_len += 1;
            }
            return list_len;
        }

        pub fn iterate(this: This, list: ListStart) ListIterator {
            return .{
                .store = this,
                .current = list.first,
            };
        }

        pub const ListStart = struct {
            first: Ref.Optional,

            pub fn initEmpty() ListStart {
                return .{ .first = Ref.Optional.initNull() };
            }

            pub fn isEmpty(this: ListStart) bool {
                return this.first.isNull();
            }

            pub fn prepend(this: *ListStart, value: T, store: *This) !Ref {
                const ref = try store.add(value);
                store.elementAt(ref).next = this.first;
                this.first = ref.asOptional();
                return ref;
            }
        };

        pub const ListBuilder = struct {
            store: *This,
            start: ListStart,
            last: Ref.Optional,

            pub fn append(this: *ListBuilder, value: T) !Ref {
                const ref = try this.store.add(value);
                const optional_ref = ref.asOptional();
                if (this.store.getElement(this.last)) |element| {
                    element.next = optional_ref;
                }
                this.last = optional_ref;
                if (this.start.isEmpty()) {
                    this.start.first = optional_ref;
                }
                return ref;
            }
        };

        const ListIterator = struct {
            store: This,
            current: Ref.Optional,

            pub fn nextRef(this: *ListIterator) Ref.Optional {
                const ref = this.current;
                if (this.store.getElement(ref)) |element| {
                    this.current = element.next;
                }
                return ref;
            }

            pub fn next(this: *ListIterator) ?*T {
                return this.store.get(this.nextRef());
            }
        };
    };
}
