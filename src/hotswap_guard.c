#define _GNU_SOURCE
#include <dlfcn.h>
#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static __thread sigjmp_buf tls_jmp;
static __thread volatile sig_atomic_t tls_active = 0;
static __thread char *tls_err_buf = NULL;
static __thread size_t tls_err_cap = 0;

static void hot_signal_handler(int sig) {
    if (!tls_active) {
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    if (tls_err_buf && tls_err_cap > 0) {
        const char *name = "signal";
        if (sig == SIGSEGV) name = "SIGSEGV";
        else if (sig == SIGBUS) name = "SIGBUS";
        else if (sig == SIGILL) name = "SIGILL";
        else if (sig == SIGTRAP) name = "SIGTRAP";
        snprintf(tls_err_buf, tls_err_cap, "%s", name);
    }
    tls_active = 0;
    siglongjmp(tls_jmp, sig ? sig : 1);
}

void malm_host_trap_unwind(const uint8_t *msg, size_t len) {
    if (tls_active) {
        if (tls_err_buf && tls_err_cap > 0) {
            size_t n = (len < tls_err_cap - 1) ? len : (tls_err_cap - 1);
            if (msg && n > 0) memcpy(tls_err_buf, msg, n);
            tls_err_buf[n] = '\0';
        }
        tls_active = 0;
        siglongjmp(tls_jmp, 255);
    }
    __builtin_trap();
}

int malm_hot_guard_call(void (*fn)(void *), void *ctx, char *err_buf, size_t err_cap) {
    struct sigaction sa, old_segv, old_bus, old_ill, old_trap;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = hot_signal_handler;
    sa.sa_flags = SA_NODEFER;
    sigemptyset(&sa.sa_mask);

    sigaction(SIGSEGV, &sa, &old_segv);
    sigaction(SIGBUS, &sa, &old_bus);
    sigaction(SIGILL, &sa, &old_ill);
    sigaction(SIGTRAP, &sa, &old_trap);

    tls_err_buf = err_buf;
    tls_err_cap = err_cap;
    if (err_buf && err_cap > 0) err_buf[0] = '\0';

    int code = sigsetjmp(tls_jmp, 1);
    if (code == 0) {
        tls_active = 1;
        fn(ctx);
        tls_active = 0;
    }

    tls_err_buf = NULL;
    tls_err_cap = 0;
    sigaction(SIGSEGV, &old_segv, NULL);
    sigaction(SIGBUS, &old_bus, NULL);
    sigaction(SIGILL, &old_ill, NULL);
    sigaction(SIGTRAP, &old_trap, NULL);
    return code;
}

void *malm_dlopen(const char *path) {
    return dlopen(path, RTLD_LOCAL | RTLD_NOW);
}

void *malm_dlsym(void *handle, const char *sym) {
    return dlsym(handle, sym);
}

int malm_dlclose(void *handle) {
    return dlclose(handle);
}

int malm_so_is_mapped(const char *path) {
    FILE *f = fopen("/proc/self/maps", "r");
    if (!f) return -1;
    char line[1024];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strstr(line, path)) {
            found = 1;
            break;
        }
    }
    fclose(f);
    return found;
}
