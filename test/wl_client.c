/* Minimal real Wayland xdg-shell + wl_shm test client for segel headless E2E.
 * Usage: wl_client <app_id> <title> <hex_rrggbb>
 *
 * Prints one line per wl_pointer event on stdout ("pointer enter X Y",
 * "pointer motion X Y", "pointer button CODE STATE", "pointer leave").
 * SEGEL_TEST_MAXIMIZE_EARLY=1 asks for maximize, and SEGEL_TEST_DECORATION_EARLY=1
 * creates an xdg-decoration object, before the first commit, as Chrome does.
 * Neither may make segel configure an uninitialized xdg_surface.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"
#include "xdg-decoration-unstable-v1-client-protocol.h"

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    struct wl_seat *seat;
    struct zxdg_decoration_manager_v1 *deco_mgr;
    struct wl_pointer *pointer;
    int width, height;
    uint32_t color;
    bool running;
    bool configured;
};

static int create_shm_file(size_t size) {
    int fd = memfd_create("segel-test-shm", MFD_CLOEXEC);
    if (fd < 0) return -1;
    if (ftruncate(fd, (off_t)size) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void buffer_release(void *data, struct wl_buffer *buf) {
    (void)data;
    wl_buffer_destroy(buf);
}
static const struct wl_buffer_listener buf_listener = { .release = buffer_release };

static void commit_frame(struct app *a) {
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;
    int fd = create_shm_file(size);
    if (fd < 0) return;

    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) {
        close(fd);
        return;
    }
    uint32_t c = 0xff000000u | (a->color & 0x00ffffffu);
    for (int i = 0; i < w * h; i++) px[i] = c;
    munmap(px, size);

    struct wl_shm_pool *pool = wl_shm_create_pool(a->shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);

    wl_buffer_add_listener(buf, &buf_listener, NULL);
    wl_surface_attach(a->surface, buf, 0, 0);
    wl_surface_damage_buffer(a->surface, 0, 0, w, h);
    wl_surface_commit(a->surface);
}

static void wm_base_ping(void *data, struct xdg_wm_base *base, uint32_t serial) {
    (void)data;
    xdg_wm_base_pong(base, serial);
}
static const struct xdg_wm_base_listener wm_base_listener = { .ping = wm_base_ping };

static void xdg_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    struct app *a = data;
    xdg_surface_ack_configure(xs, serial);
    a->configured = true;
    commit_frame(a);
}
static const struct xdg_surface_listener xdg_surface_listener = { .configure = xdg_surface_configure };

static void toplevel_configure(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h, struct wl_array *states) {
    (void)tl; (void)states;
    struct app *a = data;
    if (w > 0 && h > 0) {
        a->width = w;
        a->height = h;
    }
}
static void toplevel_close(void *data, struct xdg_toplevel *tl) {
    (void)tl;
    struct app *a = data;
    a->running = false;
}
static void toplevel_configure_bounds(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h) {
    (void)data; (void)tl; (void)w; (void)h;
}
static void toplevel_wm_caps(void *data, struct xdg_toplevel *tl, struct wl_array *caps) {
    (void)data; (void)tl; (void)caps;
}
static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure,
    .close = toplevel_close,
    .configure_bounds = toplevel_configure_bounds,
    .wm_capabilities = toplevel_wm_caps,
};

static void ptr_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)data; (void)p; (void)serial; (void)s;
    printf("pointer enter %.1f %.1f\n", wl_fixed_to_double(x), wl_fixed_to_double(y));
    fflush(stdout);
}
static void ptr_leave(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s) {
    (void)data; (void)p; (void)serial; (void)s;
    printf("pointer leave\n");
    fflush(stdout);
}
static void ptr_motion(void *data, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)data; (void)p; (void)t;
    printf("pointer motion %.1f %.1f\n", wl_fixed_to_double(x), wl_fixed_to_double(y));
    fflush(stdout);
}
static void ptr_button(void *data, struct wl_pointer *p, uint32_t serial, uint32_t t, uint32_t button, uint32_t state) {
    (void)data; (void)p; (void)serial; (void)t;
    printf("pointer button %u %u\n", button, state);
    fflush(stdout);
}
static void ptr_axis(void *data, struct wl_pointer *p, uint32_t t, uint32_t axis, wl_fixed_t v) {
    (void)data; (void)p; (void)t; (void)axis; (void)v;
}
static const struct wl_pointer_listener ptr_listener = {
    .enter = ptr_enter, .leave = ptr_leave, .motion = ptr_motion, .button = ptr_button, .axis = ptr_axis,
};

static void deco_configure(void *data, struct zxdg_toplevel_decoration_v1 *d, uint32_t mode) {
    (void)data; (void)d;
    printf("decoration mode %u\n", mode);
    fflush(stdout);
}
static const struct zxdg_toplevel_decoration_v1_listener deco_listener = { .configure = deco_configure };

static void seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    struct app *a = data;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !a->pointer) {
        a->pointer = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(a->pointer, &ptr_listener, a);
    }
}
static void seat_name(void *data, struct wl_seat *seat, const char *name) { (void)data; (void)seat; (void)name; }
static const struct wl_seat_listener seat_listener = { .capabilities = seat_caps, .name = seat_name };

static void reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    struct app *a = data;
    if (strcmp(iface, wl_compositor_interface.name) == 0) {
        a->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    } else if (strcmp(iface, wl_shm_interface.name) == 0) {
        a->shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    } else if (strcmp(iface, xdg_wm_base_interface.name) == 0) {
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, ver < 5 ? ver : 5);
        xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
    } else if (strcmp(iface, zxdg_decoration_manager_v1_interface.name) == 0) {
        a->deco_mgr = wl_registry_bind(reg, name, &zxdg_decoration_manager_v1_interface, 1);
    } else if (strcmp(iface, wl_seat_interface.name) == 0 && !a->seat) {
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, ver < 4 ? ver : 4);
        wl_seat_add_listener(a->seat, &seat_listener, a);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) { (void)data; (void)reg; (void)name; }
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

int main(int argc, char **argv) {
    const char *app_id = argc > 1 ? argv[1] : "dev.engstrand.Test";
    const char *title  = argc > 2 ? argv[2] : "Test Window";
    uint32_t color     = argc > 3 ? (uint32_t)strtoul(argv[3], NULL, 16) : 0x89b4fa;

    struct app a = { .width = 640, .height = 480, .color = color, .running = true };
    a.display = wl_display_connect(NULL);
    if (!a.display) return 2;

    struct wl_registry *reg = wl_display_get_registry(a.display);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(a.display);
    if (!a.compositor || !a.shm || !a.wm_base) return 3;

    a.surface = wl_compositor_create_surface(a.compositor);
    a.xdg_surface = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(a.xdg_surface, &xdg_surface_listener, &a);
    a.toplevel = xdg_surface_get_toplevel(a.xdg_surface);
    xdg_toplevel_add_listener(a.toplevel, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(a.toplevel, app_id);
    xdg_toplevel_set_title(a.toplevel, title);
    if (getenv("SEGEL_TEST_MAXIMIZE_EARLY")) xdg_toplevel_set_maximized(a.toplevel);
    if (getenv("SEGEL_TEST_DECORATION_EARLY") && a.deco_mgr) {
        struct zxdg_toplevel_decoration_v1 *d = zxdg_decoration_manager_v1_get_toplevel_decoration(a.deco_mgr, a.toplevel);
        zxdg_toplevel_decoration_v1_add_listener(d, &deco_listener, &a);
    }
    wl_surface_commit(a.surface);

    while (a.running && wl_display_dispatch(a.display) != -1) {}
    wl_display_disconnect(a.display);
    return 0;
}
