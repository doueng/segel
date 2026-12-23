/* A Wayland client for segel's day-in-the-life smoothness scenarios.
 *
 * Usage: scene_client <app_id> <title> <hex_rrggbb>
 *
 * One xdg toplevel that draws a solid SHM buffer at the size segel configures.
 * SCENE_RESIZE_MS=N makes it take N ms to draw a new size, as Ghostty or Chrome
 * do, so the layout barrier has something to wait for. SCENE_FIXED=WxH makes
 * it a fixed-size dialog, as GTK's: min and max size W x H, whatever segel
 * configures. It reports on stdout,
 * each line after its CLOCK_REALTIME time in us (segel.core/clock-us's clock):
 *   configure W H ACTIVATED FULLSCREEN   (every xdg_toplevel.configure)
 *   commit W H                           (every buffer it commits)
 *   kbd enter | kbd leave | key CODE STATE
 * and takes commands on stdin, one per line:
 *   title T | fs | unfs | quit | paint RRGGBB (redraw in place)
 *   size WxH (as SCENE_FIXED: draw at another fixed size)
 *   anim (draw on every frame callback, as a playing video does) | count
 *     (prints `frames N`, the frame callbacks it has had)
 *   token (an xdg-activation token tied to the last key, as a terminal gets
 *     for a clicked link) | token-bare (one without a serial, as a background
 *     app gets) | activate TOKEN (ask for this window to come forward);
 *     a token prints `token T`
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <poll.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"
#include "xdg-activation-v1-client-protocol.h"
#include "xdg-toplevel-tag-v1-client-protocol.h"

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct wl_shm *shm;
    struct xdg_wm_base *wm_base;
    struct wl_seat *seat;
    struct wl_keyboard *kbd;
    struct xdg_activation_v1 *activation;
    struct xdg_toplevel_tag_manager_v1 *tag_mgr;
    uint32_t key_serial;        /* serial of the last key event, for tokens */
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    int width, height;          /* last configured size */
    int drawn_w, drawn_h;       /* size of the last committed buffer */
    uint32_t color;
    bool running;
    bool activated, fullscreen; /* from the pending configure */
    uint32_t pending_serial;    /* configure to ack once drawn, 0 if none */
    long long due_ms;           /* when the pending draw is ready */
    int resize_ms;
    int fixed_w, fixed_h;       /* 0: takes the configured size */
    bool anim;
    long frames;
};

static void request_frame(struct app *a);

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void out(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void out(const char *fmt, ...) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    printf("%lld ", (long long)ts.tv_sec * 1000000 + ts.tv_nsec / 1000);
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    putchar('\n');
    fflush(stdout);
}

static void buffer_release(void *data, struct wl_buffer *buf) { (void)data; wl_buffer_destroy(buf); }
static const struct wl_buffer_listener buf_listener = { .release = buffer_release };

static void draw(struct app *a) {
    int w = a->width > 0 ? a->width : 640;
    int h = a->height > 0 ? a->height : 480;
    int stride = w * 4;
    size_t size = (size_t)stride * (size_t)h;
    int fd = memfd_create("segel-scene", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, (off_t)size) < 0) return;
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) { close(fd); return; }
    /* Drawn like a terminal at fixed pixel sizes: a light 6 px frame and
     * text-like rows, so a buffer shown stretched or cropped is visible in a
     * screenshot (a solid fill looks the same at any scale). */
    uint32_t c = 0xff000000u | (a->color & 0x00ffffffu);
    uint32_t light = 0xff000000u | ((a->color & 0x00fefefeu) >> 1) + 0x00808080u;
    for (int y = 0; y < h; y++) {
        bool row = (y % 40) >= 24 && (y % 40) < 36 && y > 30 && y < h - 30;
        for (int x = 0; x < w; x++) {
            bool edge = x < 6 || y < 6 || x >= w - 6 || y >= h - 6;
            bool text = row && x >= 24 && x < 24 + ((y / 40) * 97 % 500) + 120 && x < w - 24;
            px[y * w + x] = (edge || text) ? light : c;
        }
    }
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(a->shm, fd, (int32_t)size);
    struct wl_buffer *buf = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_XRGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    wl_buffer_add_listener(buf, &buf_listener, NULL);
    wl_surface_attach(a->surface, buf, 0, 0);
    wl_surface_damage_buffer(a->surface, 0, 0, w, h);
    wl_surface_commit(a->surface);
    a->drawn_w = w;
    a->drawn_h = h;
    if (!a->anim) out("commit %d %d", w, h);
}

static void frame_done(void *data, struct wl_callback *cb, uint32_t t) {
    (void)t;
    struct app *a = data;
    wl_callback_destroy(cb);
    a->frames++;
    if (a->anim) { request_frame(a); draw(a); }
}
static const struct wl_callback_listener frame_listener = { .done = frame_done };

static void request_frame(struct app *a) {
    struct wl_callback *cb = wl_surface_frame(a->surface);
    wl_callback_add_listener(cb, &frame_listener, a);
}

/* Ack and draw the pending configure once its simulated render time is up. */
static void flush_pending(struct app *a) {
    if (a->pending_serial == 0 || now_ms() < a->due_ms) return;
    xdg_surface_ack_configure(a->xdg_surface, a->pending_serial);
    a->pending_serial = 0;
    draw(a);
}

static void wm_base_ping(void *data, struct xdg_wm_base *base, uint32_t serial) { (void)data; xdg_wm_base_pong(base, serial); }
static const struct xdg_wm_base_listener wm_base_listener = { .ping = wm_base_ping };

static void xdg_surface_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    (void)xs;
    struct app *a = data;
    bool resize = a->width != a->drawn_w || a->height != a->drawn_h;
    a->pending_serial = serial;
    a->due_ms = now_ms() + (resize && a->drawn_w > 0 ? a->resize_ms : 0);
    flush_pending(a);
}
static const struct xdg_surface_listener xdg_surface_listener = { .configure = xdg_surface_configure };

static void toplevel_configure(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h, struct wl_array *states) {
    (void)tl;
    struct app *a = data;
    bool act = false, fs = false;
    uint32_t *s;
    wl_array_for_each(s, states) {
        if (*s == XDG_TOPLEVEL_STATE_ACTIVATED) act = true;
        if (*s == XDG_TOPLEVEL_STATE_FULLSCREEN) fs = true;
    }
    if (a->fixed_w == 0 && w > 0 && h > 0) { a->width = w; a->height = h; }
    a->activated = act;
    a->fullscreen = fs;
    out("configure %d %d %d %d", w, h, act ? 1 : 0, fs ? 1 : 0);
}
static void toplevel_close(void *data, struct xdg_toplevel *tl) { (void)tl; ((struct app *)data)->running = false; }
static void toplevel_bounds(void *data, struct xdg_toplevel *tl, int32_t w, int32_t h) { (void)data; (void)tl; (void)w; (void)h; }
static void toplevel_caps(void *data, struct xdg_toplevel *tl, struct wl_array *caps) { (void)data; (void)tl; (void)caps; }
static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = toplevel_configure, .close = toplevel_close,
    .configure_bounds = toplevel_bounds, .wm_capabilities = toplevel_caps,
};

static void kb_keymap(void *d, struct wl_keyboard *k, uint32_t f, int32_t fd, uint32_t s) { (void)d; (void)k; (void)f; (void)s; close(fd); }
static void kb_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf, struct wl_array *keys) { (void)d; (void)k; (void)s; (void)sf; (void)keys; out("kbd enter"); }
static void kb_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf) { (void)d; (void)k; (void)s; (void)sf; out("kbd leave"); }
static void kb_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t st) { (void)k; (void)t; ((struct app *)d)->key_serial = s; out("key %u %u", key, st); }
static void kb_mods(void *d, struct wl_keyboard *k, uint32_t s, uint32_t a, uint32_t b, uint32_t c, uint32_t g) { (void)d; (void)k; (void)s; (void)a; (void)b; (void)c; (void)g; }
static void kb_repeat(void *d, struct wl_keyboard *k, int32_t r, int32_t dl) { (void)d; (void)k; (void)r; (void)dl; }
static const struct wl_keyboard_listener kb_listener = {
    .keymap = kb_keymap, .enter = kb_enter, .leave = kb_leave, .key = kb_key, .modifiers = kb_mods, .repeat_info = kb_repeat,
};

static void seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    struct app *a = data;
    if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !a->kbd) {
        a->kbd = wl_seat_get_keyboard(seat);
        wl_keyboard_add_listener(a->kbd, &kb_listener, a);
    }
}
static void seat_name(void *data, struct wl_seat *seat, const char *name) { (void)data; (void)seat; (void)name; }
static const struct wl_seat_listener seat_listener = { .capabilities = seat_caps, .name = seat_name };

static void reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    struct app *a = data;
    if (strcmp(iface, wl_compositor_interface.name) == 0)
        a->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, 4);
    else if (strcmp(iface, wl_shm_interface.name) == 0)
        a->shm = wl_registry_bind(reg, name, &wl_shm_interface, 1);
    else if (strcmp(iface, xdg_wm_base_interface.name) == 0) {
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, ver < 5 ? ver : 5);
        xdg_wm_base_add_listener(a->wm_base, &wm_base_listener, a);
    } else if (strcmp(iface, xdg_activation_v1_interface.name) == 0) {
        a->activation = wl_registry_bind(reg, name, &xdg_activation_v1_interface, 1);
    } else if (strcmp(iface, xdg_toplevel_tag_manager_v1_interface.name) == 0) {
        a->tag_mgr = wl_registry_bind(reg, name, &xdg_toplevel_tag_manager_v1_interface, 1);
    } else if (strcmp(iface, wl_seat_interface.name) == 0) {
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, ver < 5 ? ver : 5);
        wl_seat_add_listener(a->seat, &seat_listener, a);
    }
}
static void reg_remove(void *data, struct wl_registry *reg, uint32_t name) { (void)data; (void)reg; (void)name; }
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

static void token_done(void *data, struct xdg_activation_token_v1 *t, const char *token) {
    (void)data;
    out("token %s", token);
    xdg_activation_token_v1_destroy(t);
}
static const struct xdg_activation_token_v1_listener token_listener = { .done = token_done };

static void request_token(struct app *a, bool with_serial) {
    if (!a->activation) { out("token none"); return; }
    struct xdg_activation_token_v1 *t = xdg_activation_v1_get_activation_token(a->activation);
    xdg_activation_token_v1_add_listener(t, &token_listener, a);
    if (with_serial && a->seat) xdg_activation_token_v1_set_serial(t, a->key_serial, a->seat);
    xdg_activation_token_v1_set_surface(t, a->surface);
    xdg_activation_token_v1_commit(t);
}

static bool fix_size(struct app *a, const char *wxh) {
    if (sscanf(wxh, "%dx%d", &a->fixed_w, &a->fixed_h) != 2) return false;
    a->width = a->fixed_w;
    a->height = a->fixed_h;
    xdg_toplevel_set_min_size(a->toplevel, a->width, a->height);
    xdg_toplevel_set_max_size(a->toplevel, a->width, a->height);
    return true;
}

static void command(struct app *a, char *line) {
    line[strcspn(line, "\n")] = 0;
    if (strcmp(line, "token") == 0) { request_token(a, true); return; }
    if (strcmp(line, "token-bare") == 0) { request_token(a, false); return; }
    if (strncmp(line, "activate ", 9) == 0) {
        if (a->activation) xdg_activation_v1_activate(a->activation, line + 9, a->surface);
        return;
    }
    if (strncmp(line, "size ", 5) == 0) { if (fix_size(a, line + 5)) draw(a); return; }
    if (strncmp(line, "paint ", 6) == 0) { a->color = (uint32_t)strtoul(line + 6, NULL, 16); draw(a); return; }
    if (strncmp(line, "title ", 6) == 0) xdg_toplevel_set_title(a->toplevel, line + 6);
    else if (strcmp(line, "fs") == 0) xdg_toplevel_set_fullscreen(a->toplevel, NULL);
    else if (strcmp(line, "unfs") == 0) xdg_toplevel_unset_fullscreen(a->toplevel);
    else if (strcmp(line, "quit") == 0) a->running = false;
    else if (strcmp(line, "anim") == 0) { a->anim = true; request_frame(a); draw(a); return; }
    else if (strcmp(line, "count") == 0) { out("frames %ld", a->frames); return; }
    wl_surface_commit(a->surface);
}

int main(int argc, char **argv) {
    if (argc < 4) { fprintf(stderr, "usage: scene_client APP_ID TITLE RRGGBB\n"); return 2; }
    // Buffered, fgets takes two quick commands at once and poll() never tells of the second.
    setvbuf(stdin, NULL, _IONBF, 0);
    struct app a = {0};
    a.color = (uint32_t)strtoul(argv[3], NULL, 16);
    a.running = true;
    a.resize_ms = getenv("SCENE_RESIZE_MS") ? atoi(getenv("SCENE_RESIZE_MS")) : 0;
    a.display = wl_display_connect(NULL);
    if (!a.display) { fprintf(stderr, "scene_client: no display\n"); return 1; }
    struct wl_registry *reg = wl_display_get_registry(a.display);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(a.display);
    wl_display_roundtrip(a.display);
    if (!a.compositor || !a.shm || !a.wm_base) return 1;
    a.surface = wl_compositor_create_surface(a.compositor);
    a.xdg_surface = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(a.xdg_surface, &xdg_surface_listener, &a);
    a.toplevel = xdg_surface_get_toplevel(a.xdg_surface);
    xdg_toplevel_add_listener(a.toplevel, &toplevel_listener, &a);
    xdg_toplevel_set_app_id(a.toplevel, argv[1]);
    xdg_toplevel_set_title(a.toplevel, argv[2]);
    if (getenv("SCENE_FIXED")) fix_size(&a, getenv("SCENE_FIXED"));
    /* SCENE_TAG=T: a stable xdg_toplevel_tag_v1 tag, as kaj sets its pane ids. */
    if (getenv("SCENE_TAG") && a.tag_mgr)
        xdg_toplevel_tag_manager_v1_set_toplevel_tag(a.tag_mgr, a.toplevel, getenv("SCENE_TAG"));
    wl_surface_commit(a.surface);

    char line[512];
    bool stdin_open = true;
    while (a.running) {
        while (wl_display_prepare_read(a.display) != 0) wl_display_dispatch_pending(a.display);
        wl_display_flush(a.display);
        struct pollfd fds[2] = {
            { .fd = wl_display_get_fd(a.display), .events = POLLIN },
            { .fd = stdin_open ? 0 : -1, .events = POLLIN },
        };
        int timeout = -1;
        if (a.pending_serial) {
            long long left = a.due_ms - now_ms();
            timeout = left > 0 ? (int)left : 0;
        }
        int n = poll(fds, 2, timeout);
        if (n > 0 && (fds[0].revents & POLLIN)) wl_display_read_events(a.display);
        else wl_display_cancel_read(a.display);
        if (fds[0].revents & (POLLERR | POLLHUP)) break;
        if (wl_display_dispatch_pending(a.display) < 0) break;
        if (n > 0 && (fds[1].revents & POLLIN)) {
            if (!fgets(line, sizeof line, stdin)) stdin_open = false;
            else command(&a, line);
        }
        flush_pending(&a);
        wl_display_flush(a.display);
    }
    out("closed");
    wl_display_disconnect(a.display);
    return 0;
}
