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
