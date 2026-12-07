/* A Wayland client that opens xdg_popups on command, for test/popup_props.clj
 * (T363): one grey toplevel; each popup is a solid colour from its id, so a
 * screenshot shows which one segel drew on top.
 *
 * Usage: positioner_client [app_id]
 *
 * Reads one command per line on stdin:
 *   popup ID PARENT AX AY AW AH W H ANCHOR GRAVITY ADJ OX OY
 *       open popup ID (1..63) on PARENT (0 the toplevel, else a popup id) with
 *       that positioner (anchor rect, size, anchor, gravity, constraint
 *       adjustment bits, offset); it acks each configure and draws at the
 *       configured size
 *   close ID      destroy popup ID (the caller closes children first)
 *   unmap         unmap the toplevel (attach no buffer), popups still open
 *   quit
 * Writes one line per event on stdout:
 *   toplevel W H                 the window drew
 *   configure ID X Y W H         where segel placed popup ID (parent geometry coords)
 *   mapped ID W H                popup ID drew
 *   done ID                      segel dismissed popup ID (popup_done); the
 *                                client destroys it, as clients do
 *   closed ID
 *   error MESSAGE
 */
#define _GNU_SOURCE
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

#define MAXP 64

struct popup {
    bool used;
    int id;
    struct wl_surface *surface;
    struct xdg_surface *xdg;
    struct xdg_popup *popup;
    int w, h;
    bool mapped;
};

static struct wl_compositor *compositor;
static struct wl_shm *shm;
static struct xdg_wm_base *wm_base;
static struct wl_surface *top_surface;
static struct xdg_surface *top_xdg;
static struct xdg_toplevel *toplevel;
static int top_w = 640, top_h = 480;
static struct popup popups[MAXP];
static bool running = true;

static void out(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    putchar('\n');
    fflush(stdout);
}

static uint32_t colour_of(int id) {
    /* Distinct, saturated, never grey: hue steps of 7/64 of the wheel. */
    static const uint32_t base[] = {0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffff00, 0xffff00ff, 0xff00ffff,
                                    0xffff8000, 0xff8000ff, 0xff00ff80, 0xff0080ff, 0xffff0080, 0xff80ff00};
    return base[id % 12];
}

static struct wl_buffer *solid(int w, int h, uint32_t argb) {
    int stride = w * 4, size = stride * h;
    int fd = memfd_create("positioner", MFD_CLOEXEC);
    if (fd < 0 || ftruncate(fd, size) < 0) return NULL;
    uint32_t *px = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (px == MAP_FAILED) { close(fd); return NULL; }
    for (int i = 0; i < w * h; i++) px[i] = argb;
    munmap(px, size);
    struct wl_shm_pool *pool = wl_shm_create_pool(shm, fd, size);
    struct wl_buffer *b = wl_shm_pool_create_buffer(pool, 0, w, h, stride, WL_SHM_FORMAT_ARGB8888);
    wl_shm_pool_destroy(pool);
    close(fd);
    return b;
}

static void buffer_release(void *d, struct wl_buffer *b) { (void)d; wl_buffer_destroy(b); }
static const struct wl_buffer_listener buffer_listener = { .release = buffer_release };

static void draw(struct wl_surface *s, int w, int h, uint32_t argb) {
    struct wl_buffer *b = solid(w, h, argb);
    if (!b) { out("error buffer %dx%d", w, h); return; }
    wl_buffer_add_listener(b, &buffer_listener, NULL);
    wl_surface_attach(s, b, 0, 0);
    wl_surface_damage_buffer(s, 0, 0, w, h);
    wl_surface_commit(s);
}

static struct popup *find(int id) {
    for (int i = 0; i < MAXP; i++) if (popups[i].used && popups[i].id == id) return &popups[i];
    return NULL;
}

static void destroy_popup(struct popup *p) {
    xdg_popup_destroy(p->popup);
    xdg_surface_destroy(p->xdg);
    wl_surface_destroy(p->surface);
    out("closed %d", p->id);
    memset(p, 0, sizeof *p);
}

/* --- popups --- */
static void popup_xdg_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
    struct popup *p = d;
    xdg_surface_ack_configure(xs, serial);
    draw(p->surface, p->w, p->h, colour_of(p->id));
    if (!p->mapped) { p->mapped = true; out("mapped %d %d %d", p->id, p->w, p->h); }
}
static const struct xdg_surface_listener popup_xdg_listener = { .configure = popup_xdg_configure };

static void popup_configure(void *d, struct xdg_popup *xp, int32_t x, int32_t y, int32_t w, int32_t h) {
    (void)xp;
    struct popup *p = d;
    p->w = w > 0 ? w : 1;
    p->h = h > 0 ? h : 1;
    out("configure %d %d %d %d %d", p->id, x, y, w, h);
}
static void popup_done(void *d, struct xdg_popup *xp) {
    (void)xp;
    struct popup *p = d;
    out("done %d", p->id);
    /* Children first, as the protocol asks: a done popup's children got
     * their own popup_done first (wlroots destroys from the top). */
    destroy_popup(p);
}
static void popup_repositioned(void *d, struct xdg_popup *xp, uint32_t token) { (void)d; (void)xp; (void)token; }
static const struct xdg_popup_listener popup_listener = {
    .configure = popup_configure, .popup_done = popup_done, .repositioned = popup_repositioned };

static void open_popup(int id, int parent, int ax, int ay, int aw, int ah, int w, int h,
                       int anchor, int gravity, int adj, int ox, int oy) {
    if (id <= 0 || id >= MAXP || find(id)) { out("error bad id %d", id); return; }
    struct xdg_surface *parent_xdg = top_xdg;
    if (parent) {
        struct popup *pp = find(parent);
        if (!pp) { out("error no parent %d", parent); return; }
        parent_xdg = pp->xdg;
    }
    struct popup *p = NULL;
    for (int i = 0; i < MAXP; i++) if (!popups[i].used) { p = &popups[i]; break; }
    if (!p) { out("error full"); return; }
    *p = (struct popup){ .used = true, .id = id, .w = w, .h = h };
    struct xdg_positioner *pos = xdg_wm_base_create_positioner(wm_base);
    xdg_positioner_set_size(pos, w, h);
    xdg_positioner_set_anchor_rect(pos, ax, ay, aw, ah);
    xdg_positioner_set_anchor(pos, anchor);
    xdg_positioner_set_gravity(pos, gravity);
    xdg_positioner_set_constraint_adjustment(pos, adj);
    xdg_positioner_set_offset(pos, ox, oy);
    p->surface = wl_compositor_create_surface(compositor);
    p->xdg = xdg_wm_base_get_xdg_surface(wm_base, p->surface);
    xdg_surface_add_listener(p->xdg, &popup_xdg_listener, p);
    p->popup = xdg_surface_get_popup(p->xdg, parent_xdg, pos);
    xdg_popup_add_listener(p->popup, &popup_listener, p);
    xdg_positioner_destroy(pos);
    wl_surface_commit(p->surface);
}

/* --- toplevel --- */
static void top_xdg_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(xs, serial);
    draw(top_surface, top_w, top_h, 0xff606060);
    out("toplevel %d %d", top_w, top_h);
}
static const struct xdg_surface_listener top_xdg_listener = { .configure = top_xdg_configure };
static void top_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
    (void)d; (void)t; (void)st;
    if (w > 0) top_w = w;
    if (h > 0) top_h = h;
}
static void top_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; running = false; }
static void top_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void top_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener top_listener = {
    .configure = top_configure, .close = top_close, .configure_bounds = top_bounds, .wm_capabilities = top_caps };

static void ping(void *d, struct xdg_wm_base *b, uint32_t serial) { (void)d; xdg_wm_base_pong(b, serial); }
static const struct xdg_wm_base_listener wm_listener = { .ping = ping };

static void global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
    (void)d;
    if (!strcmp(iface, wl_compositor_interface.name)) compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
    else if (!strcmp(iface, wl_shm_interface.name)) shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
    else if (!strcmp(iface, xdg_wm_base_interface.name)) {
        wm_base = wl_registry_bind(r, name, &xdg_wm_base_interface, ver < 5 ? ver : 5);
        xdg_wm_base_add_listener(wm_base, &wm_listener, NULL);
    }
}
static void global_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_listener = { .global = global, .global_remove = global_remove };

static void command(char *line) {
    int id, parent, ax, ay, aw, ah, w, h, anchor, gravity, adj, ox, oy;
    if (sscanf(line, "popup %d %d %d %d %d %d %d %d %d %d %d %d %d", &id, &parent, &ax, &ay, &aw, &ah, &w, &h,
               &anchor, &gravity, &adj, &ox, &oy) == 13) {
        open_popup(id, parent, ax, ay, aw, ah, w, h, anchor, gravity, adj, ox, oy);
    } else if (sscanf(line, "close %d", &id) == 1) {
        struct popup *p = find(id);
        if (p) destroy_popup(p); else out("closed %d", id);
    } else if (!strncmp(line, "unmap", 5)) {
        wl_surface_attach(top_surface, NULL, 0, 0);
        wl_surface_commit(top_surface);
    } else if (!strncmp(line, "quit", 4)) {
        running = false;
    } else if (line[0] && line[0] != '\n') {
        out("error unknown %s", line);
    }
}

int main(int argc, char **argv) {
    struct wl_display *dpy = wl_display_connect(NULL);
    if (!dpy) { out("error connect"); return 2; }
    struct wl_registry *reg = wl_display_get_registry(dpy);
    wl_registry_add_listener(reg, &reg_listener, NULL);
    wl_display_roundtrip(dpy);
    if (!compositor || !shm || !wm_base) { out("error globals"); return 2; }
    top_surface = wl_compositor_create_surface(compositor);
    top_xdg = xdg_wm_base_get_xdg_surface(wm_base, top_surface);
    xdg_surface_add_listener(top_xdg, &top_xdg_listener, NULL);
    toplevel = xdg_surface_get_toplevel(top_xdg);
    xdg_toplevel_add_listener(toplevel, &top_listener, NULL);
    xdg_toplevel_set_title(toplevel, argc > 1 ? argv[1] : "positioner");
    xdg_toplevel_set_app_id(toplevel, argc > 1 ? argv[1] : "positioner");
    wl_surface_commit(top_surface);

    char buf[512];
    size_t len = 0;
    while (running) {
        while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
        wl_display_flush(dpy);
        struct pollfd fds[2] = { { wl_display_get_fd(dpy), POLLIN, 0 }, { 0, POLLIN, 0 } };
        if (poll(fds, 2, -1) < 0) { wl_display_cancel_read(dpy); break; }
        if (fds[0].revents & POLLIN) wl_display_read_events(dpy); else wl_display_cancel_read(dpy);
        if (wl_display_dispatch_pending(dpy) < 0) { out("error protocol"); return 3; }
        if (fds[0].revents & (POLLERR | POLLHUP)) { out("error disconnected"); return 3; }
        if (fds[1].revents & (POLLIN | POLLHUP)) {
            ssize_t n = read(0, buf + len, sizeof buf - 1 - len);
            if (n <= 0) break;
            len += n;
            buf[len] = 0;
            char *nl;
            while ((nl = strchr(buf, '\n'))) {
                *nl = 0;
                command(buf);
                memmove(buf, nl + 1, len - (nl + 1 - buf) + 1);
                len -= nl + 1 - buf;
            }
        }
        wl_display_flush(dpy);
    }
    wl_display_disconnect(dpy);
    return 0;
}
