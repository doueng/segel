//! The hand-written limits.zig that limits.malm replaced (T503), kept as
//! the oracle of tests.zig's differential test. Not imported by segel.
//!
//! Hard bounds for every runtime table, queue, and render batch in segel.
//! Follows TigerStyle (snabb/docs/style.md): every static structure has a
//! named capacity chosen once, asserted at write and read sites, never
//! resized silently on the hot frame path.

/// Maximum simultaneously tracked Wayland toplevel windows. A toplevel past
/// this gets a no_memory error rather than a configure that never comes.
pub const windows_max: usize = 1024;

/// Maximum xdg_popups (menus, dropdowns, tooltips) tracked at once, across all
/// windows, and drawn per frame. One past this is dismissed at once (popup_done)
/// rather than left unconfigured holding a grab.
pub const popups_max: usize = 64;

/// Maximum wl_subsurfaces tracked at once, across all windows, popups and
/// layer surfaces (Chrome's bubbles: the bookmark star's, site info, the
/// profile menu, the omnibox dropdown). Tracking is what damages the frame
/// when one commits; one past this still draws, but its own commits add no
/// damage.
pub const subsurfaces_max: usize = 128;

/// Maximum subsurfaces drawn per window per frame, below and above it.
pub const subsurfaces_draw_max: usize = 32;

/// Maximum layer-shell surfaces (e.g., slurp or third-party overlays).
pub const layers_max: usize = 32;

/// Maximum idle inhibitors (idle-inhibit-unstable-v1): one per playing video.
pub const idle_inhibitors_max: usize = 32;

/// Maximum workspaces (1..10, matching bindings.edn).
pub const workspaces_max: usize = 10;

/// Maximum outputs (built-in eDP-1 + optional USB-C DP alt-mode displays).
pub const outputs_max: usize = 4;

/// Maximum rectangles submitted by a single declarative layout commit.
pub const layout_rects_max: usize = 256;

/// Maximum pending configure-serial barriers waiting for atomic frame flip.
pub const barrier_slots_max: usize = 32;

/// Longest a layout change waits for its clients to draw their new sizes
/// before it shows anyway (ms). Input, focus and overlays never wait on it.
/// Long enough for Ghostty and Chrome to redraw at a new size.
pub const barrier_timeout_ms: i64 = 80;

/// Longest a new window waits for Clojure to size its initial configure (ms)
/// before it gets a 0x0 one (the client picks its size) instead.
pub const initial_configure_ms: i64 = 100;

/// Maximum keybindings compiled into the flat Zig dispatch table.
pub const bindings_max: usize = 512;

/// Maximum simultaneously active hold-to-talk key slots.
pub const active_holds_max: usize = 8;

/// Maximum nodes in the Doom-style leader key prefix trie.
pub const leader_nodes_max: usize = 256;

/// Maximum depth of a leader key sequence (e.g., Alt+Space w h).
pub const leader_depth_max: usize = 8;

/// Maximum app-specific key routing rules (Chrome, Kaj, Ghostty, etc.).
pub const app_routes_max: usize = 64;

/// Maximum UI SDF quads (cards, pills, borders, shadows, progress bars) per frame.
pub const ui_quads_max: usize = 2048;

/// Maximum glyph instances batched into the single GPU text draw call per frame.
pub const ui_glyphs_max: usize = 16384;

/// Maximum UI declarative layout nodes per tree rebuild.
pub const ui_nodes_max: usize = 1024;

/// Glass windows whose own commits one frame tracks apart (Scene.own_damage);
/// past this they count as backdrop damage, which is only slower.
pub const own_damage_max: usize = 8;

/// Live glass blurs kept at once (render/glass.zig): one per floating glass
/// window, popup, layer surface or card on screen, least recently used out.
pub const glass_live_max: usize = 8;

/// Glyph atlas dimensions (R8 texture, 2048x2048 = 4 MB GPU memory).
pub const atlas_width: u32 = 2048;
pub const atlas_height: u32 = 2048;

/// Maximum cached glyph entries across font faces/sizes (mono + prose + italic + emoji).
pub const glyph_cache_max: usize = 8192;

/// SGTG v2 static bounds (shared-memory surfaces and GPU image texture pool).
pub const sgtg2_surfaces_max: usize = 64;
pub const sgtg2_images_max: usize = 256;
pub const sgtg2_image_bytes_max: usize = 320 * 1024 * 1024;

/// Maximum simultaneous IPC control socket clients (segel ctl / event streams).
pub const ipc_clients_max: usize = 32;

/// Listen backlog: connections wait here while every client slot is busy.
pub const ipc_listen_backlog: u31 = 64;

/// A full client table evicts its longest-idle client (no request in flight,
/// nothing to write, not subscribed) once that client has been idle this long.
pub const ipc_evict_idle_ms: i64 = 100;

/// Unwritten reply bytes per client. Past this the reader is not reading,
/// and its connection is closed rather than sent part of a reply.
pub const ipc_reply_out_bytes_max: usize = 64 * 1024 * 1024;

/// Stop reading a client's requests while this much of its replies is unwritten.
pub const ipc_read_pause_bytes: usize = 1024 * 1024;

/// Unwritten event bytes per subscriber; past this its events are dropped
/// and counted, then reported as `{:event :overflow :dropped N}`.
pub const ipc_subscriber_out_bytes_max: usize = 256 * 1024;

/// An output buffer larger than this is freed once written.
pub const ipc_out_keep_bytes: usize = 64 * 1024;

/// IPC requests allowed in the event queue at once; more wait in their
/// client's buffer (backpressure) so input and window events keep room.
pub const ipc_events_max: usize = 128;

/// Event queue: starts at `event_queue_initial` and doubles up to
/// `event_queue_max`; an event past that is dropped and counted in perf.
pub const event_queue_initial: usize = 256;
pub const event_queue_max: usize = 16384;

/// Events handed to Clojure per step; the rest wait for the next step.
pub const step_events_max: usize = 256;

/// Maximum clipboard text snapshot stored in memory per selection event (1 MB).
pub const clipboard_bytes_max: usize = 1024 * 1024;

/// Default M1 MacBook Air (J313) display geometry & exact rational scale (8/5).
pub const m1_phys_width: i32 = 2560;
pub const m1_phys_height: i32 = 1600;
pub const m1_scale: f32 = 1.6;
pub const m1_scale_num: u32 = 8;
pub const m1_scale_den: u32 = 5;
pub const m1_logical_width: i32 = 1600;
pub const m1_logical_height: i32 = 1000;

/// Annotations a co-pilot may show at once (render/annotations.zig).
pub const annotations_max: usize = 64;

/// A label is a short hint inside a mark's fixed buffer, so setting marks
/// never allocates; longer text is refused rather than cut mid-character.
pub const annotation_label_bytes_max: usize = 128;

/// Cursor inactivity auto-hide timeout (ms), matching hyprland.lua.
pub const cursor_hide_ms: i64 = 2000;

/// Number of recent frame timings retained in the ring buffer for `(segel/perf)`.
pub const perf_ring_max: usize = 256;
