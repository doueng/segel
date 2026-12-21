//! The easing hook render/ui_motion.malm's motion-apply calls (T693).
//! hotswap.initDefaults installs its ui-motion slot dispatch here, so the
//! ease of a .so swapped in by `malm swap --host segel --slot ui-motion`
//! drives the pills. Null (tests, tools) means the static ease. It imports
//! nothing, so malm swap stages it into the .so build as it is.
pub var ease: ?*const fn (kind: u8, t: f32) f32 = null;
