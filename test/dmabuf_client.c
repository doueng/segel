/* A fullscreen Wayland client that draws with dma-bufs, for segel's DRM tests
 * on vkms (test/vkms_e2e.bb).  It asks for per-surface zwp_linux_dmabuf_v1
 * feedback, allocates its buffers with gbm on the feedback's main device in
 * the format and modifier of the first scanout tranche (else the main one),
 * and sets a 64x64 ARGB8888 LINEAR dma-buf cursor when the pointer enters,
 * so segel can scan the window out directly and put the cursor on an overlay
 * plane.
 *
 * Usage: dmabuf_client [hex_rrggbb]
 *
 * Prints one line per fact on stdout:
 *   feedback main=MAJ:MIN tranches=N scanout=K
 *   scanout-tranche device=MAJ:MIN xrgb8888=MOD,MOD,...
 *   buffer WxH format=XR24 modifier=0xMOD planes=N scanout=0|1
 *   cursor set
 *   frame N        (every 30 frames)
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <gbm.h>
#include <inttypes.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysmacros.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xf86drm.h>
#include <drm_fourcc.h>
#include "xdg-shell-client-protocol.h"
#include "linux-dmabuf-v1-client-protocol.h"

#define MAX_MODS 64

struct fmt_entry { uint32_t format; uint32_t pad; uint64_t modifier; };

struct buf {
    struct gbm_bo *bo;
    struct wl_buffer *wl;
    bool busy;
};

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct xdg_wm_base *wm_base;
    struct zwp_linux_dmabuf_v1 *dmabuf;
    struct wl_seat *seat;
    struct wl_pointer *pointer;
    struct wl_surface *surface, *cursor_surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    struct gbm_device *gbm;
    dev_t gbm_dev;
    struct buf bufs[2], cursor;
    int width, height, alloc_w, alloc_h;
    uint32_t color;
    bool configured, running, frame_pending, refullscreened;
    unsigned frames;

    /* feedback being received */
    struct fmt_entry *table;
    size_t table_len;
    dev_t main_dev, tranche_dev;
    bool tranche_scanout;
    uint64_t tranche_mods[MAX_MODS];
    int tranche_nmods;
    int ntranches, nscanout;

    /* this round's pick: the first scanout tranche, else the first tranche */
    uint64_t pick_mods[MAX_MODS];
    int pick_nmods;
    bool pick_scanout;

    /* chosen from the last complete feedback */
    uint64_t mods[MAX_MODS];
    int nmods;
    bool mods_scanout;
    bool realloc;
};

static void say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void say(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    putchar('\n');
    fflush(stdout);
}

static bool open_gbm(struct app *a, dev_t dev) {
    if (a->gbm && a->gbm_dev == dev) return true;
    drmDevicePtr d = NULL;
    if (drmGetDeviceFromDevId(dev, 0, &d) != 0) return false;
    const char *node = NULL;
    if (d->available_nodes & (1 << DRM_NODE_RENDER)) node = d->nodes[DRM_NODE_RENDER];
    else if (d->available_nodes & (1 << DRM_NODE_PRIMARY)) node = d->nodes[DRM_NODE_PRIMARY];
    int fd = node ? open(node, O_RDWR | O_CLOEXEC) : -1;
    drmFreeDevice(&d);
    if (fd < 0) return false;
    a->gbm = gbm_create_device(fd);
    a->gbm_dev = dev;
    return a->gbm != NULL;
}

static void fill(struct gbm_bo *bo, uint32_t argb) {
    uint32_t stride = 0;
    void *map_data = NULL;
    uint32_t w = gbm_bo_get_width(bo), h = gbm_bo_get_height(bo);
    uint8_t *p = gbm_bo_map(bo, 0, 0, w, h, GBM_BO_TRANSFER_WRITE, &stride, &map_data);
    if (!p) return;
    for (uint32_t y = 0; y < h; y++) {
        uint32_t *row = (uint32_t *)(p + (size_t)y * stride);
        for (uint32_t x = 0; x < w; x++) row[x] = argb;
    }
    gbm_bo_unmap(bo, map_data);
}

static void buffer_release(void *data, struct wl_buffer *wl) {
    (void)wl;
    ((struct buf *)data)->busy = false;
}
static const struct wl_buffer_listener buffer_listener = { .release = buffer_release };

static void free_buf(struct buf *b) {
    if (b->wl) wl_buffer_destroy(b->wl);
    if (b->bo) gbm_bo_destroy(b->bo);
    *b = (struct buf){0};
}

static bool make_buf(struct app *a, struct buf *b, int w, int h, uint32_t format,
                     const uint64_t *mods, int nmods, uint32_t argb) {
    free_buf(b);
    b->bo = nmods > 0
        ? gbm_bo_create_with_modifiers2(a->gbm, w, h, format, mods, nmods, GBM_BO_USE_SCANOUT)
        : gbm_bo_create(a->gbm, w, h, format, GBM_BO_USE_SCANOUT | GBM_BO_USE_LINEAR);
    if (!b->bo) return false;
    fill(b->bo, argb);
    struct zwp_linux_buffer_params_v1 *params = zwp_linux_dmabuf_v1_create_params(a->dmabuf);
    uint64_t mod = gbm_bo_get_modifier(b->bo);
    int planes = gbm_bo_get_plane_count(b->bo);
    for (int i = 0; i < planes; i++) {
        int fd = gbm_bo_get_fd_for_plane(b->bo, i);
        zwp_linux_buffer_params_v1_add(params, fd, i, gbm_bo_get_offset(b->bo, i),
                                       gbm_bo_get_stride_for_plane(b->bo, i),
                                       (uint32_t)(mod >> 32), (uint32_t)(mod & 0xffffffff));
        close(fd);
    }
    b->wl = zwp_linux_buffer_params_v1_create_immed(params, w, h, format, 0);
    zwp_linux_buffer_params_v1_destroy(params);
    wl_buffer_add_listener(b->wl, &buffer_listener, b);
    return true;
}

static void draw(struct app *a);

static void frame_done(void *data, struct wl_callback *cb, uint32_t t) {
    (void)t;
    wl_callback_destroy(cb);
    struct app *a = data;
    a->frame_pending = false;
    /* segel drops a fullscreen request made before the window maps, so ask
     * again once it shows. */
    if (!a->refullscreened) {
        a->refullscreened = true;
        xdg_toplevel_set_fullscreen(a->toplevel, NULL);
    }
    draw(a);
}
static const struct wl_callback_listener frame_listener = { .done = frame_done };

static void draw(struct app *a) {
    if (!a->configured || !a->gbm || a->frame_pending) return;
    int w = a->width > 0 ? a->width : 1024, h = a->height > 0 ? a->height : 768;
    if (a->realloc || w != a->alloc_w || h != a->alloc_h) {
        uint64_t linear = DRM_FORMAT_MOD_LINEAR;
        const uint64_t *mods = a->nmods ? a->mods : &linear;
        int nmods = a->nmods ? a->nmods : 1;
        for (int i = 0; i < 2; i++) {
            if (!make_buf(a, &a->bufs[i], w, h, DRM_FORMAT_XRGB8888, mods, nmods,
                          0xff000000u | (i ? a->color : (a->color ^ 0x101010)))) {
                say("error gbm allocation %dx%d failed", w, h);
                a->running = false;
                return;
            }
        }
        a->alloc_w = w;
        a->alloc_h = h;
        a->realloc = false;
        say("buffer %dx%d format=XR24 modifier=0x%016" PRIx64 " planes=%d scanout=%d", w, h,
            gbm_bo_get_modifier(a->bufs[0].bo), gbm_bo_get_plane_count(a->bufs[0].bo), a->mods_scanout);
    }
    struct buf *b = !a->bufs[0].busy ? &a->bufs[0] : !a->bufs[1].busy ? &a->bufs[1] : NULL;
    struct wl_callback *cb = wl_surface_frame(a->surface);
    wl_callback_add_listener(cb, &frame_listener, a);
    a->frame_pending = true;
    if (b) {
        b->busy = true;
        wl_surface_attach(a->surface, b->wl, 0, 0);
        wl_surface_damage_buffer(a->surface, 0, 0, w, h);
    }
    wl_surface_commit(a->surface);
    if (++a->frames % 30 == 0) say("frame %u", a->frames);
}

/* Feedback */

static void fb_done(void *data, struct zwp_linux_dmabuf_feedback_v1 *f) {
    (void)f;
    struct app *a = data;
    say("feedback main=%u:%u tranches=%d scanout=%d", major(a->main_dev), minor(a->main_dev),
        a->ntranches, a->nscanout);
    if (!open_gbm(a, a->main_dev)) say("error cannot open a gbm device for %u:%u", major(a->main_dev), minor(a->main_dev));
    memcpy(a->mods, a->pick_mods, sizeof a->mods);
    a->nmods = a->pick_nmods;
    a->mods_scanout = a->pick_scanout;
    a->ntranches = a->nscanout = 0;
    a->pick_nmods = 0;
    a->pick_scanout = false;
    a->realloc = true;
    draw(a);
}
static void fb_format_table(void *data, struct zwp_linux_dmabuf_feedback_v1 *f, int32_t fd, uint32_t size) {
    (void)f;
    struct app *a = data;
    if (a->table) munmap(a->table, a->table_len * sizeof *a->table);
    a->table = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
    a->table_len = a->table == MAP_FAILED ? 0 : size / sizeof *a->table;
    if (a->table == MAP_FAILED) a->table = NULL;
    close(fd);
}
static dev_t dev_of(struct wl_array *arr) {
    dev_t d = 0;
    if (arr->size == sizeof d) memcpy(&d, arr->data, sizeof d);
    return d;
}
static void fb_main_device(void *data, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *dev) {
    (void)f;
    ((struct app *)data)->main_dev = dev_of(dev);
}
static void fb_tranche_done(void *data, struct zwp_linux_dmabuf_feedback_v1 *f) {
    (void)f;
    struct app *a = data;
    a->ntranches++;
    if (a->tranche_scanout) {
        a->nscanout++;
        char list[1024] = "";
        size_t off = 0;
        for (int i = 0; i < a->tranche_nmods && off < sizeof list - 24; i++)
            off += (size_t)snprintf(list + off, sizeof list - off, "%s0x%" PRIx64, i ? "," : "", a->tranche_mods[i]);
        say("scanout-tranche device=%u:%u xrgb8888=%s", major(a->tranche_dev), minor(a->tranche_dev), list);
    }
    if (a->tranche_nmods > 0 && (a->pick_nmods == 0 || (a->tranche_scanout && !a->pick_scanout))) {
        memcpy(a->pick_mods, a->tranche_mods, sizeof a->pick_mods);
        a->pick_nmods = a->tranche_nmods;
        a->pick_scanout = a->tranche_scanout;
    }
    a->tranche_scanout = false;
    a->tranche_nmods = 0;
}
static void fb_tranche_target_device(void *data, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *dev) {
    (void)f;
    ((struct app *)data)->tranche_dev = dev_of(dev);
}
static void fb_tranche_formats(void *data, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *indices) {
    (void)f;
    struct app *a = data;
    uint16_t *idx;
    wl_array_for_each(idx, indices) {
        if (!a->table || *idx >= a->table_len) continue;
        struct fmt_entry e = a->table[*idx];
        if (e.format != DRM_FORMAT_XRGB8888 || e.modifier == DRM_FORMAT_MOD_INVALID) continue;
        if (a->tranche_nmods < MAX_MODS) a->tranche_mods[a->tranche_nmods++] = e.modifier;
    }
}
static void fb_tranche_flags(void *data, struct zwp_linux_dmabuf_feedback_v1 *f, uint32_t flags) {
    (void)f;
    ((struct app *)data)->tranche_scanout = flags & ZWP_LINUX_DMABUF_FEEDBACK_V1_TRANCHE_FLAGS_SCANOUT;
}
static const struct zwp_linux_dmabuf_feedback_v1_listener feedback_listener = {
    .done = fb_done,
    .format_table = fb_format_table,
    .main_device = fb_main_device,
    .tranche_done = fb_tranche_done,
    .tranche_target_device = fb_tranche_target_device,
    .tranche_formats = fb_tranche_formats,
    .tranche_flags = fb_tranche_flags,
};

/* Pointer: a dma-buf cursor, so it can go on an overlay plane. */

static void ptr_enter(void *data, struct wl_pointer *p, uint32_t serial, struct wl_surface *s, wl_fixed_t x, wl_fixed_t y) {
    (void)s; (void)x; (void)y;
    struct app *a = data;
    if (!a->gbm) return;
    if (!a->cursor.wl) {
        uint64_t linear = DRM_FORMAT_MOD_LINEAR;
        if (!make_buf(a, &a->cursor, 64, 64, DRM_FORMAT_ARGB8888, &linear, 1, 0xffff8800u)) {
            say("error cursor allocation failed");
            return;
        }
        a->cursor_surface = wl_compositor_create_surface(a->compositor);
    }
    wl_surface_attach(a->cursor_surface, a->cursor.wl, 0, 0);
    wl_surface_damage_buffer(a->cursor_surface, 0, 0, 64, 64);
    wl_surface_commit(a->cursor_surface);
    wl_pointer_set_cursor(p, serial, a->cursor_surface, 0, 0);
    say("cursor set");
}
static void ptr_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *f) { (void)d; (void)p; (void)s; (void)f; }
static void ptr_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) { (void)d; (void)p; (void)t; (void)x; (void)y; }
static void ptr_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t st) { (void)d; (void)p; (void)s; (void)t; (void)b; (void)st; }
static void ptr_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t a, wl_fixed_t v) { (void)d; (void)p; (void)t; (void)a; (void)v; }
static const struct wl_pointer_listener ptr_listener = {
    .enter = ptr_enter, .leave = ptr_leave, .motion = ptr_motion, .button = ptr_button, .axis = ptr_axis,
};

static void seat_caps(void *data, struct wl_seat *seat, uint32_t caps) {
    struct app *a = data;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !a->pointer) {
        a->pointer = wl_seat_get_pointer(seat);
        wl_pointer_add_listener(a->pointer, &ptr_listener, a);
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d; (void)s; (void)n; }
static const struct wl_seat_listener seat_listener = { .capabilities = seat_caps, .name = seat_name };

/* xdg-shell */

static void wm_ping(void *d, struct xdg_wm_base *b, uint32_t serial) { (void)d; xdg_wm_base_pong(b, serial); }
static const struct xdg_wm_base_listener wm_listener = { .ping = wm_ping };

static void xs_configure(void *data, struct xdg_surface *xs, uint32_t serial) {
    struct app *a = data;
    xdg_surface_ack_configure(xs, serial);
    bool first = !a->configured;
    a->configured = true;
    if (first) draw(a);
}
static const struct xdg_surface_listener xs_listener = { .configure = xs_configure };

static void tl_configure(void *data, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
    (void)t; (void)st;
    struct app *a = data;
    if (w > 0 && h > 0) { a->width = w; a->height = h; }
}
static void tl_close(void *data, struct xdg_toplevel *t) { (void)t; ((struct app *)data)->running = false; }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener tl_listener = {
    .configure = tl_configure, .close = tl_close, .configure_bounds = tl_bounds, .wm_capabilities = tl_caps,
};

static void reg_global(void *data, struct wl_registry *reg, uint32_t name, const char *iface, uint32_t ver) {
    struct app *a = data;
    if (strcmp(iface, wl_compositor_interface.name) == 0) {
        a->compositor = wl_registry_bind(reg, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    } else if (strcmp(iface, xdg_wm_base_interface.name) == 0) {
        a->wm_base = wl_registry_bind(reg, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(a->wm_base, &wm_listener, a);
    } else if (strcmp(iface, zwp_linux_dmabuf_v1_interface.name) == 0 && ver >= 4) {
        a->dmabuf = wl_registry_bind(reg, name, &zwp_linux_dmabuf_v1_interface, 4);
    } else if (strcmp(iface, wl_seat_interface.name) == 0 && !a->seat) {
        a->seat = wl_registry_bind(reg, name, &wl_seat_interface, ver < 4 ? ver : 4);
        wl_seat_add_listener(a->seat, &seat_listener, a);
    }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

int main(int argc, char **argv) {
    struct app a = { .color = argc > 1 ? (uint32_t)strtoul(argv[1], NULL, 16) : 0x89b4fa, .running = true };
    a.display = wl_display_connect(NULL);
    if (!a.display) { say("error no Wayland display"); return 2; }
    struct wl_registry *reg = wl_display_get_registry(a.display);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(a.display);
    if (!a.compositor || !a.wm_base) { say("error no wl_compositor or xdg_wm_base"); return 3; }
    if (!a.dmabuf) { say("error no zwp_linux_dmabuf_v1 version 4"); return 4; }

    a.surface = wl_compositor_create_surface(a.compositor);
    struct zwp_linux_dmabuf_feedback_v1 *fb = zwp_linux_dmabuf_v1_get_surface_feedback(a.dmabuf, a.surface);
    zwp_linux_dmabuf_feedback_v1_add_listener(fb, &feedback_listener, &a);
    a.xdg_surface = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(a.xdg_surface, &xs_listener, &a);
    a.toplevel = xdg_surface_get_toplevel(a.xdg_surface);
    xdg_toplevel_add_listener(a.toplevel, &tl_listener, &a);
    xdg_toplevel_set_app_id(a.toplevel, "dev.engstrand.DmabufTest");
    xdg_toplevel_set_title(a.toplevel, "dmabuf");
    xdg_toplevel_set_fullscreen(a.toplevel, NULL);
    wl_surface_commit(a.surface);

    while (a.running && wl_display_dispatch(a.display) != -1) {}
    wl_display_disconnect(a.display);
    return 0;
}
