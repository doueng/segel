const std = @import("std");

// segel: a bespoke Wayland compositor for the M1 MacBook Air (Asahi Linux),
// written in Zig 0.17 with snabb embedded in-process so policy, layouts,
// tabs, Dusk-style UI overlays, launcher, notifications, and clipboard share
// one heap and one epoll loop.
//
//   zig build -p build --release      build/segel (ReleaseSafe, with core image)
//   zig build test                    Zig unit + invariant tests
//
// Dynamic glibc linkage is required for Mesa (asahi_dri.so) and wlroots-0.20.
// pie = false fixes the main executable's addresses so snabb's pre-booted
// core image (--dump-image) maps in ~1 ms without pointer fix-ups.
const Backend = enum {
    wlroots,
    native,
    /// Full segel (main.zig, snabb, natives, IPC, UI) over NativeCompositor
    /// (hal/native_adapter.zig): libc, sqlite (snabb's) and, with
    /// -Dnative_gpu, EGL + GLESv2 + gbm; no wlroots, wayland-server,
    /// libinput, xkbcommon, pixman, libdrm or wayland-scanner.
    native_full,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        // Native, so the host's glibc version is detected: Zig 0.17 links
        // with --no-allow-shlib-undefined, and Guix's libraries need its glibc.
        .default_target = .{ .cpu_model = .native },
    });
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });
    const backend = b.option(Backend, "backend", "Compositor backend: wlroots (default), native (standalone pure Zig+Malm, zero C libs) or native_full (full segel on the native stack)") orelse .wlroots;
    const home = b.graph.environ_map.get("HOME") orelse "/";
    const sqlite_dir = b.option([]const u8, "sqlite", "unpacked sqlite-autoconf source directory") orelse
        b.pathJoin(&.{ home, ".cache/snabb/src/sqlite-autoconf-3530400" });
    const strip = b.option(bool, "strip", "strip debug info before appending image (default false)");
    const with_image = b.option(bool, "image", "append pre-booted core image (default true)") orelse true;
    const cdeps = b.option([]const u8, "cdeps", "prebuilt libsnabbc.a (snabb's zig build cdeps)");
    const tracy = b.option(bool, "tracy", "Tracy zones (virke's trace module)") orelse false;
    const sim = b.option(bool, "sim", "Deterministic simulation hooks via virke.sim (default false)") orelse false;
    // -Dnative_gpu links segel-native against exactly libEGL, libGLESv2 and
    // libgbm (Mesa) for src/native/egl_gles.zig; without it the native binary
    // and both test suites stay libc-free and GPU calls fail with
    // error.NativeGpuDisabled.
    // native_full defaults to it on, since segel draws its windows with GLES2.
    const native_gpu = b.option(bool, "native_gpu", "native backends: link EGL + GLESv2 + GBM for GPU composition (default false; true for native_full)") orelse (backend == .native_full);
    const native_opts = b.addOptions();
    native_opts.addOption(bool, "native_gpu", native_gpu);
    // The test suites never link a GPU library.
    const test_native_opts = b.addOptions();
    test_native_opts.addOption(bool, "native_gpu", false);

    // sys, the posix wrappers, is virke's (github.com/doueng/virke), shared
    // with snabb, Tern and skal; build.zig.zon pins it.
    // -Dprofile keeps symbols and frame pointers (perf, samply); -Dtracy
    // turns on the Tracy zone and frame mark of each output's render
    // (virke's trace module). docs/zig-perf-tooling.html in ~/guix.
    const prof = @import("virke").profileOption(b);
    const virke = b.dependency("virke", .{ .target = target, .optimize = optimize, .tracy = tracy, .sim = sim });
    const virke_sgtg2 = b.dependency("virke_sgtg2", .{ .target = target, .optimize = optimize, .sim = sim });
    const virke_sim = b.dependency("virke", .{ .target = target, .optimize = optimize, .tracy = false, .sim = true });
    const sys = virke.module("sys");
    const native_sys = virke_sgtg2.module("sys");
    const trace = virke.module("trace");
    const sgtg2 = virke_sgtg2.module("sgtg2");

    // Standalone pure-Zig + Malm compositor binary (`segel-native`, zero C libs,
    // link_libc = false). Installed by default when `-Dbackend=native` or built
    // on demand via `zig build build-native`.
    const native_mod = b.createModule(.{
        .root_source_file = b.path("src/native_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = native_gpu,
        .strip = if (prof) |p| p.strip else strip,
        .omit_frame_pointer = if (prof) |p| p.omit_frame_pointer else null,
    });
    native_mod.addImport("sys", native_sys);
    native_mod.addImport("trace", trace);
    native_mod.addImport("sgtg2", sgtg2);
    native_mod.addOptions("native_options", native_opts);
    if (native_gpu) {
        for ([_][]const u8{ "EGL", "GLESv2", "gbm" }) |lib| native_mod.linkSystemLibrary(lib, .{});
    }
    const native_exe = b.addExecutable(.{
        .name = "segel-native",
        .root_module = native_mod,
        .linkage = if (native_gpu) .dynamic else .static,
    });
    const build_native_step = b.step("build-native", "Build standalone segel-native (pure Zig+Malm, zero C libraries)");
    const install_native = b.addInstallArtifact(native_exe, .{ .dest_dir = .{ .override = .prefix } });
    build_native_step.dependOn(&install_native.step);

    if (backend == .native) {
        b.getInstallStep().dependOn(&install_native.step);
    } else {
        const snabb_dep = b.dependency("snabb", .{
            .target = target,
            .release = optimize != .debug,
            .sqlite = sqlite_dir,
            // The same virke as segel's below, or sys exists twice.
            .tracy = tracy,
            .cdeps = cdeps,
        });
        const snabb = snabb_dep.module("snabb");

        const full_native = backend == .native_full;
        const backend_opts = b.addOptions();
        backend_opts.addOption(bool, "native_full", full_native);

        const mod = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .stack_protector = false,
            .strip = if (prof) |p| p.strip else strip,
            .omit_frame_pointer = if (prof) |p| p.omit_frame_pointer else null,
        });
        mod.addImport("trace", snabb.import_table.get("trace").?);
        mod.addImport("snabb", snabb);
        mod.addImport("sys", snabb.import_table.get("sys").?);
        // virke.facts' ring, which native_adapter.zig reports frame times into.
        mod.addImport("facts", snabb.import_table.get("facts").?);
        mod.addImport("sgtg2", sgtg2);
        mod.addOptions("backend_options", backend_opts);
        mod.addOptions("native_options", native_opts);

        if (full_native) {
            // GPU composition through src/native/egl_gles.zig; nothing else.
            if (native_gpu) {
                for ([_][]const u8{ "EGL", "GLESv2", "gbm" }) |lib| mod.linkSystemLibrary(lib, .{});
            }
        } else {
            // Generate server header for wlr-layer-shell-unstable-v1 (wlroots 0.20 ships
            // xdg-shell-enum.h and other staging enums itself, but still includes this header).
            const scan_layer = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
            scan_layer.addFileArg(b.path("protocols/wlr-layer-shell-unstable-v1.xml"));
            const layer_hdr = scan_layer.addOutputFileArg("wlr-layer-shell-unstable-v1-protocol.h");

            // And for wlr-output-power-management-unstable-v1 (DPMS, T399), which
            // wlroots' wlr_output_power_management_v1.h includes the same way.
            const scan_power = b.addSystemCommand(&.{ "wayland-scanner", "server-header" });
            scan_power.addFileArg(b.path("protocols/wlr-output-power-management-unstable-v1.xml"));
            const power_hdr = scan_power.addOutputFileArg("wlr-output-power-management-unstable-v1-protocol.h");

            const gen_headers = b.addWriteFiles();
            _ = gen_headers.addCopyFile(layer_hdr, "wlr-layer-shell-unstable-v1-protocol.h");
            _ = gen_headers.addCopyFile(power_hdr, "wlr-output-power-management-unstable-v1-protocol.h");
            mod.addIncludePath(gen_headers.getDirectory());
            mod.addCMacro("WLR_USE_UNSTABLE", "1");

            // Zig 0.17 has no @cImport: src/c.h is translated here, with the
            // libraries' pkg-config include paths, into the module src/c.zig re-exports.
            const tc = b.addTranslateC(.{
                .root_source_file = b.path("src/c.h"),
                .target = target,
                .optimize = optimize,
            });
            tc.addIncludePath(gen_headers.getDirectory());
            for (system_libs) |lib| tc.linkSystemLibrary(lib, .{});
            mod.addImport("segel_c", tc.createModule());

            linkSystemLibs(mod);
        }
        // A non-native target gets no RUNPATH from the library paths (Guix's own
        // Zig is patched to add one; the release Zig 0.17 is not), so a package
        // build names them: -Drpath=dir:dir:...
        const rpath_opt = b.option([]const u8, "rpath", "Colon-separated RUNPATH directories");
        if (rpath_opt) |rpath| {
            var dirs = std.mem.tokenizeScalar(u8, rpath, ':');
            while (dirs.next()) |dir| {
                mod.addRPath(.{ .cwd_relative = dir });
                // native_full finds EGL, GLESv2 and gbm here: no pkg-config.
                if (full_native) mod.addLibraryPath(.{ .cwd_relative = dir });
            }
        }

        // The core id names everything compiled into segel's executable except its
        // own Clojure (src/clj), which segel reload can swap into a running segel:
        // two builds with one core id differ only there (segel --build-info). A
        // step that always runs hashes each tree's files by their relative paths,
        // so a checkout and its Guix store copy get the same id. The libraries'
        // directories (-Drpath, the inputs' store paths in a Guix build) count too.
        const core_id = b.addSystemCommand(&.{ "sh", "-c", core_id_sh, "_" });
        core_id.has_side_effects = true;
        const core_id_zig = core_id.addOutputFileArg("build_info.zig");
        core_id.addArgs(&.{
            rpath_opt orelse "",
            treeArg(b, b.root, "src protocols build.zig build.zig.zon"),
            treeArg(b, snabb_dep.builder.root, "runtime build.zig build.zig.zon"),
            treeArg(b, virke.builder.root, "src build.zig build.zig.zon"),
        });
        mod.addAnonymousImport("build_info", .{ .root_source_file = core_id_zig });

        const exe = b.addExecutable(.{
            .name = "segel",
            .root_module = mod,
        });
        // Fix executable load address so snabb's --dump-image native pointers
        // remain valid across launches while still dynamically linking Mesa/wlroots.
        exe.pie = false;

        if (with_image) {
            const dump = b.addRunArtifact(exe);
            dump.addArg("--dump-image");
            const img = dump.addOutputFileArg("segel.img");
            const join = b.addSystemCommand(&.{
                "sh",
                "-c",
                "cp \"$1\" \"$3\" && chmod u+w \"$3\" && truncate -s %65536 \"$3\" && cat \"$2\" >> \"$3\"",
                "_",
            });
            join.addArtifactArg(exe);
            join.addFileArg(img);
            const out = join.addOutputFileArg("segel");
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(out, .prefix, "segel").step);
        } else {
            b.getInstallStep().dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = .prefix } }).step);
        }
    }

    // Zig unit and invariant tests (pure modules: key router, scene, flexbox UI,
    // native Wayland/DRM/seatd/evdev/SGTG v2/hotswap — zero display server required).
    const tmod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = (backend != .native),
    });
    tmod.addImport("sys", if (backend == .native) native_sys else sys);
    tmod.addImport("trace", trace);
    tmod.addImport("sgtg2", sgtg2);
    tmod.addOptions("native_options", test_native_opts);
    const tests = b.addTest(.{ .root_module = tmod });
    const run_tests = b.addRunArtifact(tests);
    // The touchpad corpus test reads SEGEL_TOUCH_CORPUS, which the cache does not
    // hash: with it set, always run, so a cached skip never stands in for it.
    if (b.graph.environ_map.get("SEGEL_TOUCH_CORPUS") != null) run_tests.has_side_effects = true;
    const test_step = b.step("test", "Zig unit and invariant tests, and that segel reaches into no other project");
    test_step.dependOn(&run_tests.step);
    // deps/snabb and deps/virke until pinned packages are pushed.
    test_step.dependOn(@import("virke").guard(b, virke, &.{ "deps/snabb", "deps/virke" }));

    // Zero-libc native test suite (verifies pure Zig+Malm core without libc or C libs).
    const native_tmod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = false,
    });
    native_tmod.addImport("sys", native_sys);
    native_tmod.addImport("trace", trace);
    native_tmod.addImport("sgtg2", sgtg2);
    native_tmod.addOptions("native_options", test_native_opts);
    const native_tests = b.addTest(.{ .root_module = native_tmod });
    const run_native_tests = b.addRunArtifact(native_tests);
    const native_test_step = b.step("native-test", "Pure Zig+Malm unit and E2E tests with link_libc = false (zero C libraries)");
    native_test_step.dependOn(&run_native_tests.step);

    // Stage 2 DST harness: synthetic Wayland clients drive the real
    // NativeWaylandServer and Compositor; roder.malm's focus socket and
    // ipc.zig's OutBuf run over virke.sim's SimTransport.
    const sim_tmod = b.createModule(.{
        .root_source_file = b.path("src/sim_harness.zig"),
        .target = target,
        .optimize = optimize,
        // native_adapter's event queue and environment use libc, and the
        // harness drives that adapter itself, not a model of it.
        .link_libc = true,
    });
    sim_tmod.addImport("sys", virke_sim.module("sys"));
    sim_tmod.addImport("sim", virke_sim.module("sim"));
    sim_tmod.addImport("alloc", virke_sim.module("alloc"));
    sim_tmod.addImport("trace", virke_sim.module("trace"));
    sim_tmod.addImport("sgtg2", virke_sim.module("sgtg2"));
    sim_tmod.addImport("facts", virke_sim.module("facts"));
    sim_tmod.addOptions("native_options", test_native_opts);
    const sim_opts = b.addOptions();
    // guix's sim-hunter nightly sweeps fresh seeds: -Dsim-seed-base=<dated offset> -Dsim-seeds=N.
    sim_opts.addOption(u64, "seed_base", b.option(u64, "sim-seed-base", "Offset added to the compositor DST's seeds (default 0)") orelse 0);
    sim_opts.addOption(u32, "seeds", b.option(u32, "sim-seeds", "Seeds in the compositor DST (default 16, the gate's; a sweep stops after 3000 s)") orelse 16);
    sim_tmod.addOptions("sim_options", sim_opts);
    const sim_tests = b.addTest(.{ .root_module = sim_tmod });
    const run_sim_tests = b.addRunArtifact(sim_tests);
    const sim_test_step = b.step("sim-test", "Stage 2 deterministic simulation tests (real compositor DST, double-run digest)");
    sim_test_step.dependOn(&run_sim_tests.step);
    test_step.dependOn(&run_sim_tests.step);

    // zig build glsl-check: glslangValidator compiles every GLSL ES string the
    // Malm modules emit, so a shader that the driver would reject fails here
    // instead of at segel's first frame on the AGX. The strings come
    // from the modules themselves (comptime imports), so none can be missed.
    const glsl_step = b.step("glsl-check", "Compile every emitted GLSL ES shader offline with glslangValidator");
    const glsl_bin = b.option([]const u8, "glslang", "the glslangValidator command (default: on PATH)") orelse "glslangValidator";
    const glsl_files = b.addWriteFiles();
    inline for (glsl_modules) |gm| {
        inline for (comptime std.meta.declarations(gm[1])) |name| {
            const v = @field(gm[1], name);
            if (@TypeOf(v) == [:0]const u8) {
                const stage = comptime if (std.mem.endsWith(u8, name, "_vert")) "vert" else if (std.mem.endsWith(u8, name, "_frag")) "frag" else @compileError("GLSL string without a _vert or _frag suffix: " ++ name);
                const file = glsl_files.add(gm[0] ++ "/" ++ name ++ "." ++ stage, v);
                const run = b.addSystemCommand(&.{ glsl_bin, "--quiet" });
                run.addFileArg(file);
                run.setName("glslangValidator " ++ gm[0] ++ "." ++ name);
                run.expectExitCode(0);
                glsl_step.dependOn(&run.step);
            }
        }
    }

    // The benchmarks (bench/main.zig) on the scene's frame path as segel
    // ships it: zig build bench, perf, check-allocations and profile
    // (virke's benchSteps); bench/baseline.json is the gate's baseline.
    const bench_segel_mod = b.createModule(.{
        .root_source_file = b.path("src/bench_api.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .strip = false,
        .omit_frame_pointer = false,
    });
    bench_segel_mod.addImport("sgtg2", virke_sgtg2.module("sgtg2"));
    @import("virke").benchSteps(b, virke, .{
        .project = "segel",
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "segel", .module = bench_segel_mod }},
    });

    // The Malm modules (T503): malm emit-module compiles each .malm to the
    // Zig module beside it, which stays checked in so a build (Guix's too)
    // needs no malm. zig build malm regenerates them, with malm on PATH or
    // -Dmalm=path/to/malm; check.sh gate 1a fails when one is stale, and
    // gate 1b runs zig build malm-verify.
    const malm_bin = b.option([]const u8, "malm", "the malm command (default: malm on PATH)") orelse "malm";
    const proved_elide = b.option(bool, "proved-elide", "elide ReleaseSafe runtime checks inside unconditionally Z3-proved Malm functions") orelse false;
    const malm_step = b.step("malm", "Regenerate the Zig modules of segel's Malm sources");
    for (malm_modules) |m| {
        const gen = if (proved_elide)
            b.addSystemCommand(&.{ malm_bin, "emit-module", m[0], "-o", m[1], "--proved-elide" })
        else
            b.addSystemCommand(&.{ malm_bin, "emit-module", m[0], "-o", m[1] });
        gen.setCwd(b.path("."));
        gen.has_side_effects = true;
        malm_step.dependOn(&gen.step);
    }

    const malm_verify_step = b.step("malm-verify", "Run Z3 formal verification + verdict manifests across segel's verified Malm modules");
    for (verified_malm_modules) |src| {
        const v = b.addSystemCommand(&.{ malm_bin, "verify", src, "-I", "src", "--manifest" });
        v.setCwd(b.path("."));
        v.has_side_effects = true;
        malm_verify_step.dependOn(&v.step);
    }
}

/// The Malm modules that emit GLSL, checked by zig build glsl-check.
const glsl_modules = .{
    .{ "shaders", @import("src/render/shaders_malm.zig") },
    .{ "glass", @import("src/render/glass_malm.zig") },
};

/// Core pure/verified Malm modules gated by `zig build malm-verify` (0 counterexamples;
/// check.sh gate 1b runs it).
pub const verified_malm_modules = [_][]const u8{
    "src/input/touchpad.malm",
    "src/input/keymap.malm",
    "src/hal/presence.malm",
    "src/hal/roder.malm",
    "src/render/emoji.malm",
    "src/render/ttf_math.malm",
    "src/render/ui_motion.malm",
    "src/render/plane.malm",
    "src/render/sgtg2_core.malm",
    "src/render/audit_core.malm",
    "src/bridge/dbus_wire.malm",
    "src/bridge/ipc_core.malm",
    "src/native/wl_wire.malm",
    "src/native/sao_core.malm",
    "src/native/draw_list_math.malm",
    "src/render/clip.malm",
    "src/render/scene.malm",
    "src/render/glass.malm",
};

/// Each Malm source and the Zig module malm emit-module makes of it.
pub const malm_modules = [_][2][]const u8{
    .{ "src/render/clip.malm", "src/render/clip_malm.zig" },
    .{ "src/input/touchpad.malm", "src/input/touchpad_malm.zig" },
    .{ "src/input/gesture.malm", "src/input/gesture_malm.zig" },
    .{ "src/input/keymap.malm", "src/input/keymap_malm.zig" },
    .{ "src/hal/presence.malm", "src/hal/presence_malm.zig" },
    .{ "src/ring.malm", "src/ring_malm.zig" },
    .{ "src/render/ui_motion.malm", "src/render/ui_motion_malm.zig" },
    .{ "src/render/scene.malm", "src/render/scene_malm.zig" },
    .{ "src/limits.malm", "src/limits.zig" },
    .{ "src/input/router.malm", "src/input/router_malm.zig" },
    .{ "src/render/plane.malm", "src/render/plane_malm.zig" },
    .{ "src/render/ui.malm", "src/render/ui_malm.zig" },
    .{ "src/render/scene_state.malm", "src/render/scene_state_malm.zig" },
    .{ "src/render/shaders.malm", "src/render/shaders_malm.zig" },
    .{ "src/render/emoji.malm", "src/render/emoji_malm.zig" },
    .{ "src/render/ttf_math.malm", "src/render/ttf_math_malm.zig" },
    .{ "src/render/glass.malm", "src/render/glass_malm.zig" },
    .{ "src/render/sgtg2_core.malm", "src/render/sgtg2_core_malm.zig" },
    .{ "src/render/audit_core.malm", "src/render/audit_core_malm.zig" },
    .{ "src/bridge/codecs.malm", "src/bridge/codecs_malm.zig" },
    .{ "src/bridge/dbus_wire.malm", "src/bridge/dbus_wire_malm.zig" },
    .{ "src/bridge/ipc_core.malm", "src/bridge/ipc_core_malm.zig" },
    .{ "src/hal/roder.malm", "src/hal/roder_malm.zig" },
    .{ "src/hal/wl_hooks.malm", "src/hal/wl_hooks_malm.zig" },
    .{ "src/native/wl_wire.malm", "src/native/wl_wire_malm.zig" },
    .{ "src/native/sao_core.malm", "src/native/sao_core_malm.zig" },
    .{ "src/native/draw_list_math.malm", "src/native/draw_list_math_malm.zig" },
};

const system_libs = [_][]const u8{
    "wlroots-0.20",
    "wayland-server",
    "libinput",
    "xkbcommon",
    "pixman-1",
    "glesv2",
    "egl",
};

/// DIR:PATHS for core_id_sh.
fn treeArg(b: *std.Build, root: std.Build.Cache.Path, paths: []const u8) []const u8 {
    return b.fmt("{s}:{s}", .{ root.toString(b.allocator) catch @panic("OOM"), paths });
}

/// $1 the output .zig, $2 the library directories, then DIR:PATHS per
/// tree: SHA-256 over $2 and the sorted relative paths and contents of the
/// files under each DIR's PATHS (but not src/clj or build caches), its first
/// 16 hex digits as core_id.
const core_id_sh =
    \\out=$1; libs=$2; shift 2
    \\id=$({ printf '%s\n' "$libs"; for t in "$@"; do
    \\  d=${t%%:*}; (cd "${d:-.}" && find ${t#*:} -type f ! -path 'src/clj/*' ! -path '*/.zig-cache/*' ! -path '*/zig-out/*' 2>/dev/null |
    \\     LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$f"; sha256sum < "$f"; done)
    \\done; } | sha256sum | cut -c1-16)
    \\printf 'pub const core_id = "%s";\n' "$id" > "$out"
;

fn linkSystemLibs(mod: *std.Build.Module) void {
    for (system_libs) |lib| {
        mod.linkSystemLibrary(lib, .{});
    }
}
