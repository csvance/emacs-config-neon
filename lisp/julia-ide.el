;;; julia-ide.el --- Julia REPL, Pkg.test, and JETLS workflow -*- lexical-binding: t; -*-

;;; Commentary:
;; First-class Julia development helpers powered by Emacs 31, Eglot + JETLS,
;; tree-sitter, and `eat' (pure-Elisp terminal emulator for the Julia REPL).
;;
;; Press F3 from anywhere to open `julia-ide-menu'.
;; Both the user and Neon share the same per-project Julia REPL buffer
;; (`*julia: PROJECT*`), so interactive evaluation stays warm with Revise.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'project)
(require 'subr-x)
(require 'transient)

(declare-function eat-make "eat")
(declare-function eat-term-send-string "eat")
(declare-function eat-term-send-string-as-yank "eat")
(declare-function eglot-inlay-hints-mode "eglot")
(declare-function eglot-reconnect "eglot")
(declare-function eglot-current-server "eglot")
(declare-function eglot-format "eglot")
(declare-function eglot-rename "eglot")
(declare-function eglot-code-actions "eglot")
(declare-function treesit-defun-at-point "treesit")
(declare-function electric-pair-default-inhibit "elec-pair")
(declare-function mlir-repl-highlight-mode "mlir-highlight")
(defvar eat-terminal)

(defgroup julia-ide nil
  "Julia IDE workflow (REPL, tests, JETLS)."
  :group 'languages)

(defcustom julia-ide-executable "julia"
  "Path or command name for the Julia executable."
  :type 'string)

(defcustom julia-ide-repl-flags '("--threads=auto" "--color=yes")
  "Extra command-line flags passed when starting a Julia REPL."
  :type '(repeat string))

(defcustom julia-ide-auto-revise t
  "When non-nil, try to load Revise quietly on REPL startup."
  :type 'boolean)

(defcustom julia-ide-runic-executable "runic"
  "Path or command name for the Runic.jl formatter CLI."
  :type 'string)

;;;; Compilation stacktrace recognition for Julia
;; Matches lines like:
;;   @ MyPkg ~/Git/MyPkg.jl/src/foo.jl:42
;;   @ Main ./REPL[1]:3
;;   ERROR: LoadError: ... in expression starting at /path/file.jl:12
(defconst julia-ide--compilation-regexp
  '((julia-stacktrace
     "^[ \t]*@ [^ \t\n]+ \\([^ \t\n:]+\\.jl\\):\\([0-9]+\\)"
     1 2 nil 2)
    (julia-load-error
     "in expression starting at \\([^ \t\n:]+\\.jl\\):\\([0-9]+\\)"
     1 2 nil 2))
  "Compilation error regexps for clickable Julia stacktraces.")

(dolist (entry julia-ide--compilation-regexp)
  (setf (alist-get (car entry) compilation-error-regexp-alist-alist) (cdr entry))
  (cl-pushnew (car entry) compilation-error-regexp-alist))

;;;; Electric-pair friendliness for Julia's transpose / adjoint operator (')
;; Prevent typing `A'` or `)'` or `]'` from auto-inserting a second `'`.
(defun julia-ide--inhibit-single-quote-pair (char)
  "Return non-nil when CHAR is `'' immediately after an expression."
  (and (eq char ?')
       (not (bobp))
       (let ((prev (char-before)))
         (or (memq (char-syntax prev) '(?w ?_))
             (memq prev '(?\) ?\] ?\} ?' ?!))))))

(defun julia-ide-setup-buffer ()
  "Configure editing ergonomics for a Julia buffer."
  (setq-local electric-pair-inhibit-predicate
              (lambda (c)
                (or (julia-ide--inhibit-single-quote-pair c)
                    (electric-pair-default-inhibit c)))))

;;;; Project root discovery

(defun julia-ide-project-root (&optional dir)
  "Find the Julia project root (Project.toml or Git project) for DIR."
  (let* ((start (or dir default-directory))
         (toml (locate-dominating-file start "Project.toml"))
         (proj (when-let* ((p (project-current nil start))) (project-root p))))
    (expand-file-name (or toml proj start))))

(defun julia-ide-project-name (&optional root)
  "Short display name for Julia project ROOT."
  (file-name-nondirectory (directory-file-name (or root (julia-ide-project-root)))))

(defun julia-ide--repl-buffer-name (&optional root session)
  "Buffer name for the Julia REPL of ROOT (and optional named SESSION)."
  (if (and session (not (string-empty-p session)))
      (format "*julia: %s (%s)*" (julia-ide-project-name root) session)
    (format "*julia: %s*" (julia-ide-project-name root))))

;;;; Live Julia REPL via `eat'

(defun julia-ide-repl-buffer (&optional root session)
  "Return the live Julia REPL buffer for ROOT (and optional SESSION), or nil."
  (let ((buf (get-buffer (julia-ide--repl-buffer-name root session))))
    (when (and (buffer-live-p buf)
               (get-buffer-process buf)
               (process-live-p (get-buffer-process buf)))
      buf)))

(defun julia-ide-repl (&optional root no-select session)
  "Start or show the Julia REPL for ROOT (and optional named SESSION).
When NO-SELECT is non-nil, display the REPL without moving focus away."
  (interactive)
  (let* ((root (julia-ide-project-root root))
         (existing (julia-ide-repl-buffer root session))
         (buf (or existing (julia-ide--start-repl root session))))
    (if no-select
        (display-buffer buf '((display-buffer-reuse-window
                               display-buffer-in-direction)
                              (direction . bottom)
                              (window-height . 0.35)))
      (pop-to-buffer buf))
    buf))

(defun julia-ide--start-repl (root &optional session)
  "Spawn a new `eat'-backed Julia REPL in ROOT (optional SESSION) and return it."
  (require 'eat)
  (let* ((julia (or (executable-find julia-ide-executable)
                    (user-error "Cannot find `%s' on PATH (set `julia-ide-executable' in local.el)"
                                julia-ide-executable)))
         (default-directory root)
         (has-project (file-exists-p (expand-file-name "Project.toml" root)))
         (args (append (when has-project (list (concat "--project=" root)))
                       julia-ide-repl-flags
                       (when julia-ide-auto-revise
                         (list "-i" "-e"
                               "try using Revise; catch; end"))))
         (name (julia-ide--repl-buffer-name root session))
         (inner (string-remove-prefix "*" (string-remove-suffix "*" name))))
    (let ((buf (apply #'eat-make inner julia nil args)))
      (with-current-buffer buf
        (setq-local default-directory root)
        (display-line-numbers-mode -1)
        (when (require 'mlir-highlight nil t)
          (mlir-repl-highlight-mode 1)))
      buf)))

(defun julia-ide-send-string (code &optional root show session)
  "Send CODE to the Julia REPL for ROOT (optional SESSION), starting it if needed.
When SHOW is non-nil, ensure the REPL buffer is visible."
  (let* ((root (julia-ide-project-root root))
         (buf (or (julia-ide-repl-buffer root session)
                  (julia-ide--start-repl root session)))
         (clean (string-trim-right code)))
    (when show
      (display-buffer buf '((display-buffer-reuse-window
                             display-buffer-in-direction)
                            (direction . bottom)
                            (window-height . 0.35))))
    (with-current-buffer buf
      (when (bound-and-true-p eat-terminal)
        (if (string-match-p "\n" clean)
            (progn
              (eat-term-send-string-as-yank eat-terminal clean)
              (eat-term-send-string eat-terminal "\r"))
          (eat-term-send-string eat-terminal (concat clean "\r")))))
    buf))

(defun julia-ide-eval-region-or-line ()
  "Send the active region or current line to the project Julia REPL."
  (interactive)
  (let ((code (if (use-region-p)
                  (buffer-substring-no-properties (region-beginning) (region-end))
                (buffer-substring-no-properties (line-beginning-position)
                                                (line-end-position)))))
    (julia-ide-send-string code nil t)
    (unless (use-region-p)
      (forward-line 1))))

(defun julia-ide-eval-defun ()
  "Send the top-level definition around point to the Julia REPL."
  (interactive)
  (save-excursion
    (let (beg end)
      (if (and (fboundp 'treesit-parser-list) (treesit-parser-list))
          (when-let* ((node (treesit-defun-at-point)))
            (setq beg (treesit-node-start node)
                  end (treesit-node-end node)))
        (beginning-of-defun)
        (setq beg (point))
        (end-of-defun)
        (setq end (point)))
      (unless (and beg end (< beg end))
        (user-error "No top-level Julia definition at point"))
      (pulse-momentary-highlight-region beg end)
      (julia-ide-send-string (buffer-substring-no-properties beg end) nil t))))

(defun julia-ide-include-file ()
  "Load the current file into the Julia REPL using Revise.includet or include."
  (interactive)
  (unless buffer-file-name
    (user-error "Buffer is not visiting a file"))
  (save-buffer)
  (let ((path (expand-file-name buffer-file-name)))
    (julia-ide-send-string
     (format "isdefined(Main, :Revise) ? Revise.includet(%S) : include(%S)" path path)
     nil t)))

(defun julia-ide-doc-at-point ()
  "Show Julia `@doc' for the symbol at point in the REPL."
  (interactive)
  (let ((sym (thing-at-point 'symbol t)))
    (unless sym (user-error "No symbol at point"))
    (julia-ide-send-string (format "@doc %s" sym) nil t)))

;;;; Tests & Pkg commands in compilation-mode

(defun julia-ide-run-tests (&optional filter)
  "Run `Pkg.test()' for the current Julia project in a compilation buffer.
With prefix arg (or FILTER), pass `test_args=[FILTER]'."
  (interactive
   (list (when current-prefix-arg
           (read-string "Test filter (test_args): "))))
  (let* ((root (julia-ide-project-root))
         (default-directory root)
         (expr (if (and filter (not (string-empty-p filter)))
                   (format "using Pkg; Pkg.test(test_args=[%S])" filter)
                 "using Pkg; Pkg.test()"))
         (cmd (mapconcat #'shell-quote-argument
                         (list julia-ide-executable
                               (concat "--project=" root)
                               "--color=yes"
                               "-e" expr)
                         " ")))
    (compilation-start cmd nil
                       (lambda (_) (format "*julia-test: %s*" (julia-ide-project-name root))))))

(defun julia-ide-open-project-toml ()
  "Open the current Julia project's Project.toml."
  (interactive)
  (let ((file (expand-file-name "Project.toml" (julia-ide-project-root))))
    (if (file-exists-p file)
        (find-file file)
      (user-error "No Project.toml in %s" (julia-ide-project-root)))))

;;;; Runic.jl formatter (explicit opt-in, async so Emacs never blocks)

(defun julia-ide-format-runic ()
  "Format the current buffer (or active region's lines) asynchronously with Runic.
Preserves point, overlays, and undo history via `replace-buffer-contents'."
  (interactive)
  (let* ((runic (or (executable-find julia-ide-runic-executable)
                    (user-error "Cannot find `%s' on PATH" julia-ide-runic-executable)))
         (buf (current-buffer))
         (tick (buffer-chars-modified-tick))
         (region-p (use-region-p))
         (start-line (when region-p (line-number-at-pos (region-beginning))))
         (end-line (when region-p
                     (let ((end (region-end)))
                       (save-excursion
                         (goto-char end)
                         (if (and (bolp) (> end (region-beginning)))
                             (1- (line-number-at-pos end))
                           (line-number-at-pos end))))))
         (args (append (when buffer-file-name
                         (list (concat "--stdin-filename=" buffer-file-name)))
                       (when (and start-line end-line)
                         (list (format "--lines=%d:%d" start-line end-line)))))
         (input (buffer-substring-no-properties (point-min) (point-max)))
         (out-buf (generate-new-buffer " *runic-out*"))
         (err-buf (generate-new-buffer " *runic-err*"))
         (proc (make-process
                :name "runic-format"
                :buffer out-buf
                :stderr err-buf
                :command (cons runic args)
                :connection-type 'pipe
                :noquery t
                :sentinel
                (lambda (p _event)
                  (unless (process-live-p p)
                    (let ((status (process-exit-status p))
                          (err (when (buffer-live-p err-buf)
                                 (with-current-buffer err-buf (string-trim (buffer-string))))))
                      (unwind-protect
                          (cond
                           ((not (zerop status))
                            (message "Runic failed (exit %d): %s" status err))
                           ((not (buffer-live-p buf)))
                           ((/= tick (with-current-buffer buf (buffer-chars-modified-tick)))
                            (message "Runic finished, but buffer was edited in the meantime; skipped"))
                           (t
                            (with-current-buffer buf
                              (let ((inhibit-read-only nil))
                                (replace-region-contents (point-min) (point-max) out-buf)))
                            (message "Formatted %s with Runic"
                                     (if region-p
                                         (format "lines %d-%d" start-line end-line)
                                       (buffer-name buf)))))
                        (when (buffer-live-p out-buf) (kill-buffer out-buf))
                        (when-let* ((ep (and (buffer-live-p err-buf) (get-buffer-process err-buf))))
                          (delete-process ep))
                        (when (buffer-live-p err-buf) (kill-buffer err-buf)))))))))
    (message "Formatting with Runic...")
    (process-send-string proc input)
    (process-send-eof proc)))

;;;; F3 Transient Menu

(transient-define-prefix julia-ide-menu ()
  "Julia menu."
  [["Julia"
    ("r" "REPL" julia-ide-repl)
    ("e" "Eval line / region" julia-ide-eval-region-or-line)
    ("t" "Run Pkg.test()" julia-ide-run-tests)
    ("u" "Format with Runic" julia-ide-format-runic)]
   ["JETLS"
    ("i" "Toggle type hints" eglot-inlay-hints-mode
     :if (lambda () (bound-and-true-p eglot--managed-mode)))
    ("a" "Code actions" eglot-code-actions
     :if (lambda () (bound-and-true-p eglot--managed-mode)))
    ("R" "Rename symbol" eglot-rename
     :if (lambda () (bound-and-true-p eglot--managed-mode)))
    ("c" "Reconnect JETLS" eglot-reconnect
     :if (lambda () (bound-and-true-p eglot--managed-mode)))]])

(provide 'julia-ide)
;;; julia-ide.el ends here
