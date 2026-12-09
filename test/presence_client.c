/* A Wayland client for segel's protocol tests (T399: outputs, idle, pointer
 * constraints, shortcut inhibitors, bell, output power): one toplevel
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
 *   move DX DY               virtual pointer motion by DX, DY (default 1 0)
 *   lock | confine X Y W H   a persistent zwp_pointer_constraints_v1 lock, or
 *                            confinement to that rect of the toplevel
 *   unconstrain              destroy it
 *   kbinhibit | unkbinhibit  a zwp_keyboard_shortcuts_inhibitor_v1 on the toplevel
 *   bell                     xdg_system_bell_v1.ring for the toplevel
 *   power NAME 0|1           zwlr_output_power_v1.set_mode off or on for output NAME
 *   ftlactivate TITLE | ftlclose TITLE   ask segel to focus or close the
 *                            toplevel called TITLE (wlr-foreign-toplevel-management)
 *   token | token bare       an xdg-activation token with the last input serial,
 *                            or without a serial
 *   activate TOKEN           xdg_activation_v1.activate the toplevel with TOKEN
 *   quit
 * Writes, one per line:
 *   output ID NAME           wl_output global ID is called NAME
 *   gone ID                  wl_output global ID went away
 *   enter main|sub NAME      wl_surface.enter for that surface
 *   leave main|sub NAME
 *   idled K | resumed K
 *   ready                    the toplevel drew its first configured size
 *   penter SX SY | pleave | pmotion SX SY   wl_pointer on the toplevel (integers)
 *   rel DX DY                relative-pointer-v1 motion (integers, rounded)
 *   locked | unlocked | confined | unconfined
 *   kbactive | kbinactive    the shortcuts inhibitor's state
 *   key CODE 1|0             a wl_keyboard key on the toplevel
 *   power NAME MODE | powerfailed NAME   the output's power mode, or failed
 *   ftl TITLE ACTIVATED OUTPUTS   a wlr foreign toplevel's state at each done
 *   ftlclosed TITLE
 *   ext TITLE APPID | extclosed TITLE    ext-foreign-toplevel-list handles
 *   token TOKEN              the token's done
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
#include "relative-pointer-unstable-v1-client-protocol.h"
#include "pointer-constraints-unstable-v1-client-protocol.h"
#include "keyboard-shortcuts-inhibit-unstable-v1-client-protocol.h"
#include "xdg-system-bell-v1-client-protocol.h"
#include "wlr-output-power-management-unstable-v1-client-protocol.h"
#include "wlr-foreign-toplevel-management-unstable-v1-client-protocol.h"
#include "ext-foreign-toplevel-list-v1-client-protocol.h"
#include "xdg-activation-v1-client-protocol.h"
#include <math.h>

#define MAXO 16
#define MAXN 8

struct output {
    bool used;
    uint32_t id;
    struct wl_output *wl;
    char name[64];
    struct zwlr_output_power_v1 *power;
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
static struct zwp_relative_pointer_manager_v1 *rel_mgr;
static struct zwp_pointer_constraints_v1 *pc_mgr;
static struct zwp_keyboard_shortcuts_inhibit_manager_v1 *kbi_mgr;
static struct xdg_system_bell_v1 *bell;
static struct zwlr_output_power_manager_v1 *power_mgr;

#define MAXT 16
struct ftl {
    bool used;
    struct zwlr_foreign_toplevel_handle_v1 *h;
    char title[128];
    bool activated;
    int outputs;
};
static struct ftl ftls[MAXT];
struct extl {
    bool used;
    struct ext_foreign_toplevel_handle_v1 *h;
    char title[128], app_id[128];
};
static struct extl extls[MAXT];
static struct wl_pointer *pointer;
static struct xdg_activation_v1 *activation;
static uint32_t last_serial;
static struct wl_keyboard *keyboard;
static struct zwp_locked_pointer_v1 *locked;
static struct zwp_confined_pointer_v1 *confined;
static struct zwp_keyboard_shortcuts_inhibitor_v1 *kbinh;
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

static void p_enter(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; last_serial = s;
    if (sf == main_surf) out("penter %d %d", wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void p_leave(void *d, struct wl_pointer *p, uint32_t s, struct wl_surface *sf) { (void)d; (void)p; (void)s; if (sf == main_surf) out("pleave"); }
static void p_motion(void *d, struct wl_pointer *p, uint32_t t, wl_fixed_t x, wl_fixed_t y) {
    (void)d; (void)p; (void)t;
    out("pmotion %d %d", wl_fixed_to_int(x), wl_fixed_to_int(y));
}
static void p_button(void *d, struct wl_pointer *p, uint32_t s, uint32_t t, uint32_t b, uint32_t st) { (void)d; (void)p; (void)s; (void)t; (void)b; (void)st; }
static void p_axis(void *d, struct wl_pointer *p, uint32_t t, uint32_t a, wl_fixed_t v) { (void)d; (void)p; (void)t; (void)a; (void)v; }
static const struct wl_pointer_listener pointer_l = { p_enter, p_leave, p_motion, p_button, p_axis };

static void r_motion(void *d, struct zwp_relative_pointer_v1 *r, uint32_t hi, uint32_t lo, wl_fixed_t dx, wl_fixed_t dy, wl_fixed_t ux, wl_fixed_t uy) {
    (void)d; (void)r; (void)hi; (void)lo; (void)ux; (void)uy;
    out("rel %ld %ld", lround(wl_fixed_to_double(dx)), lround(wl_fixed_to_double(dy)));
}
static const struct zwp_relative_pointer_v1_listener rel_l = { r_motion };

static void l_locked(void *d, struct zwp_locked_pointer_v1 *l) { (void)d; (void)l; out("locked"); }
static void l_unlocked(void *d, struct zwp_locked_pointer_v1 *l) { (void)d; (void)l; out("unlocked"); }
static const struct zwp_locked_pointer_v1_listener locked_l = { l_locked, l_unlocked };
static void c_confined(void *d, struct zwp_confined_pointer_v1 *c) { (void)d; (void)c; out("confined"); }
static void c_unconfined(void *d, struct zwp_confined_pointer_v1 *c) { (void)d; (void)c; out("unconfined"); }
static const struct zwp_confined_pointer_v1_listener confined_l = { c_confined, c_unconfined };

static void k_active(void *d, struct zwp_keyboard_shortcuts_inhibitor_v1 *k) { (void)d; (void)k; out("kbactive"); }
static void k_inactive(void *d, struct zwp_keyboard_shortcuts_inhibitor_v1 *k) { (void)d; (void)k; out("kbinactive"); }
static const struct zwp_keyboard_shortcuts_inhibitor_v1_listener kbinh_l = { k_active, k_inactive };

static void kb_keymap(void *d, struct wl_keyboard *k, uint32_t f, int32_t fd, uint32_t sz) { (void)d; (void)k; (void)f; (void)sz; close(fd); }
static void kb_enter(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf, struct wl_array *keys) { (void)d; (void)k; last_serial = s; (void)sf; (void)keys; }
static void kb_leave(void *d, struct wl_keyboard *k, uint32_t s, struct wl_surface *sf) { (void)d; (void)k; (void)s; (void)sf; }
static void kb_key(void *d, struct wl_keyboard *k, uint32_t s, uint32_t t, uint32_t key, uint32_t st) { (void)d; (void)k; last_serial = s; (void)t; out("key %u %u", key, st); }
static void kb_mods(void *d, struct wl_keyboard *k, uint32_t s, uint32_t a, uint32_t b, uint32_t c2, uint32_t g) { (void)d; (void)k; (void)s; (void)a; (void)b; (void)c2; (void)g; }
static void kb_repeat(void *d, struct wl_keyboard *k, int32_t r, int32_t dl) { (void)d; (void)k; (void)r; (void)dl; }
static const struct wl_keyboard_listener keyboard_l = { kb_keymap, kb_enter, kb_leave, kb_key, kb_mods, kb_repeat };

static void t_done(void *d, struct xdg_activation_token_v1 *t, const char *tok) { (void)d; out("token %s", tok); xdg_activation_token_v1_destroy(t); }
static const struct xdg_activation_token_v1_listener token_l = { t_done };

static void pw_mode(void *d, struct zwlr_output_power_v1 *p, uint32_t mode) { (void)p; out("power %s %u", ((struct output *)d)->name, mode); }
static void pw_failed(void *d, struct zwlr_output_power_v1 *p) {
    struct output *o = d;
    out("powerfailed %s", o->name);
    zwlr_output_power_v1_destroy(p);
    o->power = NULL;
}
static const struct zwlr_output_power_v1_listener power_l = { pw_mode, pw_failed };

/* Take the pointer and keyboard once the seat has them (wlroots refuses
 * get_keyboard on a seat that never had a keyboard). */
static void seat_caps(void *d, struct wl_seat *s, uint32_t caps) {
    (void)d;
    if ((caps & WL_SEAT_CAPABILITY_POINTER) && !pointer) {
        pointer = wl_seat_get_pointer(s);
        wl_pointer_add_listener(pointer, &pointer_l, NULL);
        if (rel_mgr) {
            struct zwp_relative_pointer_v1 *rp = zwp_relative_pointer_manager_v1_get_relative_pointer(rel_mgr, pointer);
            zwp_relative_pointer_v1_add_listener(rp, &rel_l, NULL);
        }
    }
    if ((caps & WL_SEAT_CAPABILITY_KEYBOARD) && !keyboard) {
        keyboard = wl_seat_get_keyboard(s);
        wl_keyboard_add_listener(keyboard, &keyboard_l, NULL);
    }
}
static void seat_name(void *d, struct wl_seat *s, const char *n) { (void)d; (void)s; (void)n; }
static const struct wl_seat_listener seat_l = { seat_caps, seat_name };

static void ft_title(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, const char *t) { (void)h; snprintf(((struct ftl *)d)->title, 128, "%s", t); }
static void ft_app_id(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, const char *a) { (void)d; (void)h; (void)a; }
static void ft_out_enter(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, struct wl_output *o) { (void)h; (void)o; ((struct ftl *)d)->outputs++; }
static void ft_out_leave(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, struct wl_output *o) { (void)h; (void)o; ((struct ftl *)d)->outputs--; }
static void ft_state(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, struct wl_array *st) {
    (void)h;
    struct ftl *f = d;
    f->activated = false;
    uint32_t *s;
    wl_array_for_each(s, st) if (*s == ZWLR_FOREIGN_TOPLEVEL_HANDLE_V1_STATE_ACTIVATED) f->activated = true;
}
static void ft_done(void *d, struct zwlr_foreign_toplevel_handle_v1 *h) { (void)h; struct ftl *f = d; out("ftl %s %d %d", f->title, f->activated, f->outputs); }
static void ft_closed(void *d, struct zwlr_foreign_toplevel_handle_v1 *h) {
    struct ftl *f = d;
    out("ftlclosed %s", f->title);
    zwlr_foreign_toplevel_handle_v1_destroy(h);
    f->used = false;
}
static void ft_parent(void *d, struct zwlr_foreign_toplevel_handle_v1 *h, struct zwlr_foreign_toplevel_handle_v1 *p) { (void)d; (void)h; (void)p; }
static const struct zwlr_foreign_toplevel_handle_v1_listener ftl_l = { ft_title, ft_app_id, ft_out_enter, ft_out_leave, ft_state, ft_done, ft_closed, ft_parent };
static void fm_toplevel(void *d, struct zwlr_foreign_toplevel_manager_v1 *m, struct zwlr_foreign_toplevel_handle_v1 *h) {
    (void)d; (void)m;
    for (int i = 0; i < MAXT; i++) {
        if (ftls[i].used) continue;
        ftls[i] = (struct ftl){ .used = true, .h = h };
        zwlr_foreign_toplevel_handle_v1_add_listener(h, &ftl_l, &ftls[i]);
        return;
    }
}
static void fm_finished(void *d, struct zwlr_foreign_toplevel_manager_v1 *m) { (void)d; (void)m; }
static const struct zwlr_foreign_toplevel_manager_v1_listener ftm_l = { fm_toplevel, fm_finished };

static void ex_closed(void *d, struct ext_foreign_toplevel_handle_v1 *h) { struct extl *e = d; out("extclosed %s", e->title); ext_foreign_toplevel_handle_v1_destroy(h); e->used = false; }
static void ex_done(void *d, struct ext_foreign_toplevel_handle_v1 *h) { (void)h; struct extl *e = d; out("ext %s %s", e->title, e->app_id); }
static void ex_title(void *d, struct ext_foreign_toplevel_handle_v1 *h, const char *t) { (void)h; snprintf(((struct extl *)d)->title, 128, "%s", t); }
static void ex_app_id(void *d, struct ext_foreign_toplevel_handle_v1 *h, const char *a) { (void)h; snprintf(((struct extl *)d)->app_id, 128, "%s", a); }
static void ex_ident(void *d, struct ext_foreign_toplevel_handle_v1 *h, const char *i) { (void)d; (void)h; (void)i; }
static const struct ext_foreign_toplevel_handle_v1_listener ext_l = { ex_closed, ex_done, ex_title, ex_app_id, ex_ident };
static void el_toplevel(void *d, struct ext_foreign_toplevel_list_v1 *l, struct ext_foreign_toplevel_handle_v1 *h) {
    (void)d; (void)l;
    for (int i = 0; i < MAXT; i++) {
        if (extls[i].used) continue;
        extls[i] = (struct extl){ .used = true, .h = h };
        ext_foreign_toplevel_handle_v1_add_listener(h, &ext_l, &extls[i]);
        return;
    }
}
static void el_finished(void *d, struct ext_foreign_toplevel_list_v1 *l) { (void)d; (void)l; }
static const struct ext_foreign_toplevel_list_v1_listener extlist_l = { el_toplevel, el_finished };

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
    {
        seat = wl_registry_bind(r, name, &wl_seat_interface, ver < 4 ? ver : 4);
        wl_seat_add_listener(seat, &seat_l, NULL);
    }
    else if (strcmp(iface, zwp_relative_pointer_manager_v1_interface.name) == 0)
        rel_mgr = wl_registry_bind(r, name, &zwp_relative_pointer_manager_v1_interface, 1);
    else if (strcmp(iface, zwp_pointer_constraints_v1_interface.name) == 0)
        pc_mgr = wl_registry_bind(r, name, &zwp_pointer_constraints_v1_interface, 1);
    else if (strcmp(iface, zwp_keyboard_shortcuts_inhibit_manager_v1_interface.name) == 0)
        kbi_mgr = wl_registry_bind(r, name, &zwp_keyboard_shortcuts_inhibit_manager_v1_interface, 1);
    else if (strcmp(iface, zwlr_foreign_toplevel_manager_v1_interface.name) == 0) {
        struct zwlr_foreign_toplevel_manager_v1 *m = wl_registry_bind(r, name, &zwlr_foreign_toplevel_manager_v1_interface, 3);
        zwlr_foreign_toplevel_manager_v1_add_listener(m, &ftm_l, NULL);
    } else if (strcmp(iface, ext_foreign_toplevel_list_v1_interface.name) == 0) {
        struct ext_foreign_toplevel_list_v1 *l = wl_registry_bind(r, name, &ext_foreign_toplevel_list_v1_interface, 1);
        ext_foreign_toplevel_list_v1_add_listener(l, &extlist_l, NULL);
    } else if (strcmp(iface, xdg_activation_v1_interface.name) == 0)
        activation = wl_registry_bind(r, name, &xdg_activation_v1_interface, 1);
    else if (strcmp(iface, zwlr_output_power_manager_v1_interface.name) == 0)
        power_mgr = wl_registry_bind(r, name, &zwlr_output_power_manager_v1_interface, 1);
    else if (strcmp(iface, xdg_system_bell_v1_interface.name) == 0)
        bell = wl_registry_bind(r, name, &xdg_system_bell_v1_interface, 1);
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
        if (outputs[i].power) zwlr_output_power_v1_destroy(outputs[i].power);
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
    int k, ms, obey, n, x, y, w, h;
    double fx, fy;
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
    } else if (strncmp(line, "move", 4) == 0) {
        if (!vptr) { out("error no virtual pointer"); return; }
        if (sscanf(line, "move %lf %lf", &fx, &fy) != 2) { fx = 1; fy = 0; }
        zwlr_virtual_pointer_v1_motion(vptr, now_ms(), wl_fixed_from_double(fx), wl_fixed_from_double(fy));
        zwlr_virtual_pointer_v1_frame(vptr);
    } else if (strcmp(line, "lock") == 0) {
        if (!pc_mgr || !pointer) { out("error no pointer constraints"); return; }
        locked = zwp_pointer_constraints_v1_lock_pointer(pc_mgr, main_surf, pointer, NULL, ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
        zwp_locked_pointer_v1_add_listener(locked, &locked_l, NULL);
    } else if (sscanf(line, "confine %d %d %d %d", &x, &y, &w, &h) == 4) {
        if (!pc_mgr || !pointer) { out("error no pointer constraints"); return; }
        struct wl_region *rg = wl_compositor_create_region(compositor);
        wl_region_add(rg, x, y, w, h);
        confined = zwp_pointer_constraints_v1_confine_pointer(pc_mgr, main_surf, pointer, rg, ZWP_POINTER_CONSTRAINTS_V1_LIFETIME_PERSISTENT);
        wl_region_destroy(rg);
        zwp_confined_pointer_v1_add_listener(confined, &confined_l, NULL);
    } else if (strcmp(line, "unconstrain") == 0) {
        if (locked) zwp_locked_pointer_v1_destroy(locked);
        if (confined) zwp_confined_pointer_v1_destroy(confined);
        locked = NULL;
        confined = NULL;
    } else if (strcmp(line, "kbinhibit") == 0) {
        if (!kbi_mgr) { out("error no shortcuts inhibit manager"); return; }
        if (!kbinh) {
            kbinh = zwp_keyboard_shortcuts_inhibit_manager_v1_inhibit_shortcuts(kbi_mgr, main_surf, seat);
            zwp_keyboard_shortcuts_inhibitor_v1_add_listener(kbinh, &kbinh_l, NULL);
        }
    } else if (strcmp(line, "unkbinhibit") == 0) {
        if (kbinh) zwp_keyboard_shortcuts_inhibitor_v1_destroy(kbinh);
        kbinh = NULL;
    } else if (strncmp(line, "power ", 6) == 0) {
        char nm[64];
        int mode;
        if (!power_mgr || sscanf(line, "power %63s %d", nm, &mode) != 2) { out("error power"); return; }
        for (int i = 0; i < MAXO; i++) {
            if (!outputs[i].used || strcmp(outputs[i].name, nm) != 0) continue;
            if (!outputs[i].power) {
                outputs[i].power = zwlr_output_power_manager_v1_get_output_power(power_mgr, outputs[i].wl);
                zwlr_output_power_v1_add_listener(outputs[i].power, &power_l, &outputs[i]);
            }
            zwlr_output_power_v1_set_mode(outputs[i].power, mode ? ZWLR_OUTPUT_POWER_V1_MODE_ON : ZWLR_OUTPUT_POWER_V1_MODE_OFF);
        }
    } else if (strncmp(line, "ftlactivate ", 12) == 0 || strncmp(line, "ftlclose ", 9) == 0) {
        bool act = line[3] == 'a';
        const char *t = line + (act ? 12 : 9);
        for (int i = 0; i < MAXT; i++) {
            if (!ftls[i].used || strcmp(ftls[i].title, t) != 0) continue;
            if (act) zwlr_foreign_toplevel_handle_v1_activate(ftls[i].h, seat);
            else zwlr_foreign_toplevel_handle_v1_close(ftls[i].h);
        }
    } else if (strcmp(line, "token") == 0 || strcmp(line, "token bare") == 0) {
        if (!activation) { out("error no xdg-activation"); return; }
        struct xdg_activation_token_v1 *t = xdg_activation_v1_get_activation_token(activation);
        xdg_activation_token_v1_add_listener(t, &token_l, NULL);
        if (line[5] == '\0') xdg_activation_token_v1_set_serial(t, last_serial, seat);
        xdg_activation_token_v1_set_surface(t, main_surf);
        xdg_activation_token_v1_commit(t);
    } else if (strncmp(line, "activate ", 9) == 0) {
        if (activation) xdg_activation_v1_activate(activation, line + 9, main_surf);
    } else if (strcmp(line, "bell") == 0) {
        if (!bell) { out("error no system bell"); return; }
        xdg_system_bell_v1_ring(bell, main_surf);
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
