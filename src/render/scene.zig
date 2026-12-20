//! Declarative scene state, atomic configure-serial barrier, damage-gated blur
//! tracking, direct-scanout eligibility, and frame-time telemetry.
//! 100% migrated to Malm (render/scene.malm + render/scene_state.malm).
const geo = @import("scene_malm.zig");
const st = @import("scene_state_malm.zig");

pub const Rect = geo.Rect;
pub const toPhysical = geo.to_physical;
pub const FRect = geo.FRect;
pub const Placement = geo.Placement;
pub const placeBuffer = geo.place_buffer;
pub const popupRect = geo.popup_rect;
pub const sourceUv = geo.source_uv;
pub const coverRect = geo.cover_rect;
pub const GlassParams = geo.GlassParams;
pub const GlassOverride = geo.GlassOverride;
pub const easeOut = geo.ease_out;
pub const lerpRect = geo.lerp_rect;
pub const BarrierEntry = geo.BarrierEntry;
pub const OwnDamage = geo.OwnDamage;
pub const PerfStats = geo.PerfStats;
pub const PlacedWindow = st.PlacedWindow;
pub const dropRect = st.drop_rect;
pub const dropProgress = st.drop_progress;
pub const drop_down = st.drop_down;
pub const drop_up = st.drop_up;
pub const Scene = st.Scene;
