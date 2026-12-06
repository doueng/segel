/* A test-pattern Wayland client that draws as Chrome and GTK do at a fractional
 * scale: it takes wp_fractional_scale_v1's preferred scale, draws its buffer at
 * logical size x scale, and maps it back to the logical size with wp_viewporter.
 *
 * Usage: pattern_client <log_path> [stripes]
 *
 * With stripes it draws as Chrome does: the buffer is ceil(logical x scale),
 * one pixel larger than the window when that is fractional, and
 * wp_viewport.set_source names the round(logical x scale) part to show. The top
 * half is 1-px black and white columns, the bottom half 1-px rows, so a
 * compositor that squeezes the whole buffer into the window turns them grey.
 *
 * Draws a grey buffer with a white disc in its centre, radius a quarter of the
 * buffer's shorter side, so a screenshot shows whether the compositor kept the
 * disc round and at one buffer pixel per output pixel. Appends to log_path, after
 * each commit: commit W H PW PH SCALE120 RADIUS (logical size, buffer size,
 * preferred scale in 120ths, disc radius in buffer pixels).
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"
#include "viewporter-client-protocol.h"
#include "fractional-scale-v1-client-protocol.h"

struct app {
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wp_viewporter *viewporter;
    struct wp_fractional_scale_manager_v1 *fs_mgr;
    struct wl_surface *surface;
    struct wp_viewport *viewport;
    int width, height;
    uint32_t scale120;
    bool configured;
    bool running;
    bool stripes;
    FILE *log;
};

static void buffer_release(void *data, struct wl_buffer *buf) {
    (void)data;
    wl_buffer_destroy(buf);
}
static const struct wl_buffer_listener buf_listener = { .release = buffer_release };

static void draw(struct app *a) {
    if (!a->configured) return;
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    uint32_t s120 = a->scale120 ? a->scale120 : 120;
    /* The protocol's rounding: buffer = round(logical * scale). */
    int pw = (int)((w * s120 + 60) / 120);
    int ph = (int)((h * s120 + 60) / 120);
    int sw = pw, sh = ph;
    if (a->stripes) {
        pw = (int)((w * s120 + 119) / 120);
        ph = (int)((h * s120 + 119) / 120);
    }
    int stride = pw * 4;
    size_t size = (size_t)stride * (size_t)ph;
    int fd = memfd_create("segel-pattern", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)size) < 0) return;
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) { close(fd); return; }
    double cx = pw / 2.0, cy = ph / 2.0;
    int r = (pw < ph ? pw : ph) / 4;
    for (int y = 0; y < ph; y++) {
        for (int x = 0; x < pw; x++) {
            double dx = x + 0.5 - cx, dy = y + 0.5 - cy;
            if (a->stripes)
                px[y * pw + x] = ((y < ph / 2 ? x : y) & 1) ? 0xffffffffu : 0xff000000u;
            else
                px[y * pw + x] = (dx * dx + dy * dy <= (double)r * r) ? 0xffffffffu : 0xff404040u;
        }
    }
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(a->shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, pw, ph, stride, WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buf, &buf_listener, NULL);
    wl_surface_attach(a->surface, buf, 0, 0);
    if (a->viewport) {
        wp_viewport_set_destination(a->viewport, w, h);
        if (a->stripes)
            wp_viewport_set_source(a->viewport, 0, 0, wl_fixed_from_int(sw), wl_fixed_from_int(sh));
    }
    wl_surface_damage_buffer(a->surface, 0, 0, pw, ph);
    wl_surface_commit(a->surface);
    fprintf(a->log, "commit %d %d %d %d %u %d\n", w, h, pw, ph, s120, r);
    fflush(a->log);
}

static void preferred_scale(void *data, struct wp_fractional_scale_v1 *fs, uint32_t scale) {
    (void)fs;
    struct app *a = data;
    if (scale == a->scale120) return;
    a->scale120 = scale;
    draw(a);
}
static const struct wp_fractional_scale_v1_listener fs_listener = { .preferred_scale = preferred_scale };

static void wm_base_ping(void *data, struct xdg_wm_base *base, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(base, serial);
}
static const struct xdg_wm_base_listener wm_base_listener = { .ping = wm_base_ping };

static void xdg_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    struct app *a = data;
    xdg_surface_ack_configure(xs, serial);
    a->configured = true;
    draw(a);
}
static const struct xdg_surface_listener xdg_surface_listener = { .configure = xdg_surface_configure };

static void toplevel_configure(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h, struct wl_array *states) {
    (void)tl; (void)states;
    struct app *a = data;
    if (w > 0 && h > 0) { a->width = w; a->height = h; }
}
static void toplevel_close(void *data, struct xdg_toplevel *tl) {
    (void)tl;
    ((struct app *)data)->running = false;
}
static void toplevel_bounds(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h) {
    (void)data; (void)tl; (void)w; (void)h;
}
static void toplevel_caps(void *data, struct xdg_toplevel *tl, struct wl_array *caps) {
    (void)data; (void)tl; (void)caps;
}
static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure, .close = toplevel_close,
    .configure_bounds = toplevel_bounds, .wm_capabilities = toplevel_caps,
};

static void reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    struct app *a = data;
    if (strcmp(iface, wl_compositor_interface.name) == 0) {
        a->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    } else if (strcmp(iface, wl_shm_interface.name) == 0) {
        a->shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    } else if (strcmp(iface, xdg_wm_base_interface.name) == 0) {
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
    } else if (strcmp(iface, wp_viewporter_interface.name) == 0) {
        a->viewporter = wl_registry_bind(reg, name, &wp_viewporter_interface, 1);
    } else if (strcmp(iface, wp_fractional_scale_manager_v1_interface.name) == 0) {
        a->fs_mgr = wl_registry_bind(reg, name, &wp_fractional_scale_manager_v1_interface, 1);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg; (void)name;
}
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: pattern_client <log_path>\n");
        return 2;
    }
    struct app a = { .running = true, .stripes = argc > 2 && strcmp(argv[2], "stripes") == 0 };
    a.log = fopen(argv[1], "a");
    if (!a.log) return 1;
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) { fprintf(stderr, "pattern_client: no display\n"); return 1; }
    struct wl_registry *reg = wl_display_get_registry(d);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(d);
    if (!a.compositor || !a.shm || !a.wm_base) { fprintf(stderr, "pattern_client: missing globals\n"); return 1; }
    fprintf(a.log, "globals viewporter %d fractional %d\n", a.viewporter != NULL, a.fs_mgr != NULL);
    fflush(a.log);
    a.surface = wl_compositor_create_surface(a.compositor);
    if (a.viewporter) a.viewport = wp_viewporter_get_viewport(a.viewporter, a.surface);
    if (a.fs_mgr) {
        struct wp_fractional_scale_v1 *fs = wp_fractional_scale_manager_v1_get_fractional_scale(a.fs_mgr, a.surface);
        wp_fractional_scale_v1_add_listener(fs, &fs_listener, &a);
    }
    struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(xs, &xdg_surface_listener, &a);
    struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(tl, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(tl, "dev.engstrand.Pattern");
    xdg_toplevel_set_title(tl, "pattern");
    wl_surface_commit(a.surface);
    while (a.running && wl_display_dispatch(d) != -1) {}
    wl_display_disconnect(d);
    return 0;
}
