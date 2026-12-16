//! Direct non-blocking client for roder (/run/roder.sock).
//! Migrated to Malm (src/hal/roder.malm -> roder_malm.zig).
const m = @import("roder_malm.zig");

pub const RoderClient = m.RoderClient;

pub fn pathSlice(self: *const RoderClient) []const u8 {
    return self.sock_path_buf[0..self.sock_path_len];
}
