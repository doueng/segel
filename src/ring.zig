//! A FIFO ring that grows on the heap, doubling from `initial` up to `max`
//! items. A push past `max` is refused and counted in `dropped`, never lost
//! unseen. Used for the compositor's event queue, which wlroots callbacks
//! fill and the Clojure main fiber drains.
const std = @import("std");

pub fn Ring(comptime T: type, comptime initial: usize, comptime max: usize) type {
    comptime std.debug.assert(initial > 0 and initial <= max);
    return struct {
        const Self = @This();
        const alloc = std.heap.c_allocator;

        items: []T = &.{},
        head: usize = 0,
        count: usize = 0,
        /// Pushes refused because the ring was at `max` or out of memory.
        dropped: u64 = 0,

        /// Append `item`; false (and `dropped` counts it) when full.
        pub fn push(self: *Self, item: T) bool {
            if (self.count == self.items.len) {
                self.grow() catch {
                    self.dropped += 1;
                    return false;
                };
            }
            self.items[(self.head + self.count) % self.items.len] = item;
            self.count += 1;
            return true;
        }

        pub fn pop(self: *Self) ?T {
            if (self.count == 0) return null;
            const item = self.items[self.head];
            self.head = (self.head + 1) % self.items.len;
            self.count -= 1;
            return item;
        }

        fn grow(self: *Self) !void {
            const old = self.items.len;
            if (old >= max) return error.Full;
            const items = try alloc.alloc(T, if (old == 0) initial else @min(old * 2, max));
            var i: usize = 0;
            while (i < self.count) : (i += 1) items[i] = self.items[(self.head + i) % old];
            if (old > 0) alloc.free(self.items);
            self.items = items;
            self.head = 0;
        }

        pub fn deinit(self: *Self) void {
            if (self.items.len > 0) alloc.free(self.items);
            self.* = .{};
        }
    };
}
