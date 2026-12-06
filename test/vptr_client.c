// Drives segel's real pointer path through zwlr_virtual_pointer_v1, the same
// wlr_cursor motion/button/axis handlers a trackpad reaches.
//
// usage: vptr_client CMD...   where CMD is one of
//   move DX DY          relative motion
//   abs X Y W H         absolute motion to (X, Y) in a W x H extent
//   button CODE 1|0     press (1) or release (0) a linux BTN_* code
//   click CODE          press then release
//   sleep MS
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include "wlr-virtual-pointer-unstable-v1-client-protocol.h"

static struct wl_seat *seat;
static struct zwlr_virtual_pointer_manager_v1 *mgr;

static void reg_global(void *data, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
  (void)data;
  if (strcmp(iface, wl_seat_interface.name) == 0 && !seat)
    seat = wl_registry_bind(r, name, &wl_seat_interface, 1);
  else if (strcmp(iface, zwlr_virtual_pointer_manager_v1_interface.name) == 0)
    mgr = wl_registry_bind(r, name, &zwlr_virtual_pointer_manager_v1_interface, ver < 2 ? ver : 2);
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_l = { reg_global, reg_remove };

static uint32_t now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint32_t)(ts.tv_sec * 1000 + ts.tv_nsec / 1000000);
}

int main(int argc, char **argv) {
  struct wl_display *d = wl_display_connect(NULL);
  if (!d) { fprintf(stderr, "vptr_client: cannot connect\n"); return 1; }
  struct wl_registry *r = wl_display_get_registry(d);
  wl_registry_add_listener(r, &reg_l, NULL);
  wl_display_roundtrip(d);
  if (!mgr) { fprintf(stderr, "vptr_client: no zwlr_virtual_pointer_manager_v1\n"); return 1; }
  struct zwlr_virtual_pointer_v1 *p = zwlr_virtual_pointer_manager_v1_create_virtual_pointer(mgr, seat);
  wl_display_roundtrip(d);

  for (int i = 1; i < argc; i++) {
    const char *c = argv[i];
    if (strcmp(c, "move") == 0 && i + 2 < argc) {
      zwlr_virtual_pointer_v1_motion(p, now_ms(), wl_fixed_from_double(atof(argv[i + 1])), wl_fixed_from_double(atof(argv[i + 2])));
      zwlr_virtual_pointer_v1_frame(p);
      i += 2;
    } else if (strcmp(c, "abs") == 0 && i + 4 < argc) {
      zwlr_virtual_pointer_v1_motion_absolute(p, now_ms(), atoi(argv[i + 1]), atoi(argv[i + 2]), atoi(argv[i + 3]), atoi(argv[i + 4]));
      zwlr_virtual_pointer_v1_frame(p);
      i += 4;
    } else if (strcmp(c, "button") == 0 && i + 2 < argc) {
      zwlr_virtual_pointer_v1_button(p, now_ms(), atoi(argv[i + 1]), atoi(argv[i + 2]) ? WL_POINTER_BUTTON_STATE_PRESSED : WL_POINTER_BUTTON_STATE_RELEASED);
      zwlr_virtual_pointer_v1_frame(p);
      i += 2;
    } else if (strcmp(c, "click") == 0 && i + 1 < argc) {
      zwlr_virtual_pointer_v1_button(p, now_ms(), atoi(argv[i + 1]), WL_POINTER_BUTTON_STATE_PRESSED);
      zwlr_virtual_pointer_v1_frame(p);
      wl_display_roundtrip(d);
      zwlr_virtual_pointer_v1_button(p, now_ms(), atoi(argv[i + 1]), WL_POINTER_BUTTON_STATE_RELEASED);
      zwlr_virtual_pointer_v1_frame(p);
      i += 1;
    } else if (strcmp(c, "sleep") == 0 && i + 1 < argc) {
      wl_display_roundtrip(d);
      usleep(atoi(argv[i + 1]) * 1000);
      i += 1;
    } else {
      fprintf(stderr, "vptr_client: bad command %s\n", c);
      return 2;
    }
    wl_display_roundtrip(d);
  }
  zwlr_virtual_pointer_v1_destroy(p);
  wl_display_roundtrip(d);
  wl_display_disconnect(d);
  return 0;
}
