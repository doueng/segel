/* A Wayland client for segel's output and idle tests (T399): one toplevel
 * (title from argv[1]) with a 50x50 subsurface at 10,10. It logs which
 * outputs each surface is on and the idle events it gets. It can hold an
 * idle inhibitor and send virtual pointer motion (activity).
 *
 * Usage: presence_client TITLE
 *
 * Commands on stdin, one per line:
 *   inhibit | uninhibit      create or destroy a zwp_idle_inhibitor_v1 on the toplevel
 *   notify K MS OBEY         ext_idle_notification_v1 K (0..7) with timeout MS;
 *                            OBEY 1 get_idle_notification (inhibitors hold it
 *                            off), 0 get_input_idle_notification (they don't)
 *   move                     one virtual pointer motion (zwlr_virtual_pointer_v1)
 *   sync N                   a roundtrip, then print synced N
 *   quit
 * Writes, one per line:
 *   output ID NAME           wl_output global ID is called NAME
 *   gone ID                  wl_output global ID went away
 *   enter main|sub NAME      wl_surface.enter for that surface
 *   leave main|sub NAME
 *   idled K | resumed K
 *   ready                    the toplevel drew its first configured size
 *   synced N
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
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "xdg-shell-client-protocol.h"
#include "ext-idle-notify-v1-client-protocol.h"
#include "idle-inhibit-unstable-v1-client-protocol.h"
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

#define MAXO 16
#define MAXN 8

struct output {
    bool used;
    uint32_t id;
    struct wl_output *wl;
    char name[64];
};

static struct wl_compositor *compositor;
static struct wl_subcompositor *subcompositor;
static struct wl_shm *shm;
static struct wl_seat *seat;
static struct xdg_wm_base *wm_base;
static struct ext_idle_notifier_v1 *notifier;
static uint32_t notifier_ver;
static struct zwp_idle_inhibit_manager_v1 *inhibit_mgr;
static struct zwlr_virtual_pointer_manager_v1 *vptr_mgr;
static struct zwlr_virtual_pointer_v1 *vptr;
static struct output outputs[MAXO];
static struct wl_surface *main_surf, *sub_surf;
static struct xdg_surface *xdg;
static struct xdg_toplevel *toplevel;
static struct zwp_idle_inhibitor_v1 *inhibitor;
static struct ext_idle_notification_v1 *notes[MAXN];
static int top_w = 400, top_h = 300;
static bool ready, running = true;

static void out(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    putchar('\n');
    fflush(stdout);
}

static struct wl_buffer *solid(int w, int h, uint32_t argb) {
    int stride = w * 4, size = stride * h;
    int fd = memfd_create("presence", MFD_CLOEXEC);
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

static const char *output_name(struct wl_output *wl) {
    for (int i = 0; i < MAXO; i++)
        if (outputs[i].used && outputs[i].wl == wl) return outputs[i].name[0] ? outputs[i].name : "?";
    return "?";
}

/* wl_output: only the name matters (v4). */
static void o_geometry(void *d, struct wl_output *o, int32_t x, int32_t y, int32_t pw, int32_t ph, int32_t sp, const char *mk, const char *md, int32_t t) {
    (void)d; (void)o; (void)x; (void)y; (void)pw; (void)ph; (void)sp; (void)mk; (void)md; (void)t;
}
static void o_mode(void *d, struct wl_output *o, uint32_t f, int32_t w, int32_t h, int32_t r) { (void)d; (void)o; (void)f; (void)w; (void)h; (void)r; }
static void o_done(void *d, struct wl_output *o) { (void)d; (void)o; }
static void o_scale(void *d, struct wl_output *o, int32_t s) { (void)d; (void)o; (void)s; }
static void o_name(void *d, struct wl_output *o, const char *name) {
    struct output *op = d;
    (void)o;
    snprintf(op->name, sizeof op->name, "%s", name);
    out("output %u %s", op->id, op->name);
}
static void o_desc(void *d, struct wl_output *o, const char *s) { (void)d; (void)o; (void)s; }
static const struct wl_output_listener output_l = { o_geometry, o_mode, o_done, o_scale, o_name, o_desc };

static void s_enter(void *d, struct wl_surface *s, struct wl_output *o) {
    (void)s;
    out("enter %s %s", (const char *)d, output_name(o));
}
static void s_leave(void *d, struct wl_surface *s, struct wl_output *o) {
    (void)s;
    out("leave %s %s", (const char *)d, output_name(o));
}
static void s_scale(void *d, struct wl_surface *s, int32_t f) { (void)d; (void)s; (void)f; }
static void s_transform(void *d, struct wl_surface *s, uint32_t t) { (void)d; (void)s; (void)t; }
static const struct wl_surface_listener surface_l = { s_enter, s_leave, s_scale, s_transform };

static void n_idled(void *d, struct ext_idle_notification_v1 *n) { (void)n; out("idled %d", (int)(intptr_t)d); }
static void n_resumed(void *d, struct ext_idle_notification_v1 *n) { (void)n; out("resumed %d", (int)(intptr_t)d); }
static const struct ext_idle_notification_v1_listener note_l = { n_idled, n_resumed };

static void wm_ping(void *d, struct xdg_wm_base *b, uint32_t serial) { (void)d; xdg_wm_base_pong(b, serial); }
static const struct xdg_wm_base_listener wm_l = { wm_ping };

static void draw(void) {
    struct wl_buffer *sb = solid(50, 50, 0xffff0000);
    wl_surface_attach(sub_surf, sb, 0, 0);
    wl_surface_commit(sub_surf);
    struct wl_buffer *b = solid(top_w, top_h, 0xff3060a0);
    wl_surface_attach(main_surf, b, 0, 0);
    wl_surface_damage_buffer(main_surf, 0, 0, top_w, top_h);
    wl_surface_commit(main_surf);
}

static void x_configure(void *d, struct xdg_surface *x, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(x, serial);
    draw();
    if (!ready) { ready = true; out("ready"); }
}
static const struct xdg_surface_listener xdg_l = { x_configure };

static void t_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
    (void)d; (void)t; (void)st;
    if (w > 0) top_w = w;
    if (h > 0) top_h = h;
}
static void t_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; running = false; }
static void t_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void t_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener top_l = { t_configure, t_close, t_bounds, t_caps };

static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
    (void)d;
    if (strcmp(iface, wl_compositor_interface.name) == 0)
        compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
    else if (strcmp(iface, wl_subcompositor_interface.name) == 0)
        subcompositor = wl_registry_bind(r, name, &wl_subcompositor_interface, 1);
    else if (strcmp(iface, wl_shm_interface.name) == 0)
        shm = wl_registry_bind(r, name, &wl_shm_interface, 1);
    else if (strcmp(iface, wl_seat_interface.name) == 0 && !seat)
        seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
    else if (strcmp(iface, xdg_wm_base_interface.name) == 0) {
        wm_base = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(wm_base, &wm_l, NULL);
    } else if (strcmp(iface, ext_idle_notifier_v1_interface.name) == 0) {
        notifier_ver = ver < 2 ? ver : 2;
        notifier = wl_registry_bind(r, name, &ext_idle_notifier_v1_interface, notifier_ver);
    } else if (strcmp(iface, zwp_idle_inhibit_manager_v1_interface.name) == 0)
        inhibit_mgr = wl_registry_bind(r, name, &zwp_idle_inhibit_manager_v1_interface, 1);
    else if (strcmp(iface, zwlr_virtual_pointer_manager_v1_interface.name) == 0)
        vptr_mgr = wl_registry_bind(r, name, &zwlr_virtual_pointer_manager_v1_interface, 1);
    else if (strcmp(iface, wl_output_interface.name) == 0 && ver >= 4) {
        for (int i = 0; i < MAXO; i++) {
            if (outputs[i].used) continue;
            outputs[i] = (struct output){ .used = true, .id = name };
            outputs[i].wl = wl_registry_bind(r, name, &wl_output_interface, 4);
            wl_output_add_listener(outputs[i].wl, &output_l, &outputs[i]);
            break;
        }
    }
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t name) {
    (void)d; (void)r;
    for (int i = 0; i < MAXO; i++) {
        if (!outputs[i].used || outputs[i].id != name) continue;
        out("gone %u", name);
        wl_output_release(outputs[i].wl);
        outputs[i].used = false;
    }
}
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

static uint32_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
}

static void command(struct wl_display *dpy, char *line) {
    int k, ms, obey, n;
    if (strcmp(line, "inhibit") == 0) {
        if (!inhibit_mgr) { out("error no idle inhibit manager"); return; }
        if (!inhibitor) inhibitor = zwp_idle_inhibit_manager_v1_create_inhibitor(inhibit_mgr, main_surf);
    } else if (strcmp(line, "uninhibit") == 0) {
        if (inhibitor) zwp_idle_inhibitor_v1_destroy(inhibitor);
        inhibitor = NULL;
    } else if (sscanf(line, "notify %d %d %d", &k, &ms, &obey) == 3 && k >= 0 && k < MAXN) {
        if (!notifier) { out("error no idle notifier"); return; }
        if (notes[k]) ext_idle_notification_v1_destroy(notes[k]);
        if (obey || notifier_ver < 2)
            notes[k] = ext_idle_notifier_v1_get_idle_notification(notifier, ms, seat);
        else
            notes[k] = ext_idle_notifier_v1_get_input_idle_notification(notifier, ms, seat);
        ext_idle_notification_v1_add_listener(notes[k], &note_l, (void *)(intptr_t)k);
    } else if (strcmp(line, "move") == 0) {
        if (!vptr) { out("error no virtual pointer"); return; }
        zwlr_virtual_pointer_v1_motion(vptr, now_ms(), wl_fixed_from_int(1), wl_fixed_from_int(0));
        zwlr_virtual_pointer_v1_frame(vptr);
    } else if (sscanf(line, "sync %d", &n) == 1) {
        wl_display_roundtrip(dpy);
        out("synced %d", n);
    } else if (strcmp(line, "quit") == 0) {
        running = false;
    } else {
        out("error bad command %s", line);
    }
    wl_display_flush(dpy);
}

int main(int argc, char **argv) {
    const char *title = argc > 1 ? argv[1] : "presence";
    struct wl_display *dpy = wl_display_connect(NULL);
    if (!dpy) { fprintf(stderr, "presence_client: cannot connect\n"); return 1; }
    struct wl_registry *reg = wl_display_get_registry(dpy);
    wl_registry_add_listener(reg, &reg_l, NULL);
    wl_display_roundtrip(dpy);
    wl_display_roundtrip(dpy);
    if (!compositor || !subcompositor || !shm || !wm_base) { out("error missing globals"); return 1; }
    if (vptr_mgr && seat) vptr = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(vptr_mgr, seat);

    main_surf = wl_compositor_create_surface(compositor);
    wl_surface_add_listener(main_surf, &surface_l, "main");
    sub_surf = wl_compositor_create_surface(compositor);
    wl_surface_add_listener(sub_surf, &surface_l, "sub");
    struct wl_subsurface *sub = wl_subcompositor_get_subsurface(subcompositor, sub_surf, main_surf);
    wl_subsurface_set_position(sub, 10, 10);
    wl_subsurface_set_desync(sub);
    xdg = xdg_wm_base_get_xdg_surface(wm_base, main_surf);
    xdg_surface_add_listener(xdg, &xdg_l, NULL);
    toplevel = xdg_surface_get_toplevel(xdg);
    xdg_toplevel_add_listener(toplevel, &top_l, NULL);
    xdg_toplevel_set_title(toplevel, title);
    xdg_toplevel_set_app_id(toplevel, title);
    wl_surface_commit(main_surf);
    wl_display_flush(dpy);

    char buf[512];
    size_t len = 0;
    while (running) {
        while (wl_display_prepare_read(dpy) != 0) wl_display_dispatch_pending(dpy);
        wl_display_flush(dpy);
        struct pollfd fds[2] = { { wl_display_get_fd(dpy), POLLIN, 0 }, { 0, POLLIN, 0 } };
        if (poll(fds, 2, -1) < 0) { wl_display_cancel_read(dpy); break; }
        if (fds[0].revents & POLLIN) {
            if (wl_display_read_events(dpy) < 0) break;
        } else {
            wl_display_cancel_read(dpy);
        }
        if (fds[0].revents & (POLLERR | POLLHUP)) break;
        wl_display_dispatch_pending(dpy);
        if (fds[1].revents & (POLLIN | POLLHUP)) {
            ssize_t r = read(0, buf + len, sizeof buf - 1 - len);
            if (r <= 0) break;
            len += (size_t)r;
            char *nl;
            while ((nl = memchr(buf, '\n', len))) {
                *nl = 0;
                command(dpy, buf);
                size_t used = (size_t)(nl - buf) + 1;
                memmove(buf, buf + used, len - used);
                len -= used;
            }
            if (len >= sizeof buf - 1) len = 0;
        }
    }
    wl_display_disconnect(dpy);
    return 0;
}
