;; segel for Guix: `guix build -f guix.scm` builds bin/segel from this checkout
;; and a snabb checkout, dynamically linked against wlroots 0.20, Mesa,
;; FreeType, fontconfig, HarfBuzz, libjpeg-turbo, libinput, libxkbcommon, and D-Bus, with snabb's
;; pre-booted core image appended for ~1 ms Clojure startup.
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

;; virke (github.com/doueng/virke), the Zig modules segel shares with snabb, Tern and skal,
;; at the commit build.zig.zon pins: its source under src/zig, where
;; zig-build-system's unpack-dependencies finds it and points build.zig.zon
;; at the store copy. virke's own guix.scm runs its tests.
(define virke
  (let ((commit "c6329026d0fa8f0aec6c1a96422534fced71a9c0"))
    (package
      (name "virke")
      (version "0.3.0")
      (source (origin
                (method git-fetch)
                (uri (git-reference (url "https://github.com/doueng/virke") (commit commit)))
                (file-name (git-file-name name version))
                (sha256 (base32 "0c1g5ijabd73pvpbvi5d94pvwwwpr2nhc1jcxs18gr805bkj1pcr"))))
      (build-system zig-build-system)
      (arguments (list #:zig zig-0.17 #:skip-build? #t #:tests? #f))
      (home-page "https://github.com/doueng/virke")
      (synopsis "Zig modules shared by snabb, Tern, segel and skal")
      (description "virke's source, for zig-build-system.")
      (license license:expat))))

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
     (list pkg-config wayland wayland-protocols virke))
    (inputs
     ;; wlroots-0.20.pc requires libliftoff, so pkg-config needs it here too.
     (list wlroots-with-liftoff
           libliftoff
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

segel
