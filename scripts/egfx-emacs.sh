#!/usr/bin/env bash
# egfx-emacs.sh --- start a throwaway Emacs for manual Emacs GFX installation.
#
# Creates a disposable profile and isolated XDG cache, points package.el at
# GNU/NonGNU/MELPA and the egfx package archive, and fetches the egfx archive
# index in the background; once ready it installs egfx and opens
# `egfx-install-manage'.  The frame stays usable meanwhile, and nothing touches
# your own Emacs configuration or native module cache.

set -euo pipefail

usage() {
    cat <<'USAGE'
egfx-emacs --- try Emacs GFX in a throwaway Emacs

Usage: egfx-emacs [-h|--help] [--dev]

Starts Emacs with a fresh profile (-Q, no init file) and isolated native cache,
points package.el at GNU/NonGNU/MELPA and the egfx package archive, then
installs egfx and opens M-x egfx-install-manage once the archive is ready.
Nothing installed here touches your own configuration or native module cache.

--dev builds the trial archive from this workspace instead of downloading it,
so changes in the working copies show up without publishing a release.

Environment:
  EGFX_ISOLATED_PROFILE    reuse this profile directory instead of a new one
  EGFX_INSTALL_ARCHIVE     archive URL or directory (default https://emacs-gfx.github.io/packages/)
  EGFX_INSTALL_NATIVE_URL  optional base URL or directory for prebuilt native modules
  EGFX_EMACS_APP           macOS Emacs.app path (default /Applications/Emacs.app)
  EGFX_EMACS_BIN           Emacs executable on non-macOS systems (default emacs)
USAGE
}

DEV=
case ${1:-} in
    -h|--help|help) usage; exit 0 ;;
    --dev) DEV=1 ;;
    '') ;;
    *) printf 'unexpected argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
esac

# Resolve the script's own location through any symlink, so --dev finds the
# workspace the link points at rather than the directory that holds the link.
SCRIPT=$0
while [ -L "$SCRIPT" ]; do
    LINKED=$(cd "$(dirname "$SCRIPT")" && pwd -P)
    SCRIPT=$(readlink "$SCRIPT")
    case $SCRIPT in
        /*) ;;
        *) SCRIPT="$LINKED/$SCRIPT" ;;
    esac
done
WORKSPACE=$(cd "$(dirname "$SCRIPT")/.." && pwd -P)
# Use /tmp by default: macOS's long /var/folders/... $TMPDIR pushes
# elpa/gnupg/S.gpg-agent.* past the 104-byte AF_UNIX socket limit and stalls
# package-import-keyring for ~18s.
PROFILE=${EGFX_ISOLATED_PROFILE:-$(mktemp -d "/tmp/egfx-emacs.XXXXXX")}
PROFILE=${PROFILE%/}
CACHE_DIR="$PROFILE/cache"
ARCHIVE=${EGFX_INSTALL_ARCHIVE:-https://emacs-gfx.github.io/packages/}
NATIVE_URL=${EGFX_INSTALL_NATIVE_URL:-}
APP=${EGFX_EMACS_APP:-/Applications/Emacs.app}
EMACS_BIN=${EGFX_EMACS_BIN:-emacs}

mkdir -p "$PROFILE" "$CACHE_DIR"

if [ -n "$DEV" ]; then
    if [ ! -f "$WORKSPACE/workspace.json" ] || [ ! -f "$WORKSPACE/scripts/build-elpa-archive.py" ]; then
        printf '--dev needs an emacs-gfx checkout; %s is not one\n' "$WORKSPACE" >&2
        exit 2
    fi
    ARCHIVE_DIR="$PROFILE/dev-archive"
    printf 'Building the trial archive from %s\n' "$WORKSPACE"
    python3 "$WORKSPACE/scripts/build-elpa-archive.py" --out "$ARCHIVE_DIR"
    ARCHIVE="$ARCHIVE_DIR/"
    printf 'Trial archive:    %s\n' "$ARCHIVE"
fi

case "$ARCHIVE" in
    */) ;;
    *) ARCHIVE="$ARCHIVE/" ;;
esac

OS_NAME=$(uname -s)
if [ "$OS_NAME" = "Darwin" ]; then
    if [ ! -d "$APP" ]; then
        printf 'Emacs.app not found: %s\n' "$APP" >&2
        printf 'Set EGFX_EMACS_APP to the app path.\n' >&2
        exit 1
    fi
else
    if ! command -v "$EMACS_BIN" >/dev/null 2>&1; then
        printf 'Emacs executable not found: %s\n' "$EMACS_BIN" >&2
        printf 'Set EGFX_EMACS_BIN to the Emacs executable.\n' >&2
        exit 1
    fi
fi

elisp_escape() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

PROFILE_EL=$(elisp_escape "$PROFILE")
CACHE_DIR_EL=$(elisp_escape "$CACHE_DIR")
ARCHIVE_EL=$(elisp_escape "$ARCHIVE")
NATIVE_URL_EL=$(elisp_escape "$NATIVE_URL")

native_override_elisp=""
if [ -n "$NATIVE_URL" ]; then
    native_override_elisp="  (setq egfx-install-native-url \"$NATIVE_URL_EL\")"
fi

elisp=$(cat <<ELISP
(progn
  (setq user-emacs-directory "$PROFILE_EL/"
        package-user-dir "$PROFILE_EL/elpa"
        package-directory-list nil
        inhibit-startup-screen t)
  (setenv "XDG_CACHE_HOME" "$CACHE_DIR_EL")
  (make-directory package-user-dir t)
  (make-directory "$CACHE_DIR_EL" t)
  (require 'package)
  (setq package-archives
        '(("gnu" . "https://elpa.gnu.org/packages/")
          ("nongnu" . "https://elpa.nongnu.org/nongnu/")
          ("melpa" . "https://melpa.org/packages/")
          ("egfx" . "$ARCHIVE_EL"))
        egfx-install-archive-url "$ARCHIVE_EL")
${native_override_elisp}
  ;; Reach the public archives directly.  A proxy inherited from the caller can
  ;; stall or break these downloads (measured: a local TLS-terminating proxy
  ;; fails elpa.gnu.org, turning one fetch into a minute-long hang).
  (setq url-proxy-services
        (cons (cons "no_proxy"
                    (regexp-opt '("elpa.gnu.org" "elpa.nongnu.org"
                                  "melpa.org" "emacs-gfx.github.io")))
              (assoc-delete-all "no_proxy" url-proxy-services)))
  (package-initialize)
  ;; Installing from a source archive makes package.el byte-compile in the main
  ;; thread; raising the stock 800 kB GC threshold avoids pauses during install.
  (setq gc-cons-threshold (* 256 1024 1024))
  ;; This is a throwaway trial profile, so run the byte-code produced during
  ;; installation instead of native-compiling in the background.
  (setq native-comp-jit-compilation nil)
  ;; Load macos-screencast when present in the user's site-lisp so the trial
  ;; window can record itself through its own M-x commands.
  (let ((recorder (expand-file-name "~/.emacs.d/site-lisp/macos-screencast/")))
    (when (file-readable-p (expand-file-name "macos-screencast.el" recorder))
      (add-to-list 'load-path recorder)
      (require 'macos-screencast nil t)))
  ;; Match the preferred Latin/CJK and symbol fonts when installed; each list
  ;; falls back silently when a font is missing on another machine.
  (defun egfx-trial--first-font (families)
    (catch 'found
      (dolist (family families)
        (when (find-font (font-spec :family family))
          (throw 'found family)))))
  (when (display-graphic-p)
    (setq inhibit-compacting-font-caches t)
    (let ((latin (egfx-trial--first-font
                  '("PragmataPro"
                    "JetBrains Mono"
                    "Source Code Pro for Powerline"))))
      (when latin
        (set-face-attribute 'default nil
                            :family latin
                            :height (cond ((eq system-type 'darwin) 135)
                                          ((eq system-type 'windows-nt) 110)
                                          (t 110)))))
    (let ((unicode (egfx-trial--first-font
                    '("Symbola" "Apple Color Emoji" "Symbol"))))
      (when unicode
        (set-fontset-font t 'unicode (font-spec :family unicode) nil 'append)))
    (let ((cjk (egfx-trial--first-font '("LXGW WenKai Mono"))))
      (when cjk
        (dolist (charset '(kana han hangul cjk-misc bopomofo))
          (set-fontset-font t charset (font-spec :family cjk)))))
    (dolist (entry
             '((emoji "Apple Color Emoji" "Noto Color Emoji")
               ((#xe000 . #xf8ff)
                "DejaVuSansMono Nerd Font" "DroidSansMono Nerd Font"
                "Symbols Nerd Font Mono")
               ((#xf0000 . #xfffff)
                "DejaVuSansMono Nerd Font" "DroidSansMono Nerd Font"
                "Symbols Nerd Font Mono")
               ((#x2500 . #x257f) "Sarasa Mono SC" "Menlo" "Monaco")
               ((#x25a0 . #x25ff) "Sarasa Mono SC" "Menlo" "Monaco")
               ((#x3400 . #x4dbf) "HanaMinA" "HanaMinB")
               ((#x20000 . #x2a6df) "HanaMinB" "HanaMinA")
               ((#x2a700 . #x2ebef) "HanaMinB" "HanaMinA")))
      (let ((font (egfx-trial--first-font (cdr entry))))
        (when font
          (set-fontset-font t (car entry) (font-spec :family font)))))
    ;; The trial fills its frame with egfx's own UI; the stock tool bar only
    ;; takes a strip of rows above it.
    (tool-bar-mode -1)
    ;; Fill the screen workarea on startup without entering macOS native
    ;; full-screen Space; applied after fonts so metrics do not resize it away,
    ;; and scoped to the initial frame so child frames stay sized.
    (set-frame-parameter nil 'fullscreen 'maximized))
  ;; Install egfx and open its package manager once the egfx archive is down,
  ;; or once the fallback deadline passes.  Only the egfx archive is refreshed
  ;; at startup because emacs-gfx packages have zero external ELPA dependencies,
  ;; keeping startup fast while leaving GNU/NonGNU/MELPA registered for later.
  (defvar egfx-trial--started nil)
  (defvar egfx-trial--start-timer nil)
  (defun egfx-trial--open-manager ()
    (condition-case failure
        (progn
          (unless (package-installed-p 'egfx)
            (message "Installing egfx from the archive…")
            (package-install 'egfx))
          (require 'egfx)
          (egfx-install-manage))
      (error
       (message "EGFX: could not install egfx: %s"
                (error-message-string failure))
       (package-list-packages t))))
  (defun egfx-trial--start ()
    (unless egfx-trial--started
      (setq egfx-trial--started t)
      (remove-hook 'package--post-download-archives-hook #'egfx-trial--start)
      (when (timerp egfx-trial--start-timer)
        (cancel-timer egfx-trial--start-timer))
      (run-with-timer 0 nil #'egfx-trial--open-manager)))
  (defun egfx-trial--bootstrap ()
    (when (boundp 'package--post-download-archives-hook)
      (add-hook 'package--post-download-archives-hook #'egfx-trial--start))
    (setq egfx-trial--start-timer
          (run-with-timer 45 nil #'egfx-trial--start))
    (message "Fetching egfx package archive (the EGFX manager opens when ready)")
    (let ((package-archives (list (cons "egfx" "$ARCHIVE_EL")))
          (package-check-signature nil))
      (package-refresh-contents t)))
  (add-hook 'window-setup-hook #'egfx-trial--bootstrap))
ELISP
)

printf 'Isolated profile: %s\n' "$PROFILE"
printf 'Isolated cache:   %s\n' "$CACHE_DIR"
printf 'Archive:          %s\n' "$ARCHIVE"
if [ -n "$NATIVE_URL" ]; then
    printf 'Native modules:   %s\n' "$NATIVE_URL"
fi
printf 'Remove when done: rm -rf %q\n' "$PROFILE"

if [ "$OS_NAME" = "Darwin" ]; then
    open -n -a "$APP" --args -Q --eval "$elisp"
else
    "$EMACS_BIN" -Q --eval "$elisp" &
fi
