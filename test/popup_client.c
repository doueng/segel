/* A Wayland client with a right-click menu, the way Chrome and GTK apps open
 * one: on a right-button press over its window it opens an xdg_popup at the
 * pointer and takes a popup grab with that press's serial. The menu is solid
 * red (0xffff0000) over a grey window, so a screenshot shows whether the
 * compositor drew it. A left press on the menu picks an item and closes it;
 * popup_done (the compositor dismissing it) closes it too.
 *
 * Usage: popup_client <log_path> [app_id]
 *
 * Appends one line per event to log_path:
 *   commit W H                  the window drew
 *   enter toplevel|popup        the pointer entered a surface
 *   leave toplevel|popup
 *   button CODE STATE SURFACE   a button (272 left, 273 right; 1 down, 0 up)
 *   axis SURFACE VALUE          a scroll step (vertical)
 *   kbd_enter toplevel|popup    keyboard focus
 *   popup_open X Y              the menu was asked for at window coords X,Y
 *   popup_configure X Y W H     where the compositor placed it (parent coords)
 *   popup_commit W H            the menu drew
 *   popup_frame                 the compositor sent the menu a frame callback
 *   popup_done                  the compositor dismissed the menu
 *   menu_activate               a left press on the menu
 *   popup_closed                the client destroyed the menu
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

#define MENU_W 200
#define MENU_H 120

struct app {
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_seat *seat;
    struct wl_pointer *pointer;
    struct wl_keyboard *keyboard;
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct wl_surface *popup_surface;
    struct xdg_surface *popup_xdg;
    struct xdg_popup *popup;
    struct wl_surface *pointer_focus;
    double px, py;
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

static const char *name_of(struct app *a, struct wl_surface *s) {
    if (s && s == a->surface) return "toplevel";
    if (s && s == a->popup_surface) return "popup";
    return "none";
}

static void buffer_release(void *data, struct wl_buffer *buf) {
    (void)data;
    wl_buffer_destroy(buf);
}
static const struct wl_buffer_listener buf_listener = { .release = buffer_release };

static bool fill(struct app *a, struct wl_surface *s, int w, int h, uint32_t argb) {
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;
    int fd = memfd_create("segel-popup", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)size) < 0) return false;
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) { close(fd); return false; }
    for (size_t i = 0; i < size / 4; i++) px[i] = argb;
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(a->shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buf, &buf_listener, NULL);
    wl_surface_attach(s, buf, 0, 0);
    wl_surface_damage_buffer(s, 0, 0, w, h);
    return true;
}

static void draw(struct app *a) {
    if (!a->configured) return;
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    if (!fill(a, a->surface, w, h, 0xff505050u)) return;
    wl_surface_commit(a->surface);
    logf_(a, "commit %d %d", w, h);
}

static void close_popup(struct app *a) {
    if (!a->popup) return;
    if (a->pointer_focus == a->popup_surface) a->pointer_focus = NULL;
    xdg_popup_destroy(a->popup);
    xdg_surface_destroy(a->popup_xdg);
    wl_surface_destroy(a->popup_surface);
    a->popup = NULL;
    a->popup_xdg = NULL;
    a->popup_surface = NULL;
    logf_(a, "popup_closed");
}

static void popup_frame_done(void *data, struct wl_callback *cb, uint32_t t) {
    (void)t;
    wl_callback_destroy(cb);
    logf_(data, "popup_frame");
}
static const struct wl_callback_listener popup_frame_listener = { .done = popup_frame_done };

static void popup_xdg_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    struct app *a = data;
    xdg_surface_ack_configure(xs, serial);
    if (!a->popup_surface) return;
    if (!fill(a, a->popup_surface, MENU_W, MENU_H, 0xffff0000u)) return;
    struct wl_callback *cb = wl_surface_frame(a->popup_surface);
    wl_callback_add_listener(cb, &popup_frame_listener, a);
    wl_surface_commit(a->popup_surface);
    logf_(a, "popup_commit %d %d", MENU_W, MENU_H);
}
static const struct xdg_surface_listener popup_xdg_listener = { .configure = popup_xdg_configure };

static void popup_configure(void *data, struct xdg_popup *p, int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)p;
    logf_(data, "popup_configure %d %d %d %d", x, y, w, h);
}
static void popup_done(void *data, struct xdg_popup *p) {
    (void)p;
    struct app *a = data;
    logf_(a, "popup_done");
    close_popup(a);
}
static void popup_repositioned(void *data, struct xdg_popup *p, uint32_t token) {
    (void)data; (void)p; (void)token;
}
static const struct xdg_popup_listener popup_listener = {
    .configure = popup_configure, .popup_done = popup_done, .repositioned = popup_repositioned,
};

static void open_popup(struct app *a, uint32_t serial) {
    if (a->popup) return;
    struct xdg_positioner *pos = xdg_wm_base_create_positioner(a->wm_base);
    xdg_positioner_set_size(pos, MENU_W, MENU_H);
    xdg_positioner_set_anchor_rect(pos, (int32_t)a->px, (int32_t)a->py, 1, 1);
    xdg_positioner_set_anchor(pos, XDG_POSITIONER_ANCHOR_TOP_LEFT);
    xdg_positioner_set_gravity(pos, XDG_POSITIONER_GRAVITY_BOTTOM_RIGHT);
    xdg_positioner_set_constraint_adjustment(pos,
        XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_X | XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_FLIP_Y |
        XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X | XDG_POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_Y);
    a->popup_surface = wl_compositor_create_surface(a->compositor);
    a->popup_xdg = xdg_wm_base_get_xdg_surface(a->wm_base, a->popup_surface);
    xdg_surface_add_listener(a->popup_xdg, &popup_xdg_listener, a);
    a->popup = xdg_surface_get_popup(a->popup_xdg, a->xdg_surface, pos);
    xdg_popup_add_listener(a->popup, &popup_listener, a);
    xdg_positioner_destroy(pos);
    xdg_popup_grab(a->popup, a->seat, serial);
    wl_surface_commit(a->popup_surface);
    logf_(a, "popup_open %d %d", (int)a->px, (int)a->py);
}

static void p_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)p; (void)serial;
    struct app *a = data;
    a->pointer_focus = s;
    a->px = wl_fixed_to_double(x);
    a->py = wl_fixed_to_double(y);
    logf_(a, "enter %s", name_of(a, s));
}
static void p_leave(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)p; (void)serial;
    struct app *a = data;
    if (a->pointer_focus == s) a->pointer_focus = NULL;
    logf_(a, "leave %s", name_of(a, s));
}
static void p_motion(void *data, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)p; (void)t;
    struct app *a = data;
    a->px = wl_fixed_to_double(x);
    a->py = wl_fixed_to_double(y);
}
static void p_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t b, uint32_t st) {
    (void)p; (void)t;
    struct app *a = data;
    logf_(a, "button %u %u %s", b, st, name_of(a, a->pointer_focus));
    if (st != WL_POINTER_BUTTON_STATE_PRESSED) return;
    if (b == 0x111 && a->pointer_focus == a->surface) open_popup(a, serial);
    else if (b == 0x110 && a->popup && a->pointer_focus == a->popup_surface) {
        logf_(a, "menu_activate");
        close_popup(a);
    }
}
static void p_axis(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v) {
    (void)p; (void)t;
    struct app *a = data;
    if (axis == WL_POINTER_AXIS_VERTICAL_SCROLL)
        logf_(a, "axis %s %.2f", name_of(a, a->pointer_focus), wl_fixed_to_double(v));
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

static void k_keymap(void *data, struct wl_keyboard *k, uint32_t fmt, int32_t fd, uint32_t size) {
    (void)data; (void)k; (void)fmt; (void)size;
    close(fd);
}
static void k_enter(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s, struct wl_array *keys) {
    (void)k; (void)serial; (void)keys;
    struct app *a = data;
    logf_(a, "kbd_enter %s", name_of(a, s));
}
static void k_leave(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s) {
    (void)data; (void)k; (void)serial; (void)s;
}
static void k_key(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t t, uint32_t key, uint32_t st) {
    (void)data; (void)k; (void)serial; (void)t; (void)key; (void)st;
}
static void k_mods(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t d, uint32_t la, uint32_t lo, uint32_t g) {
    (void)data; (void)k; (void)serial; (void)d; (void)la; (void)lo; (void)g;
}
static void k_repeat(void *data, struct wl_keyboard *k, int32_t rate, int32_t delay) {
    (void)data; (void)k; (void)rate; (void)delay;
}
static const struct wl_keyboard_listener keyboard_listener = {
    .keymap = k_keymap, .enter = k_enter, .leave = k_leave, .key = k_key,
    .modifiers = k_mods, .repeat_info = k_repeat,
};

static void seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    struct app *a = data;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !a->pointer) {
        a->pointer = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(a->pointer, &pointer_listener, a);
    }
    if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !a->keyboard) {
        a->keyboard = wl_seat_get_keyboard(seat);
        wl_keyboard_add_listener(a->keyboard, &keyboard_listener, a);
    }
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
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, ver < 3 ? ver : 3);
        xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
    } else if (strcmp(iface, wl_seat_interface.name) == 0) {
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, ver < 5 ? ver : 5);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg; (void)name;
}
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: popup_client <log_path> [app_id]\n");
        return 2;
    }
    struct app a = { .running = true };
    a.log = fopen(argv[1], "a");
    if (!a.log) return 1;
    struct wl_display *d = wl_display_connect(NULL);
    if (!d) { fprintf(stderr, "popup_client: no display\n"); return 1; }
    struct wl_registry *reg = wl_display_get_registry(d);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(d);
    if (!a.compositor || !a.shm || !a.wm_base || !a.seat) {
        fprintf(stderr, "popup_client: missing globals\n");
        return 1;
    }
    wl_seat_add_listener(a.seat, &seat_listener, &a);
    a.surface = wl_compositor_create_surface(a.compositor);
    a.xdg_surface = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(a.xdg_surface, &xdg_surface_listener, &a);
    struct xdg_toplevel *tl = xdg_surface_get_toplevel(a.xdg_surface);
    xdg_toplevel_add_listener(tl, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(tl, argc > 2 ? argv[2] : "dev.engstrand.Popup");
    xdg_toplevel_set_title(tl, argc > 2 ? argv[2] : "popup");
    wl_surface_commit(a.surface);
    while (a.running && wl_display_dispatch(d) != -1) {}
    wl_display_disconnect(d);
    return 0;
}
