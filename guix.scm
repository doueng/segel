;; segel for Guix: `guix build -f guix.scm` builds bin/segel from this checkout
;; and a snabb checkout, dynamically linked against wlroots 0.20 (with
;; libliftoff), wayland-server, libinput, libxkbcommon, pixman, libdrm and Mesa,
;; with snabb's pre-booted core image appended for ~1 ms Clojure startup.
;; Text, images and D-Bus are pure Zig, so no FreeType, fontconfig, HarfBuzz,
;; libjpeg-turbo or libdbus is linked.
;;
;; segel-native (below) is the same segel on segel's own Wayland server, DRM
;; and evdev stack (-Dbackend=native_full): it links only libc, EGL, GLESv2
;; and gbm, so Mesa is its one input. The file still returns segel until the
;; native stack is flipped to on hardware; build segel-native with
;;   guix build -e '(begin (load "/path/to/segel/guix.scm") segel-native)'
(use-modules (guix packages)
             (guix gexp)
             (guix git-download)
             (guix build-system zig)
             (guix utils)
             ((guix licenses) #:prefix license:)
             (gnu packages base)
             (gnu packages compression)
             (gnu packages fontutils)
             (gnu packages freedesktop)
             (gnu packages gl)
             (gnu packages glib)
             (gnu packages gtk)
             (gnu packages image)
             (gnu packages pcre)
             (gnu packages pkg-config)
             (gnu packages sqlite)
             (gnu packages window-management)
             (gnu packages xdisorg)
             (ice-9 match))

(define %source-dir (dirname (current-filename)))

(define %snabb-dir
  (canonicalize-path
   (let ((linked (string-append %source-dir "/deps/snabb")))
     (cond ((file-exists? linked) linked)
           ((getenv "SNABB_DIR") => identity)
           (else (string-append (dirname %source-dir) "/snabb"))))))

;; Zig 0.17.1, which Guix does not package yet: snabb's zig.scm, and its
;; build runner compiled once (snabb's zig-cache.scm).
(define zig-0.17 (primitive-load (string-append %snabb-dir "/zig.scm")))
(define zig-cache (primitive-load (string-append %snabb-dir "/zig-cache.scm")))

;; virke: deps/virke when the checkout links one, else VIRKE_DIR, else ../virke.
(define %virke-dir
  (canonicalize-path
   (let ((linked (string-append %source-dir "/deps/virke")))
     (cond ((file-exists? linked) linked)
           ((getenv "VIRKE_DIR") => identity)
           (else (string-append (dirname %source-dir) "/virke"))))))

(define (virke-file? file _stat)
  (or (string=? file %virke-dir)
      (let ((rel (string-drop file (+ 1 (string-length %virke-dir)))))
        (not (or (string-prefix? ".git" rel)
                 (string-prefix? ".jj" rel)
                 (string-prefix? ".zig-cache" rel)
                 (string-prefix? "zig-out" rel))))))

(define virke-src
  (local-file %virke-dir "virke-checkout" #:recursive? #t #:select? virke-file?))

;; What the build reads from a checkout, and nothing else, so a commit to
;; the docs, tests or specs rebuilds nothing.
(define (checkout-files dir names)
  (lambda (file stat)
    (or (string=? file dir)
        (let ((rel (string-drop file (+ 1 (string-length dir)))))
          (and (member (car (string-split rel #\/)) names)
               (not (member (basename file) '(".zig-cache" "zig-out"))))))))

(define source-file?
  (checkout-files %source-dir '("build.zig" "build.zig.zon" "src" "protocols" "LICENSE")))
(define snabb-file?
  (checkout-files %snabb-dir '("build.zig" "build.zig.zon" "runtime" "LICENSE")))

;; wlroots 0.20 built with libliftoff so wlr_output_layer can offload the
;; cursor and video subsurfaces onto Apple DCP's hardware Overlay Plane 1.
(define wlroots-with-liftoff
  (package/inherit wlroots
    (name "wlroots-liftoff")
    (inputs (modify-inputs (package-inputs wlroots)
              (prepend libliftoff)))))

(define-public segel
  (package
    (name "segel")
    (version "0.1.0")
    (source (local-file %source-dir "segel-checkout" #:recursive? #t #:select? source-file?))
    (build-system zig-build-system)
    (native-inputs
     (list pkg-config wayland wayland-protocols))
    (inputs
     ;; wlroots-0.20.pc requires libliftoff and libdrm in Requires.private,
     ;; so pkg-config needs them in inputs even though segel does not link libdrm directly.
     (list wlroots-with-liftoff
           libliftoff
           wayland
           libinput
           libxkbcommon
           pixman
           mesa
           libdrm))
    (arguments
     (list
      #:zig zig-0.17
      #:modules '((guix build zig-build-system)
                  (guix build utils)
                  (ice-9 match)
                  (ice-9 popen)
                  (ice-9 rdelim))
      ;; Guix's glibc version: Zig 0.17 links with --no-allow-shlib-undefined,
      ;; and the libraries need symbols newer than Zig's default glibc.
      #:zig-build-target (string-append "aarch64-linux-gnu."
                                        (version-major+minor (package-version glibc)))
      #:zig-release-type "safe"
      ;; check.sh's gate 1 runs the Zig tests. Here `zig build test` would
      ;; target the container's guess at the host (musl, /lib's linker).
      #:tests? #f
      #:install-source? #f
      #:zig-build-flags
      #~(list "-Dstrip=true"
              "-Dsqlite=/tmp/sqlite-src")
      #:phases
      #~(modify-phases %standard-phases
          (add-after 'configure 'warm-zig-cache
            (lambda _
              (copy-recursively #$zig-cache "/tmp/zig-cache" #:log (%make-void-port "w"))
              (for-each make-file-writable (find-files "/tmp/zig-cache" #:directories? #t))))
          (add-after 'unpack 'add-snabb
            (lambda _
              (mkdir-p "deps")
              (copy-recursively #$(local-file %snabb-dir "snabb-checkout"
                                              #:recursive? #t
                                              #:select? snabb-file?)
                                "deps/snabb")))
          (add-after 'unpack-dependencies 'add-local-virke
            (lambda _
              (unless (file-exists? "deps/virke")
                (mkdir-p "deps")
                (copy-recursively #$virke-src "deps/virke"
                                  #:log (%make-void-port "w")))
              (unless (file-exists? "deps/snabb/deps/virke")
                (mkdir-p "deps/snabb/deps")
                (symlink "../../virke" "deps/snabb/deps/virke"))))
          (add-after 'unpack 'unpack-sqlite
            (lambda _
              (mkdir-p "/tmp/sqlite-src")
              (invoke "tar" "xf" #$(package-source sqlite-next) "-C" "/tmp/sqlite-src" "--strip-components=1")))
          ;; Guix writes Zig's libc paths file in Zig 0.13's format. Zig 0.17
          ;; needs cc_dir (where gcc's crtbegin.o lives) on Linux and a
          ;; darwin_sdk_dir line, empty off macOS.
          (add-after 'unpack-dependencies 'libc-paths-for-zig-0.17
            (lambda _
              (let ((file (getenv "ZIG_LIBC")))
                (when (and file (file-exists? file))
                  (let* ((pipe (open-pipe* OPEN_READ "gcc" "-print-file-name=crtbegin.o"))
                         (crt (read-line pipe)))
                    (close-pipe pipe)
                    (substitute* file
                      (("^gcc_dir=.*$")
                       (string-append "cc_dir=" (dirname crt) "\ndarwin_sdk_dir=\n"))))))))
          ;; The store's dynamic linker, not /lib's, and a RUNPATH of the
          ;; inputs' libraries, so the build can run segel to dump its core
          ;; image and the installed segel runs on Guix. The phase is
          ;; 'build+install since Guix merged build and install (3 Nov 2026).
          (replace (if (assq 'build+install %standard-phases) 'build+install 'build)
            (lambda* (#:key inputs zig-build-flags #:allow-other-keys #:rest args)
              (let loop ((rest args) (kept '()))
                (match rest
                  ((#:zig-build-flags _ . more) (loop more kept))
                  ((x . more) (loop more (cons x kept)))
                  (()
                   (apply (or (assoc-ref %standard-phases 'build+install)
                              (assoc-ref %standard-phases 'build))
                          #:zig-build-flags
                          (cons* (string-append "-Ddynamic-linker="
                                                (search-input-file inputs "lib/ld-linux-aarch64.so.1"))
                                 (string-append "-Drpath="
                                                (string-join
                                                 (filter (lambda (dir) (not (string-contains dir "-zig-")))
                                                         (string-split (getenv "LIBRARY_PATH") #\:))
                                                 ":"))
                                 zig-build-flags)
                          (reverse kept)))))))
          ;; Core image is appended to the ELF; strip after install would cut it off.
          (delete 'strip)
          ;; patch-shebangs follows the install in both zig-build-systems.
          (add-before 'patch-shebangs 'move-to-bin
            (lambda _
              (let ((bin (string-append #$output "/bin"))
                    (sessions (string-append #$output "/share/wayland-sessions"))
                    (portals (string-append #$output "/share/xdg-desktop-portal")))
                (mkdir-p bin)
                (rename-file (string-append #$output "/segel")
                             (string-append bin "/segel"))
                (mkdir-p sessions)
                (call-with-output-file (string-append sessions "/segel.desktop")
                  (lambda (port)
                    (display
                     (string-append
                      "[Desktop Entry]\n"
                      "Name=segel\n"
                      "Comment=Bespoke Zig + snabb Wayland compositor\n"
                      "Exec=" bin "/segel\n"
                      "Type=Application\n"
                      "DesktopNames=segel\n"
                      "Keywords=tiling;wayland;compositor;\n")
                     port)))
                (mkdir-p portals)
                (call-with-output-file (string-append portals "/segel-portals.conf")
                  (lambda (port)
                    (display
                     (string-append
                      "[preferred]\n"
                      "default=gtk\n"
                      "org.freedesktop.impl.portal.ScreenCast=wlr\n"
                      "org.freedesktop.impl.portal.Screenshot=wlr\n")
                     port)))))))))
    (supported-systems '("aarch64-linux"))
    (home-page "https://github.com/doueng/segel")
    (synopsis "Bespoke Zig + snabb Wayland compositor for the M1 MacBook Air")
    (description
     "segel is a single-process Wayland compositor written in Zig 0.17 on wlroots
0.20 with snabb embedded in-process. It combines an Apple AGX TBDR GLES
renderer (single-pass SDF rounded corners, damage-gated Kawase blur, direct
scanout), declarative Clojure window trees and first-class tab groups, a
Quint-verified input router, and built-in overlays: tab bars, notifications,
a launcher and window hints.")
    (license license:expat)))

;; Full segel on NativeCompositor: no wlroots, wayland-server, libinput,
;; xkbcommon, pixman, libdrm or wayland-scanner, so Mesa (EGL, GLESv2, gbm)
;; is the only input.
(define-public segel-native
  (package/inherit segel
    (name "segel-native")
    (native-inputs '())
    (inputs (list mesa))
    (arguments
     (substitute-keyword-arguments (package-arguments segel)
       ((#:zig-build-flags flags)
        #~(append #$flags (list "-Dbackend=native_full" "-Dnative_gpu=true")))))
    (synopsis "segel on its own Wayland server, DRM and evdev stack")
    (description
     "segel-native is segel built with -Dbackend=native_full: the same Clojure
window manager, IPC, overlays and SGTG v2 over segel's pure-Zig Wayland server,
DRM/KMS output and evdev input.  It links only libc and Mesa's EGL, GLESv2 and
gbm.")))

segel
