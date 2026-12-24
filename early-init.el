;;; early-init.el --- Runs before the first frame is drawn -*- lexical-binding: t; -*-

;;; Commentary:
;; Performance tuning and visual setup that must happen before the first
;; GUI frame appears on Emacs 31 (PGTK / Wayland + native-comp).

;;; Code:

;; Defer garbage collection during startup; init.el restores a responsive value.
(setq gc-cons-threshold most-positive-fixnum
      gc-cons-percentage 0.6)

;; Skip regex matching on every loaded .el/.elc file during startup.
(defvar my--startup-file-name-handler-alist file-name-handler-alist)
(setq file-name-handler-alist nil)

(add-hook 'emacs-startup-hook
          (lambda ()
            (setq file-name-handler-alist my--startup-file-name-handler-alist
                  gc-cons-threshold (* 64 1024 1024)
                  gc-cons-percentage 0.1)))

;; Larger process read chunks for fast LSP (JETLS) and terminal throughput.
(setq read-process-output-max (* 4 1024 1024))

;; Don't pop up async native-compilation warning buffers on startup.
(setq native-comp-async-report-warnings-errors 'silent
      package-native-compile t)

;; Avoid unnecessary frame resizes when fonts or bars change during init.
(setq frame-inhibit-implied-resize t)

;; Paint the first frame in Catppuccin Mocha's base and text colors so there is
;; no white flash before init.el loads the full theme.
(push '(background-color . "#1e1e2e") default-frame-alist)
(push '(foreground-color . "#cdd6f4") default-frame-alist)

;; Hide UI chrome before the frame is drawn (F10 still opens the menu bar).
(push '(tool-bar-lines . 0) default-frame-alist)
(push '(menu-bar-lines . 0) default-frame-alist)
(push '(vertical-scroll-bars . nil) default-frame-alist)

;; Prefer newer .el over stale .elc.
(setq load-prefer-newer t)

;;; early-init.el ends here
