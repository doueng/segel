//! Which drawn frames segel reports to virke.facts as :segel/frame-draw-us
//! and :segel/frame-miss? (j313-sched's bench.bb reads their p99 and misses).
//! Every frame that overran its refresh budget is reported, and otherwise one
//! frame a second, so a 60/120 Hz render loop never floods the ring. Pure, so
//! the tests drive it with a virtual clock; native_adapter.zig pushes the
//! samples it returns into segel's SPSC ring.
const std = @import("std");

pub const sample_period_us: i64 = 1_000_000;

pub const Sample = struct { draw_us: u32, miss: bool };

/// The refresh period in microseconds for a mode of VREFRESH Hz; 60 Hz when unknown.
pub fn budgetUs(vrefresh: u32) u32 {
    return 1_000_000 / (if (vrefresh > 0) vrefresh else 60);
}

pub const FrameSampler = struct {
    last_us: i64 = 0,
    reported_any: bool = false,

    /// The sample to report for a frame drawn in DRAW_US that finished at NOW_US, if any.
    pub fn observe(self: *FrameSampler, now_us: i64, draw_us: u32, budget_us: u32) ?Sample {
        const miss = draw_us > budget_us;
        const due = !self.reported_any or now_us - self.last_us >= sample_period_us;
        if (!miss and !due) return null;
        self.last_us = now_us;
        self.reported_any = true;
        return .{ .draw_us = draw_us, .miss = miss };
    }
};

/// Damage-to-present latency (perf :lat-p50-us, :lat-p99-us): from the step
/// that first saw damage since the last commit to the flip that showed it.
/// Damage that waits for a busy flip joins the next commit and keeps its
/// earliest time; a commit with no damage behind it is not timed.
pub const PresentClock = struct {
    pending_ns: ?u64 = null,
    inflight_ns: ?u64 = null,

    pub fn damaged(self: *PresentClock, now_ns: u64) void {
        if (self.pending_ns == null) self.pending_ns = now_ns;
    }

    pub fn committed(self: *PresentClock) void {
        self.inflight_ns = self.pending_ns;
        self.pending_ns = null;
    }

    /// The latency in us of the frame shown at NOW_NS, once per commit.
    pub fn presented(self: *PresentClock, now_ns: u64) ?u32 {
        const t = self.inflight_ns orelse return null;
        self.inflight_ns = null;
        return @intCast(@min((now_ns -| t) / 1000, std.math.maxInt(u32)));
    }
};
