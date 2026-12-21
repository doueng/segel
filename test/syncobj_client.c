/* An explicit-sync Wayland client for segel's T420 gate (test/syncobj_e2e.bb).
 *
 * It renders with GLES into gbm dma-bufs and hands segel the GPU fence as a
 * wp_linux_drm_syncobj_v1 acquire point, as Mesa's Vulkan WSI does for oilfm
 * or Zed, so it never waits for its own GPU work before committing:
 *
 *   1. buffer A cleared red and finished, acquire point 1 signalled on the CPU;
 *   2. buffer B cleared blue and finished, then painted green after a slow
 *      compute pass (ITERATIONS per invocation), committed at once with the
 *      GPU fence as acquire point 3.
 *
 * A compositor must not sample buffer B before acquire point 3 signals. Mesa's
 * GL driver also attaches an implicit fence to the shared dma-buf, so B shows
 * green even in a compositor that ignores the acquire point; Vulkan's WSI
 * attaches none, and there the buffer showed half-drawn. The gate therefore
 * checks that A, the only red buffer, is still shown while the shader runs.
 *
 * Usage: syncobj_client [ITERATIONS]   (default 200000)
 * Prints one line per step on stdout, and waits for a line on stdin (go)
 * between the two buffers:
 *   device MAJ:MIN size WxH
 *   red shown
 *   green committed
 *   green done MS      (the shader's time after the commit, measured on the CPU)
 *   error ...
 */
#define _GNU_SOURCE
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl31.h>
#include <GLES2/gl2ext.h>
#include <drm_fourcc.h>
#include <fcntl.h>
#include <gbm.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>
#include <wayland-client.h>
#include <xf86drm.h>
#include "xdg-shell-client-protocol.h"
#include "linux-dmabuf-v1-client-protocol.h"
#include "linux-drm-syncobj-v1-client-protocol.h"

static PFNEGLCREATEIMAGEKHRPROC eglCreateImageKHR_;
static PFNEGLCREATESYNCKHRPROC eglCreateSyncKHR_;
static PFNEGLDUPNATIVEFENCEFDANDROIDPROC eglDupNativeFenceFDANDROID_;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC glEGLImageTargetTexture2DOES_;

struct buf {
    struct gbm_bo *bo;
    EGLImageKHR image;
    GLuint tex, fbo;
    struct wl_buffer *wl;
};

struct app {
    struct wl_display *display;
    struct wl_compositor *compositor;
    struct xdg_wm_base *wm_base;
    struct zwp_linux_dmabuf_v1 *dmabuf;
    struct wp_linux_drm_syncobj_manager_v1 *syncobj;
    struct wl_surface *surface;
    struct xdg_surface *xdg_surface;
    struct xdg_toplevel *toplevel;
    struct wp_linux_drm_syncobj_surface_v1 *sync_surface;
    struct wp_linux_drm_syncobj_timeline_v1 *timeline;
    dev_t main_dev;
    bool feedback_done, configured, frame_done;
    int width, height;
    int drm_fd;
    uint32_t tl_handle;
    struct gbm_device *gbm;
    EGLDisplay egl;
    struct buf a, b;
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

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

/* Default dma-buf feedback: only the main device matters here. */
static void fb_done(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)f; ((struct app *)d)->feedback_done = true; }
static void fb_format_table(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, int32_t fd, uint32_t size) { (void)d; (void)f; (void)size; close(fd); }
static void fb_main_device(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *dev) {
    (void)f;
    if (dev->size == sizeof(dev_t)) memcpy(&((struct app *)d)->main_dev, dev->data, sizeof(dev_t));
}
static void fb_tranche_done(void *d, struct zwp_linux_dmabuf_feedback_v1 *f) { (void)d; (void)f; }
static void fb_tranche_target_device(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; (void)a; }
static void fb_tranche_formats(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, struct wl_array *a) { (void)d; (void)f; (void)a; }
static void fb_tranche_flags(void *d, struct zwp_linux_dmabuf_feedback_v1 *f, uint32_t fl) { (void)d; (void)f; (void)fl; }
static const struct zwp_linux_dmabuf_feedback_v1_listener feedback_listener = {
    .done = fb_done, .format_table = fb_format_table, .main_device = fb_main_device,
    .tranche_done = fb_tranche_done, .tranche_target_device = fb_tranche_target_device,
    .tranche_formats = fb_tranche_formats, .tranche_flags = fb_tranche_flags,
};

static void wm_ping(void *d, struct xdg_wm_base *wm, uint32_t serial) { (void)d; xdg_wm_base_pong(wm, serial); }
static const struct xdg_wm_base_listener wm_listener = { .ping = wm_ping };

static void xs_configure(void *d, struct xdg_surface *s, uint32_t serial) {
    xdg_surface_ack_configure(s, serial);
    ((struct app *)d)->configured = true;
}
static const struct xdg_surface_listener xs_listener = { .configure = xs_configure };

static void tl_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
    (void)t; (void)st;
    struct app *a = d;
    if (w > 0 && h > 0) { a->width = w; a->height = h; }
}
static void tl_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; exit(0); }
static void tl_bounds(void *d, struct xdg_toplevel *t, int32_t w, int32_t h) { (void)d; (void)t; (void)w; (void)h; }
static void tl_caps(void *d, struct xdg_toplevel *t, struct wl_array *c) { (void)d; (void)t; (void)c; }
static const struct xdg_toplevel_listener tl_listener = {
    .configure = tl_configure, .close = tl_close, .configure_bounds = tl_bounds, .wm_capabilities = tl_caps,
};

static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
    struct app *a = d;
    if (!strcmp(iface, wl_compositor_interface.name))
        a->compositor = wl_registry_bind(r, name, &wl_compositor_interface, 4);
    else if (!strcmp(iface, xdg_wm_base_interface.name)) {
        a->wm_base = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
        xdg_wm_base_add_listener(a->wm_base, &wm_listener, a);
    } else if (!strcmp(iface, zwp_linux_dmabuf_v1_interface.name) && ver >= 4)
        a->dmabuf = wl_registry_bind(r, name, &zwp_linux_dmabuf_v1_interface, 4);
    else if (!strcmp(iface, wp_linux_drm_syncobj_manager_v1_interface.name))
        a->syncobj = wl_registry_bind(r, name, &wp_linux_drm_syncobj_manager_v1_interface, 1);
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_listener = { .global = reg_global, .global_remove = reg_remove };

static void frame_cb(void *d, struct wl_callback *cb, uint32_t t) {
    (void)t;
    wl_callback_destroy(cb);
    ((struct app *)d)->frame_done = true;
}
static const struct wl_callback_listener frame_listener = { .done = frame_cb };

static void die(const char *what) {
    say("error %s", what);
    exit(2);
}

static bool make_buf(struct app *a, struct buf *b) {
    b->bo = gbm_bo_create(a->gbm, a->width, a->height, GBM_FORMAT_XRGB8888, GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR);
    if (!b->bo) return false;
    int fd = gbm_bo_get_fd(b->bo);
    uint32_t stride = gbm_bo_get_stride(b->bo), offset = gbm_bo_get_offset(b->bo, 0);
    uint64_t mod = gbm_bo_get_modifier(b->bo);
    EGLint attrs[] = {
        EGL_WIDTH, a->width, EGL_HEIGHT, a->height, EGL_LINUX_DRM_FOURCC_EXT, DRM_FORMAT_XRGB8888,
        EGL_DMA_BUF_PLANE0_FD_EXT, fd, EGL_DMA_BUF_PLANE0_OFFSET_EXT, (EGLint)offset,
        EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)stride,
        EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, (EGLint)(mod & 0xffffffff),
        EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, (EGLint)(mod >> 32), EGL_NONE,
    };
    b->image = eglCreateImageKHR_(a->egl, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
    if (b->image == EGL_NO_IMAGE_KHR) { close(fd); return false; }
    glGenTextures(1, &b->tex);
    glBindTexture(GL_TEXTURE_2D, b->tex);
    glEGLImageTargetTexture2DOES_(GL_TEXTURE_2D, b->image);
    glGenFramebuffers(1, &b->fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, b->fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, b->tex, 0);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { close(fd); return false; }
    struct zwp_linux_buffer_params_v1 *p = zwp_linux_dmabuf_v1_create_params(a->dmabuf);
    zwp_linux_buffer_params_v1_add(p, fd, 0, offset, stride, (uint32_t)(mod >> 32), (uint32_t)(mod & 0xffffffff));
    b->wl = zwp_linux_buffer_params_v1_create_immed(p, a->width, a->height, DRM_FORMAT_XRGB8888, 0);
    zwp_linux_buffer_params_v1_destroy(p);
    close(fd);
    return b->wl != NULL;
}

static GLuint compile(GLenum kind, const char *src) {
    GLuint s = glCreateShader(kind);
    glShaderSource(s, 1, &src, NULL);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) die("shader compile");
    return s;
}

static GLuint link_program(GLuint a, GLuint b) {
    GLuint prog = glCreateProgram();
    glAttachShader(prog, a);
    if (b) glAttachShader(prog, b);
    glLinkProgram(prog);
    GLint ok = 0;
    glGetProgramiv(prog, GL_LINK_STATUS, &ok);
    if (!ok) die("shader link");
    return prog;
}

/* The slow part is a compute pass (ITERATIONS rounds per invocation that the
 * compiler cannot drop) writing a 256x256 R32F texture; the green paint
 * samples it, so it waits for the compute pass, as a Vulkan frame's render
 * pass waits for its uploads and copies. */
static GLuint slow_compute_program(void) {
    const char *cs = "#version 310 es\nlayout(local_size_x = 8, local_size_y = 8) in;\n"
        "layout(r32f, binding = 0) writeonly uniform highp image2D busy;\nuniform int n;\n"
        "void main() { highp float v = float(gl_GlobalInvocationID.x) * 0.001 + float(gl_GlobalInvocationID.y);"
        " for (int i = 0; i < n; i++) v = fract(sin(v * 12.9898 + float(i)) * 43758.5453);"
        " imageStore(busy, ivec2(gl_GlobalInvocationID.xy), vec4(v)); }\n";
    return link_program(compile(GL_COMPUTE_SHADER, cs), 0);
}

static GLuint green_program(void) {
    const char *vs = "#version 300 es\n"
        "void main() { vec2 p = vec2(float((gl_VertexID & 1) * 4 - 1), float((gl_VertexID >> 1) * 4 - 1));"
        " gl_Position = vec4(p, 0.0, 1.0); }\n";
    const char *fs = "#version 300 es\nprecision highp float;\nuniform sampler2D busy;\nout vec4 colour;\n"
        "void main() { float v = texelFetch(busy, ivec2(gl_FragCoord.xy) & 255, 0).r;"
        " colour = vec4(0.0, 1.0, v * 1e-6, 1.0); }\n";
    return link_program(compile(GL_VERTEX_SHADER, vs), compile(GL_FRAGMENT_SHADER, fs));
}

static void present(struct app *a, struct buf *b, uint64_t acquire) {
    wp_linux_drm_syncobj_surface_v1_set_acquire_point(a->sync_surface, a->timeline, (uint32_t)(acquire >> 32), (uint32_t)acquire);
    wp_linux_drm_syncobj_surface_v1_set_release_point(a->sync_surface, a->timeline, (uint32_t)((acquire + 1) >> 32), (uint32_t)(acquire + 1));
    struct wl_callback *cb = wl_surface_frame(a->surface);
    a->frame_done = false;
    wl_callback_add_listener(cb, &frame_listener, a);
    wl_surface_attach(a->surface, b->wl, 0, 0);
    wl_surface_damage_buffer(a->surface, 0, 0, a->width, a->height);
    wl_surface_commit(a->surface);
    wl_display_flush(a->display);
}

int main(int argc, char **argv) {
    int iterations = argc > 1 ? atoi(argv[1]) : 200000;
    struct app a = { .width = 800, .height = 600 };
    a.display = wl_display_connect(NULL);
    if (!a.display) die("no Wayland display");
    struct wl_registry *reg = wl_display_get_registry(a.display);
    wl_registry_add_listener(reg, &reg_listener, &a);
    wl_display_roundtrip(a.display);
    if (!a.compositor || !a.wm_base || !a.dmabuf) die("missing wl_compositor, xdg_wm_base or zwp_linux_dmabuf_v1 v4");
    if (!a.syncobj) die("no wp_linux_drm_syncobj_manager_v1 (the compositor does not offer explicit sync)");

    struct zwp_linux_dmabuf_feedback_v1 *fb = zwp_linux_dmabuf_v1_get_default_feedback(a.dmabuf);
    zwp_linux_dmabuf_feedback_v1_add_listener(fb, &feedback_listener, &a);
    while (!a.feedback_done && wl_display_dispatch(a.display) != -1) {}
    drmDevicePtr dev = NULL;
    if (drmGetDeviceFromDevId(a.main_dev, 0, &dev) != 0 || !(dev->available_nodes & (1 << DRM_NODE_RENDER)))
        die("no render node for the main device");
    a.drm_fd = open(dev->nodes[DRM_NODE_RENDER], O_RDWR | O_CLOEXEC);
    drmFreeDevice(&dev);
    if (a.drm_fd < 0) die("cannot open the render node");

    a.gbm = gbm_create_device(a.drm_fd);
    a.egl = eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, a.gbm, NULL);
    if (a.egl == EGL_NO_DISPLAY || !eglInitialize(a.egl, NULL, NULL)) die("EGL on gbm");
    eglCreateImageKHR_ = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    eglCreateSyncKHR_ = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
    eglDupNativeFenceFDANDROID_ = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)eglGetProcAddress("eglDupNativeFenceFDANDROID");
    glEGLImageTargetTexture2DOES_ = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
    if (!eglCreateImageKHR_ || !eglCreateSyncKHR_ || !eglDupNativeFenceFDANDROID_ || !glEGLImageTargetTexture2DOES_)
        die("EGL_KHR_image_base, EGL_ANDROID_native_fence_sync or GL_OES_EGL_image missing");
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLint ctx_attrs[] = { EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE };
    EGLContext ctx = eglCreateContext(a.egl, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, ctx_attrs);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(a.egl, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) die("surfaceless GLES 3 context");

    a.surface = wl_compositor_create_surface(a.compositor);
    a.xdg_surface = xdg_wm_base_get_xdg_surface(a.wm_base, a.surface);
    xdg_surface_add_listener(a.xdg_surface, &xs_listener, &a);
    a.toplevel = xdg_surface_get_toplevel(a.xdg_surface);
    xdg_toplevel_add_listener(a.toplevel, &tl_listener, &a);
    xdg_toplevel_set_title(a.toplevel, "syncobj_client");
    xdg_toplevel_set_app_id(a.toplevel, "syncobj_client");
    a.sync_surface = wp_linux_drm_syncobj_manager_v1_get_surface(a.syncobj, a.surface);
    wl_surface_commit(a.surface);
    while (!a.configured && wl_display_dispatch(a.display) != -1) {}
    say("device %u:%u size %dx%d", major(a.main_dev), minor(a.main_dev), a.width, a.height);

    if (drmSyncobjCreate(a.drm_fd, 0, &a.tl_handle) != 0) die("drmSyncobjCreate");
    int tl_fd = -1;
    if (drmSyncobjHandleToFD(a.drm_fd, a.tl_handle, &tl_fd) != 0) die("drmSyncobjHandleToFD");
    a.timeline = wp_linux_drm_syncobj_manager_v1_import_timeline(a.syncobj, tl_fd);
    close(tl_fd);

    if (!make_buf(&a, &a.a) || !make_buf(&a, &a.b)) die("dma-buf render target");
    GLuint slow = slow_compute_program(), green = green_program();
    GLuint busy = 0;
    glGenTextures(1, &busy);
    glBindTexture(GL_TEXTURE_2D, busy);
    glTexStorage2D(GL_TEXTURE_2D, 1, GL_R32F, 256, 256);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);

    /* 1. Red, finished on the GPU, its point signalled on the CPU. */
    glBindFramebuffer(GL_FRAMEBUFFER, a.a.fbo);
    glViewport(0, 0, a.width, a.height);
    glClearColor(1, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glFinish();
    uint64_t p1 = 1;
    drmSyncobjTimelineSignal(a.drm_fd, &a.tl_handle, &p1, 1);
    present(&a, &a.a, 1);
    while (!a.frame_done && wl_display_dispatch(a.display) != -1) {}
    say("red shown");
    /* The test screenshots the red buffer, then says go. */
    char go[16];
    if (!fgets(go, sizeof go, stdin)) die("stdin closed before go");
    wl_display_roundtrip(a.display);

    /* 2. Buffer B: blue, finished; then green by a slow shader, not waited for. */
    glBindFramebuffer(GL_FRAMEBUFFER, a.b.fbo);
    glClearColor(0, 0, 1, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    glFinish();
    glUseProgram(slow);
    glUniform1i(glGetUniformLocation(slow, "n"), iterations);
    glBindImageTexture(0, busy, 0, GL_FALSE, 0, GL_WRITE_ONLY, GL_R32F);
    glDispatchCompute(32, 32, 1);
    glMemoryBarrier(GL_TEXTURE_FETCH_BARRIER_BIT);
    glUseProgram(green);
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, busy);
    glUniform1i(glGetUniformLocation(green, "busy"), 0);
    glDrawArrays(GL_TRIANGLES, 0, 3);
    EGLSyncKHR sync = eglCreateSyncKHR_(a.egl, EGL_SYNC_NATIVE_FENCE_ANDROID, NULL);
    glFlush();
    int fence = eglDupNativeFenceFDANDROID_(a.egl, sync);
    if (fence < 0) die("eglDupNativeFenceFDANDROID");
    uint32_t tmp = 0;
    if (drmSyncobjCreate(a.drm_fd, 0, &tmp) != 0 || drmSyncobjImportSyncFile(a.drm_fd, tmp, fence) != 0 ||
        drmSyncobjTransfer(a.drm_fd, a.tl_handle, 3, tmp, 0, 0) != 0)
        die("importing the shader's fence as acquire point 3");
    close(fence);
    drmSyncobjDestroy(a.drm_fd, tmp);
    double t0 = now_ms();
    present(&a, &a.b, 3);
    say("green committed");
    uint64_t p3 = 3;
    drmSyncobjTimelineWait(a.drm_fd, &a.tl_handle, &p3, 1, INT64_MAX, 0, NULL);
    say("green done %.0f", now_ms() - t0);
    while (wl_display_dispatch(a.display) != -1) {}
    return 0;
}
