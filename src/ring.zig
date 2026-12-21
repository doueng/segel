//! A FIFO ring that grows on the heap, doubling from `initial` up to `max`
//! items. A push past `max`, or one the allocator has no memory for, is
//! refused and counted in `dropped`, never lost unseen. Used for the
//! compositor's event queue, which the Wayland server fills and the Clojure
//! main fiber drains.
//!
//! The ring is Malm (ring.malm, T511): zig build malm regenerates
//! ring_malm.zig from it, and check.sh fails when the two disagree.
//! Ring(T, initial, max){} is an empty ring; push(item, alloc) and
//! deinit(alloc) take the allocator, pop() does not.
const m = @import("ring_malm.zig");

pub const Ring = m.Ring;
