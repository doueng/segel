;; vela for Guix: `guix build -f guix.scm` builds bin/vela from this checkout
;; and a fastbb checkout, dynamically linked against wlroots 0.20, Mesa,
;; FreeType, fontconfig, HarfBuzz, libjpeg-turbo, libinput, libxkbcommon, and D-Bus, with fastbb's
;; pre-booted core image appended for ~1 ms Clojure startup.
(use-modules (guix packages)
             (guix gexp)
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

(define %fastbb-dir
  (canonicalize-path
   (let ((linked (string-append %source-dir "/deps/fastbb")))
     (cond ((file-exists? linked) linked)
           ((getenv "FASTBB_DIR") => identity)
           (else (string-append (dirname %source-dir) "/fastbb"))))))

;; Zig 0.17.1, which Guix does not package yet: fastbb's zig.scm.
(define zig-0.17 (primitive-load (string-append %fastbb-dir "/zig.scm")))

(define (source-file? file stat)
  (not (member (basename file) '(".zig-cache" "zig-out" "build" "rel" "deps" "results" ".jj" ".git" "local.env"))))

(define-public vela
  (package
    (name "vela")
    (version "0.1.0")
    (source (local-file %source-dir "vela-checkout" #:recursive? #t #:select? source-file?))
    (build-system zig-build-system)
    (native-inputs
     (list pkg-config wayland wayland-protocols))
    (inputs
     (list wlroots
           wayland
           libinput
           libxkbcommon
           pixman
           mesa
           freetype
           fontconfig
           harfbuzz
           libjpeg-turbo
           libdrm
           dbus))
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
              "-Dpcre2=/tmp/pcre2-src/pcre2-10.47"
              "-Dsqlite=/tmp/sqlite-src"
              "-Dzlib=/tmp/zlib-src")
      #:phases
      #~(modify-phases %standard-phases
          (add-after 'unpack 'add-fastbb
            (lambda _
              (mkdir-p "deps")
              (copy-recursively #$(local-file %fastbb-dir "fastbb-checkout"
                                              #:recursive? #t
                                              #:select? source-file?)
                                "deps/fastbb")))
          (add-after 'unpack 'unpack-pcre2
            (lambda _
              (mkdir-p "/tmp/pcre2-src")
              (invoke "tar" "xf" #$(package-source pcre2) "-C" "/tmp/pcre2-src")))
          (add-after 'unpack 'unpack-zlib
            (lambda _
              (mkdir-p "/tmp/zlib-src")
              (invoke "tar" "xf" #$(package-source zlib) "-C" "/tmp/zlib-src" "--strip-components=1")))
          (add-after 'unpack 'unpack-sqlite
            (lambda _
              (mkdir-p "/tmp/sqlite-src")
              (invoke "tar" "xf" #$(package-source sqlite-next) "-C" "/tmp/sqlite-src" "--strip-components=1")))
          ;; Guix writes Zig's libc paths file in Zig 0.13's format. Zig 0.17
          ;; needs cc_dir (where gcc's crtbegin.o lives) on Linux and a
          ;; darwin_sdk_dir line, empty off macOS.
          (add-before 'build 'libc-paths-for-zig-0.17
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
          ;; inputs' libraries, so the build can run vela to dump its core
          ;; image and the installed vela runs on Guix.
          (replace 'build
            (lambda* (#:key inputs zig-build-flags #:allow-other-keys #:rest args)
              (let loop ((rest args) (kept '()))
                (match rest
                  ((#:zig-build-flags _ . more) (loop more kept))
                  ((x . more) (loop more (cons x kept)))
                  (()
                   (apply (assoc-ref %standard-phases 'build)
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
          (add-after 'install 'move-to-bin
            (lambda _
              (let ((bin (string-append #$output "/bin"))
                    (sessions (string-append #$output "/share/wayland-sessions"))
                    (portals (string-append #$output "/share/xdg-desktop-portal")))
                (mkdir-p bin)
                (rename-file (string-append #$output "/vela")
                             (string-append bin "/vela"))
                (mkdir-p sessions)
                (call-with-output-file (string-append sessions "/vela.desktop")
                  (lambda (port)
                    (display
                     (string-append
                      "[Desktop Entry]\n"
                      "Name=vela\n"
                      "Comment=Bespoke Zig + fastbb Wayland compositor\n"
                      "Exec=" bin "/vela\n"
                      "Type=Application\n"
                      "DesktopNames=vela\n"
                      "Keywords=tiling;wayland;compositor;\n")
                     port)))
                (mkdir-p portals)
                (call-with-output-file (string-append portals "/vela-portals.conf")
                  (lambda (port)
                    (display
                     (string-append
                      "[preferred]\n"
                      "default=gtk\n"
                      "org.freedesktop.impl.portal.ScreenCast=wlr\n"
                      "org.freedesktop.impl.portal.Screenshot=wlr\n")
                     port)))))))))
    (supported-systems '("aarch64-linux"))
    (home-page "https://github.com/doueng/vela")
    (synopsis "Bespoke Zig + fastbb Wayland compositor for the M1 MacBook Air")
    (description
     "vela is a single-process Wayland compositor written in Zig 0.17 on wlroots
0.20 with fastbb embedded in-process. It combines an Apple AGX TBDR GLES
renderer (single-pass SDF rounded corners, damage-gated Kawase blur, direct
scanout), declarative Clojure window trees and first-class tab groups, a
Quint-verified input router, and built-in Dusk-style UI overlays.")
    (license license:expat)))

vela
