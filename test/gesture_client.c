/* A Wayland client that logs the touchpad gestures and buttons it is sent, the
 * way Chrome and image viewers take pinch to zoom: zwp_pointer_gestures_v1
 * swipe, pinch and hold objects on its wl_pointer, over one grey xdg_toplevel.
 *
 * Usage: gesture_client <log_path>
 *
 * Appends one line per event to log_path:
 *   globals gestures VERSION      (0 when the compositor has no such global)
 *   commit W H                    a buffer went up
 *   enter                         the pointer entered the window
 *   button CODE STATE             a button (272 left, 273 right, 274 middle; 1 down, 0 up)
 *   swipe_begin FINGERS | swipe_update DX DY | swipe_end CANCELLED
 *   pinch_begin FINGERS | pinch_update DX DY SCALE ROTATION | pinch_end CANCELLED
 *   hold_begin FINGERS | hold_end CANCELLED
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"
#include "pointer-gestures-unstable-v1-client-protocol.h"

struct app {
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_seat *seat;
    struct zwp_pointer_gestures_v1 *gestures;
    uint32_t gestures_version;
    struct wl_pointer *pointer;
    struct wl_surface *surface;
    int width, height;
    bool configured;
    bool running;
    FILE *log;
};

static void logf_(struct app *a, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void logf_(struct app *a, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vfprintf(a->log, fmt, ap);
    va_end(ap);
    fputc('\n', a->log);
    fflush(a->log);
}

static void buffer_release(void *data, struct wl_buffer *buf) {
    (void)data;
    wl_buffer_destroy(buf);
}
static const struct wl_buffer_listener buf_listener = { .release = buffer_release };

static void draw(struct app *a) {
    if (!a->configured) return;
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;
    int fd = memfd_create("segel-gesture", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)size) < 0) return;
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) { close(fd); return; }
    for (size_t i = 0; i < size / 4; i++) px[i] = 0xff505050u;
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(a->shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buf, &buf_listener, NULL);
    wl_surface_attach(a->surface, buf, 0, 0);
    wl_surface_damage_buffer(a->surface, 0, 0, w, h);
    wl_surface_commit(a->surface);
    logf_(a, "commit %d %d", w, h);
}

/* wl_pointer: enter and buttons matter here. */
static void p_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)p; (void)serial; (void)x; (void)y;
    struct app *a = data;
    if (s == a->surface) logf_(a, "enter");
}
static void p_leave(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)data; (void)p; (void)serial; (void)s;
}
static void p_motion(void *data, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)data; (void)p; (void)t; (void)x; (void)y;
}
static void p_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t b, uint32_t st) {
    (void)p; (void)serial; (void)t;
    logf_(data, "button %u %u", b, st);
}
static void p_axis(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v) {
    (void)data; (void)p; (void)t; (void)axis; (void)v;
}
static void p_frame(void *data, struct wl_pointer *p) { (void)data; (void)p; }
static void p_axis_source(void *data, struct wl_pointer *p, uint32_t s) { (void)data; (void)p; (void)s; }
static void p_axis_stop(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis) {
    (void)data; (void)p; (void)t; (void)axis;
}
static void p_axis_discrete(void *data, struct wl_pointer *p, uint32_t axis, int32_t d) {
    (void)data; (void)p; (void)axis; (void)d;
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = p_enter, .leave = p_leave, .motion = p_motion, .button = p_button,
    .axis = p_axis, .frame = p_frame, .axis_source = p_axis_source,
    .axis_stop = p_axis_stop, .axis_discrete = p_axis_discrete,
};

static void swipe_begin(void *data, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t serial, uint32_t t,
                        struct wl_surface *s, uint32_t fingers) {
    (void)g; (void)serial; (void)t; (void)s;
    logf_(data, "swipe_begin %u", fingers);
}
static void swipe_update(void *data, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t t, wl_fixed_t dx, wl_fixed_t dy) {
    (void)g; (void)t;
    logf_(data, "swipe_update %.2f %.2f", wl_fixed_to_double(dx), wl_fixed_to_double(dy));
}
static void swipe_end(void *data, struct zwp_pointer_gesture_swipe_v1 *g, uint32_t serial, uint32_t t, int32_t cancelled) {
    (void)g; (void)serial; (void)t;
    logf_(data, "swipe_end %d", cancelled);
}
static const struct zwp_pointer_gesture_swipe_v1_listener swipe_listener = {
    .begin = swipe_begin, .update = swipe_update, .end = swipe_end,
};

static void pinch_begin(void *data, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t serial, uint32_t t,
                        struct wl_surface *s, uint32_t fingers) {
    (void)g; (void)serial; (void)t; (void)s;
    logf_(data, "pinch_begin %u", fingers);
}
static void pinch_update(void *data, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t t, wl_fixed_t dx, wl_fixed_t dy,
                         wl_fixed_t scale, wl_fixed_t rotation) {
    (void)g; (void)t;
    logf_(data, "pinch_update %.2f %.2f %.2f %.2f", wl_fixed_to_double(dx), wl_fixed_to_double(dy),
          wl_fixed_to_double(scale), wl_fixed_to_double(rotation));
}
static void pinch_end(void *data, struct zwp_pointer_gesture_pinch_v1 *g, uint32_t serial, uint32_t t, int32_t cancelled) {
    (void)g; (void)serial; (void)t;
    logf_(data, "pinch_end %d", cancelled);
}
static const struct zwp_pointer_gesture_pinch_v1_listener pinch_listener = {
    .begin = pinch_begin, .update = pinch_update, .end = pinch_end,
};

static void hold_begin(void *data, struct zwp_pointer_gesture_hold_v1 *g, uint32_t serial, uint32_t t,
                       struct wl_surface *s, uint32_t fingers) {
    (void)g; (void)serial; (void)t; (void)s;
    logf_(data, "hold_begin %u", fingers);
}
static void hold_end(void *data, struct zwp_pointer_gesture_hold_v1 *g, uint32_t serial, uint32_t t, int32_t cancelled) {
    (void)g; (void)serial; (void)t;
    logf_(data, "hold_end %d", cancelled);
}
static const struct zwp_pointer_gesture_hold_v1_listener hold_listener = {
    .begin = hold_begin, .end = hold_end,
};

static void seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    struct app *a = data;
    if (!(caps & WL_SEAT_CAPABILITY_POINTER) || a->pointer) return;
    a->pointer = wl_seat_get_pointer(seat);
    wl_pointer_add_listener(a->pointer, &pointer_listener, a);
    if (!a->gestures) return;
    zwp_pointer_gesture_swipe_v1_add_listener(
        zwp_pointer_gestures_v1_get_swipe_gesture(a->gestures, a->pointer), &swipe_listener, a);
    zwp_pointer_gesture_pinch_v1_add_listener(
        zwp_pointer_gestures_v1_get_pinch_gesture(a->gestures, a->pointer), &pinch_listener, a);
    if (a->gestures_version >= 3)
        zwp_pointer_gesture_hold_v1_add_listener(
            zwp_pointer_gestures_v1_get_hold_gesture(a->gestures, a->pointer), &hold_listener, a);
}
static void seat_name(void *data, struct wl_seat *seat, const char *name) {
    (void)data; (void)seat; (void)name;
}
static const struct wl_seat_listener seat_listener = { .capabilities = seat_caps, .name = seat_name };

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
    } else if (strcmp(iface, wl_seat_interface.name) == 0) {
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, ver < 5 ? ver : 5);
    } else if (strcmp(iface, zwp_pointer_gestures_v1_interface.name) == 0) {
        a->gestures_version = ver < 3 ? ver : 3;
        a->gestures = wl_registry_bind(reg, name, &zwp_pointer_gestures_v1_interface, a->gestures_version);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg; (void)name;
}
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: gesture_client <log_path>\n");
        return 2;
    }
    struct app a = { .running = true };
    a.log = fopen(argv[1], "a");
    if (!a.log) return 1;
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) { fprintf(stderr, "gesture_client: no display\n"); return 1; }
    struct wl_registry *reg = wl_display_get_registry(d);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(d);
    if (!a.compositor || !a.shm || !a.wm_base || !a.seat) {
        fprintf(stderr, "gesture_client: missing globals\n");
        return 1;
    }
    logf_(&a, "globals gestures %u", a.gestures ? a.gestures_version : 0);
    wl_seat_add_listener(a.seat, &seat_listener, &a);
    a.surface = wl_compositor_create_surface(a.compositor);
    struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(xs, &xdg_surface_listener, &a);
    struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(tl, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(tl, "dev.engstrand.Gesture");
    xdg_toplevel_set_title(tl, "gesture");
    wl_surface_commit(a.surface);
    while (a.running && wl_display_dispatch(d) != -1) {}
    wl_display_disconnect(d);
    return 0;
}
