/* Wayland pointer + scroll + cursor-visibility probe client for segel E2E tests.
 *
 * Binds wl_seat v9 (wl_pointer v9 + wl_keyboard), zwp_pointer_gestures_v1 v3,
 * and wp_cursor_shape_manager_v1 v1 over a solid-color xdg_toplevel.
 *
 * Usage: pointer_probe <log_path> [title] [rrggbb]
 *
 * Logs one line per event to <log_path>:
 *   globals seat V gestures V cursor_shape V
 *   commit W H
 *   enter SERIAL X Y | leave SERIAL
 *   motion T X Y | button T CODE STATE | key T CODE STATE
 *   axis_source SRC | axis_relative_direction AXIS DIR
 *   axis_value120 AXIS V120 | axis_discrete AXIS DISC
 *   axis T AXIS VAL | axis_stop T AXIS | frame
 *   hold_begin FINGERS | hold_end CANCELLED
 *   swipe_begin FINGERS | swipe_update DX DY | swipe_end CANCELLED
 *   pinch_begin FINGERS | pinch_update DX DY SCALE ROT | pinch_end CANCELLED
 *   cmd ...
 *
 * Accepts line commands on stdin (polled alongside Wayland fd):
 *   cursor hide
 *   cursor shape <shape_enum>
 *   cursor surface <rrggbb> <w> <h> <hx> <hy>
 *   quit
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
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
#include "cursor-shape-v1-client-protocol.h"

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_seat *seat;
    uint32_t seat_version;
    struct zwp_pointer_gestures_v1 *gestures;
    uint32_t gestures_version;
    struct wp_cursor_shape_manager_v1 *cursor_shape_mgr;
    uint32_t cursor_shape_version;
    struct wp_cursor_shape_device_v1 *cursor_shape_dev;
    struct wl_pointer *pointer;
    struct wl_keyboard *keyboard;
    struct wl_surface *surface;
    struct wl_surface *cursor_surface;
    uint32_t last_enter_serial;
    uint32_t rgb;
    const char *title;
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

static struct wl_buffer *make_solid_buf(struct wl_shm *shm, int w, int h, uint32_t argb, uint32_t fmt) {
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;
    int fd = memfd_create("segel-probe", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)size) < 0) {
        if (fd >= 0) close(fd);
        return NULL;
    }
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) {
        close(fd);
        return NULL;
    }
    for (size_t i = 0; i < size / 4; i++) px[i] = argb;
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, fmt);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buf, &buf_listener, NULL);
    return buf;
}

static void draw(struct app *a) {
    if (!a->configured) return;
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    struct wl_buffer *buf = make_solid_buf(a->shm, w, h, 0xff000000u | a->rgb, WL_SHM_FORMAT_XRGB8888);
    if (!buf) return;
    wl_surface_attach(a->surface, buf, 0, 0);
    wl_surface_damage_buffer(a->surface, 0, 0, w, h);
    wl_surface_commit(a->surface);
    logf_(a, "commit %d %d", w, h);
}

static void p_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)p;
    struct app *a = data;
    a->last_enter_serial = serial;
    if (s == a->surface) logf_(a, "enter %u %.2f %.2f", serial, wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void p_leave(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)p;
    struct app *a = data;
    if (s == a->surface) logf_(a, "leave %u", serial);
}
static void p_motion(void *data, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)p;
    logf_(data, "motion %u %.2f %.2f", t, wl_fixed_to_double(x), wl_fixed_to_double(y));
}
static void p_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t b, uint32_t st) {
    (void)p; (void)serial;
    logf_(data, "button %u %u %u", t, b, st);
}
static void p_axis(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v) {
    (void)p;
    logf_(data, "axis %u %u %.3f", t, axis, wl_fixed_to_double(v));
}
static void p_frame(void *data, struct wl_pointer *p) {
    (void)p;
    logf_(data, "frame");
}
static void p_axis_source(void *data, struct wl_pointer *p, uint32_t s) {
    (void)p;
    logf_(data, "axis_source %u", s);
}
static void p_axis_stop(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis) {
    (void)p;
    logf_(data, "axis_stop %u %u", t, axis);
}
static void p_axis_discrete(void *data, struct wl_pointer *p, uint32_t axis, int32_t d) {
    (void)p;
    logf_(data, "axis_discrete %u %d", axis, d);
}
static void p_axis_value120(void *data, struct wl_pointer *p, uint32_t axis, int32_t v120) {
    (void)p;
    logf_(data, "axis_value120 %u %d", axis, v120);
}
static void p_axis_relative_direction(void *data, struct wl_pointer *p, uint32_t axis, uint32_t dir) {
    (void)p;
    logf_(data, "axis_relative_direction %u %u", axis, dir);
}
static const struct wl_pointer_listener pointer_listener = {
    .enter = p_enter,
    .leave = p_leave,
    .motion = p_motion,
    .button = p_button,
    .axis = p_axis,
    .frame = p_frame,
    .axis_source = p_axis_source,
    .axis_stop = p_axis_stop,
    .axis_discrete = p_axis_discrete,
    .axis_value120 = p_axis_value120,
    .axis_relative_direction = p_axis_relative_direction,
};

static void k_keymap(void *data, struct wl_keyboard *k, uint32_t fmt, int32_t fd, uint32_t size) {
    (void)data; (void)k; (void)fmt; (void)size;
    if (fd >= 0) close(fd);
}
static void k_enter(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s, struct wl_array *keys) {
    (void)data; (void)k; (void)serial; (void)s; (void)keys;
}
static void k_leave(void *data, struct wl_keyboard *k, uint32_t serial, struct wl_surface *s) {
    (void)data; (void)k; (void)serial; (void)s;
}
static void k_key(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t t, uint32_t key, uint32_t state) {
    (void)k; (void)serial;
    logf_(data, "key %u %u %u", t, key, state);
}
static void k_mods(void *data, struct wl_keyboard *k, uint32_t serial, uint32_t dep, uint32_t lat, uint32_t lck, uint32_t grp) {
    (void)data; (void)k; (void)serial; (void)dep; (void)lat; (void)lck; (void)grp;
}
static void k_repeat(void *data, struct wl_keyboard *k, int32_t rate, int32_t delay) {
    (void)data; (void)k; (void)rate; (void)delay;
}
static const struct wl_keyboard_listener keyboard_listener = {
    .keymap = k_keymap, .enter = k_enter, .leave = k_leave,
    .key = k_key, .modifiers = k_mods, .repeat_info = k_repeat,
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
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !a->pointer) {
        a->pointer = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(a->pointer, &pointer_listener, a);
        if (a->gestures) {
            zwp_pointer_gesture_swipe_v1_add_listener(
                zwp_pointer_gestures_v1_get_swipe_gesture(a->gestures, a->pointer), &swipe_listener, a);
            zwp_pointer_gesture_pinch_v1_add_listener(
                zwp_pointer_gestures_v1_get_pinch_gesture(a->gestures, a->pointer), &pinch_listener, a);
            if (a->gestures_version >= 3)
                zwp_pointer_gesture_hold_v1_add_listener(
                    zwp_pointer_gestures_v1_get_hold_gesture(a->gestures, a->pointer), &hold_listener, a);
        }
        if (a->cursor_shape_mgr && !a->cursor_shape_dev) {
            a->cursor_shape_dev = wp_cursor_shape_manager_v1_get_pointer(a->cursor_shape_mgr, a->pointer);
        }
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
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
    } else if (strcmp(iface, wl_seat_interface.name) == 0) {
        uint32_t bind_v = ver < 9 ? ver : 9;
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, bind_v);
        a->seat_version = bind_v;
    } else if (strcmp(iface, zwp_pointer_gestures_v1_interface.name) == 0) {
        uint32_t bind_v = ver < 3 ? ver : 3;
        a->gestures = wl_registry_bind(reg, name, &zwp_pointer_gestures_v1_interface, bind_v);
        a->gestures_version = bind_v;
    } else if (strcmp(iface, wp_cursor_shape_manager_v1_interface.name) == 0) {
        a->cursor_shape_mgr = wl_registry_bind(reg, name, &wp_cursor_shape_manager_v1_interface, 1);
        a->cursor_shape_version = 1;
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) {
    (void)data; (void)reg; (void)name;
}
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

static void handle_cmd(struct app *a, const char *line) {
    if (strncmp(line, "quit", 4) == 0) {
        a->running = false;
        logf_(a, "cmd quit");
        return;
    }
    if (strncmp(line, "cursor hide", 11) == 0) {
        if (a->pointer) {
            wl_pointer_set_cursor(a->pointer, a->last_enter_serial, NULL, 0, 0);
            wl_display_flush(a->display);
            logf_(a, "cmd cursor_hide");
        }
        return;
    }
    unsigned int shape = 0;
    if (sscanf(line, "cursor shape %u", &shape) == 1) {
        if (a->cursor_shape_dev) {
            wp_cursor_shape_device_v1_set_shape(a->cursor_shape_dev, a->last_enter_serial, shape);
            wl_display_flush(a->display);
            logf_(a, "cmd cursor_shape %u", shape);
        }
        return;
    }
    unsigned int rgb = 0;
    int cw = 16, ch = 16, hx = 0, hy = 0;
    if (sscanf(line, "cursor surface %x %d %d %d %d", &rgb, &cw, &ch, &hx, &hy) >= 1) {
        if (a->pointer && a->compositor && a->shm) {
            if (!a->cursor_surface) a->cursor_surface = wl_compositor_create_surface(a->compositor);
            struct wl_buffer *cbuf = make_solid_buf(a->shm, cw, ch, 0xff000000u | (rgb & 0xffffffu), WL_SHM_FORMAT_ARGB8888);
            if (cbuf) {
                wl_surface_attach(a->cursor_surface, cbuf, 0, 0);
                wl_surface_damage_buffer(a->cursor_surface, 0, 0, cw, ch);
                wl_surface_commit(a->cursor_surface);
                wl_pointer_set_cursor(a->pointer, a->last_enter_serial, a->cursor_surface, hx, hy);
                wl_display_flush(a->display);
                logf_(a, "cmd cursor_surface %06x %d %d", rgb & 0xffffffu, cw, ch);
            }
        }
        return;
    }
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: pointer_probe <log_path> [title] [rrggbb]\n");
        return 2;
    }
    struct app a = { .width = 640, .height = 480, .running = true, .rgb = 0x89b4fau, .title = "pointer-probe" };
    if (argc >= 3 && argv[2][0]) a.title = argv[2];
    if (argc >= 4 && argv[3][0]) a.rgb = (uint32_t)strtoul(argv[3], NULL, 16) & 0xffffffu;

    a.log = fopen(argv[1], "w");
    if (!a.log) { perror("fopen"); return 1; }

    a.display = wl_display_connect(NULL);
    if (!a.display) { fprintf(stderr, "pointer_probe: wl_display_connect failed\n"); return 1; }

    struct wl_registry *reg = wl_display_get_registry(a.display);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(a.display);
    logf_(&a, "globals seat %u gestures %u cursor_shape %u", a.seat_version, a.gestures_version, a.cursor_shape_version);

    if (a.seat) wl_seat_add_listener(a.seat, &seat_listener, &a);
    wl_display_roundtrip(a.display);

    if (!a.compositor || !a.shm || !a.wm_base) {
        fprintf(stderr, "pointer_probe: missing core globals\n");
        return 1;
    }

    a.surface = wl_compositor_create_surface(a.compositor);
    struct xdg_surface *xs = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(xs, &xdg_surface_listener, &a);
    struct xdg_toplevel *tl = xdg_surface_get_toplevel(xs);
    xdg_toplevel_add_listener(tl, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(tl, "dev.engstrand.PointerProbe");
    xdg_toplevel_set_title(tl, a.title);
    wl_surface_commit(a.surface);
    wl_display_flush(a.display);

    int wl_fd = wl_display_get_fd(a.display);
    int in_flags = fcntl(STDIN_FILENO, F_GETFL, 0);
    if (in_flags >= 0) fcntl(STDIN_FILENO, F_SETFL, in_flags | O_NONBLOCK);
    bool stdin_open = true;
    char inbuf[1024];
    size_t inlen = 0;

    while (a.running) {
        while (wl_display_prepare_read(a.display) != 0) {
            if (wl_display_dispatch_pending(a.display) < 0) { a.running = false; break; }
        }
        if (!a.running) break;
        wl_display_flush(a.display);

        struct pollfd fds[2];
        fds[0].fd = wl_fd;
        fds[0].events = POLLIN;
        nfds_t nfds = 1;
        if (stdin_open) {
            fds[1].fd = STDIN_FILENO;
            fds[1].events = POLLIN;
            nfds = 2;
        }
        int prc = poll(fds, nfds, 100);
        if (prc < 0) {
            wl_display_cancel_read(a.display);
            if (errno == EINTR) continue;
            break;
        }
        if (fds[0].revents & POLLIN) {
            if (wl_display_read_events(a.display) < 0) { a.running = false; break; }
            if (wl_display_dispatch_pending(a.display) < 0) { a.running = false; break; }
        } else {
            wl_display_cancel_read(a.display);
            if (fds[0].revents & (POLLERR | POLLHUP)) { a.running = false; break; }
        }
        if (stdin_open && nfds == 2 && (fds[1].revents & (POLLIN | POLLHUP))) {
            ssize_t r = read(STDIN_FILENO, inbuf + inlen, sizeof(inbuf) - 1 - inlen);
            if (r > 0) {
                inlen += (size_t)r;
                inbuf[inlen] = '\0';
                char *start = inbuf;
                char *nl;
                while ((nl = strchr(start, '\n')) != NULL) {
                    *nl = '\0';
                    handle_cmd(&a, start);
                    start = nl + 1;
                }
                size_t rem = (size_t)(inbuf + inlen - start);
                if (rem > 0 && start != inbuf) memmove(inbuf, start, rem);
                inlen = rem;
            } else if (r == 0) {
                stdin_open = false;
            }
        }
    }

    wl_display_disconnect(a.display);
    fclose(a.log);
    return 0;
}
