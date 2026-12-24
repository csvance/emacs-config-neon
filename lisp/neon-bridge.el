;;; neon-bridge.el --- Full Neon (Antigravity) control over Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; Connects a live Emacs session to Neon via `emacsclient' (and the bundled
;; Emacs MCP server in bin/emacs-mcp-server.py).
;;
;; Capabilities:
;;   - Inspect Emacs state: active buffer, point, region, visible windows,
;;     open buffers, Flymake/JETLS diagnostics, and unsaved buffer text.
;;   - Drive the UI: open files to exact line ranges with highlights & notes,
;;     pop open Magit status/diff/log for change review, display rendered
;;     Markdown/code buffers (*neon: ...*), switch layouts, run commands in
;;     compilation-mode, and evaluate Julia code in the shared project REPL.
;;   - Guided walkthroughs: Neon can push a multi-stop tour of changes across
;;     files; step through with F2 n / F2 p (or M-] / M-[) or click stops in
;;     the Neon sidebar pane below Treemacs.
;;   - Arbitrary Elisp evaluation (`neon-bridge-eval') for full control.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'project)
(require 'pulse)
(require 'seq)
(require 'server)
(require 'subr-x)
(require 'transient)

(declare-function flymake-diagnostics "flymake")
(declare-function flymake-diagnostic-beg "flymake")
(declare-function flymake-diagnostic-end "flymake")
(declare-function flymake-diagnostic-text "flymake")
(declare-function flymake-diagnostic-type "flymake")
(declare-function magit-status-setup-buffer "magit-status")
(declare-function magit-diff-working-tree "magit-diff")
(declare-function magit-log-current "magit-log")
(declare-function magit-toplevel "magit-git")
(declare-function magit-display-buffer-same-window-except-diff-v1 "magit-mode")
(declare-function my/markdown-view "init")
(declare-function julia-ide-send-string "julia-ide")
(declare-function julia-ide-repl "julia-ide")
(declare-function julia-ide-project-root "julia-ide")
(declare-function treemacs "treemacs")
(declare-function treemacs-current-visibility "treemacs")
(declare-function treemacs-get-local-window "treemacs")
(declare-function neon-review-insert-sidebar-section "neon-review")
(declare-function neon-review-show-overview "neon-review")
(declare-function neon-review-open-commit "neon-review")
(declare-function neon-review-menu "neon-review")
(defvar neon-review--session)
(defvar magit-display-buffer-function)

(defgroup neon nil
  "Neon (Antigravity) integration and live Emacs control."
  :group 'tools)

(defcustom neon-auto-start-server t
  "Start the Emacs server automatically so Neon can connect via emacsclient."
  :type 'boolean)

(defcustom neon-raise-frame-on-show nil
  "When non-nil, raise the Emacs frame whenever Neon opens a file or buffer."
  :type 'boolean)

(defcustom neon-pane-height 0.25
  "Height of the Neon pane below Treemacs, as a fraction of the frame."
  :type 'number)

(defface neon-highlight-face
  '((((class color) (background dark))
     :background "#313244" :extend t)
    (t :inherit highlight :extend t))
  "Face used to highlight lines Neon is pointing out.")

(defface neon-header-note-face
  '((((class color) (background dark))
     :background "#313244" :foreground "#cba6f7" :weight bold)
    (t :inherit header-line :weight bold))
  "Face for Neon's header-line annotation banner.")

(defface neon-status-ok-face
  '((((class color) (background dark)) :foreground "#a6e3a1" :weight bold)
    (t :inherit success))
  "Face for active Neon connection indicator.")

(defface neon-card-body-face
  '((((class color) (background dark)) :foreground "#cdd6f4" :background "#24273a")
    (t :inherit default))
  "Default prose face inside inline Neon annotation and review cards.")

(defface neon-card-code-face
  '((((class color) (background dark))
     :inherit fixed-pitch :foreground "#89dceb" :background "#313244")
    (t :inherit fixed-pitch))
  "Inline `code` face inside Neon annotation and review cards.")

(defface neon-card-code-block-face
  '((((class color) (background dark))
     :inherit fixed-pitch :foreground "#94e2d5" :background "#181825")
    (t :inherit fixed-pitch))
  "Fenced code block face inside Neon annotation and review cards.")

(defface neon-card-bold-face
  '((((class color) (background dark))
     :foreground "#f5e0dc" :background "#24273a" :weight bold)
    (t :weight bold))
  "Bold text face inside Neon annotation and review cards.")

(defface neon-card-italic-face
  '((((class color) (background dark))
     :foreground "#bac2de" :background "#24273a" :slant italic)
    (t :slant italic))
  "Italic text face inside Neon annotation and review cards.")

(defface neon-card-bold-italic-face
  '((((class color) (background dark))
     :foreground "#f5e0dc" :background "#24273a" :weight bold :slant italic)
    (t :weight bold :slant italic))
  "Bold-italic text face inside Neon annotation and review cards.")

(defface neon-card-bullet-face
  '((((class color) (background dark))
     :foreground "#cba6f7" :background "#24273a" :weight bold)
    (t :weight bold))
  "List bullet / number face inside Neon annotation and review cards.")

;;;; State & activity log

(defvar neon--overlays nil
  "Active highlight overlays created by Neon.")

(defvar neon--noted-buffers nil
  "Buffers whose `header-line-format' was temporarily overridden by Neon.")

(defvar neon--activity nil
  "Recent Neon actions as a list of (TIME . SUMMARY), newest first.")

(defvar neon--walkthrough nil
  "Active walkthrough plist: (:title STRING :stops VECTOR :index INT).")

(defvar neon--pending-request nil
  "Latest right-click explain/ask request queued from Emacs for the agent.")

(defvar neon--sessions nil
  "List of live connected MCP agent session plists discovered in `neon--session-dir'.")

(defvar neon--target-session-id nil
  "Explicitly selected target `:session_id' for routing Emacs actions, or nil.")

(defvar neon--last-status "ready"
  "Short status string shown in the mode-line / sidebar.")

(defun neon--log (fmt &rest args)
  "Record a timestamped entry in `*neon-log*' and the recent activity list."
  (let* ((msg (apply #'format fmt args))
         (ts (format-time-string "%H:%M:%S"))
         (buf (get-buffer-create "*neon-log*")))
    (setq neon--last-status msg)
    (push (cons ts msg) neon--activity)
    (when (> (length neon--activity) 30)
      (setcdr (nthcdr 29 neon--activity) nil))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert (format "[%s] %s\n" ts msg))))
    (neon--schedule-pane-redraw)))

(defun neon--json (obj)
  "Serialize OBJ to a JSON string using Emacs's native serializer."
  (json-serialize obj :null-object :null :false-object :false))

;;;; Multi-session MCP Registry & Event Bus (/tmp/neon-emacs-<uid>/)

(defun neon--session-dir ()
  "Return the per-user temporary directory holding live MCP session files."
  (format "/tmp/neon-emacs-%d" (user-uid)))

(defun neon--pid-alive-p (pid)
  "Return non-nil if OS process PID is currently alive."
  (and (integerp pid)
       (> pid 0)
       (not (null (process-attributes pid)))))

(defun neon--scan-sessions ()
  "Scan `neon--session-dir' for live MCP sessions, pruning dead ones."
  (let ((dir (neon--session-dir))
        (found nil))
    (when (file-directory-p dir)
      (dolist (file (directory-files dir t "\\.json\\'"))
        (unless (string-prefix-p "." (file-name-nondirectory file))
          (condition-case nil
              (let* ((raw (with-temp-buffer
                            (insert-file-contents file)
                            (buffer-string)))
                     (sess (json-parse-string raw
                                              :object-type 'plist
                                              :array-type 'list
                                              :null-object nil
                                              :false-object nil))
                     (pid (plist-get sess :pid))
                     (wpid (plist-get sess :watcher_pid))
                     (sid (plist-get sess :session_id)))
                (if (not (neon--pid-alive-p pid))
                    (progn
                      (ignore-errors (delete-file file))
                      (when sid
                        (ignore-errors
                          (delete-file (expand-file-name (format "%s.inbox.jsonl" sid) dir)))))
                  ;; If watcher_pid died unexpectedly, clear stale listening flag
                  (when (and wpid (not (neon--pid-alive-p wpid)))
                    (plist-put sess :listening nil))
                  (push sess found)))
            (error nil)))))
    (setq neon--sessions
          (sort found
                (lambda (a b)
                  (let ((la (if (plist-get a :listening) 1 0))
                        (lb (if (plist-get b :listening) 1 0)))
                    (if (/= la lb)
                        (> la lb)
                      (> (or (plist-get a :updated_at) 0)
                         (or (plist-get b :updated_at) 0)))))))
    ;; Clear pinned target if that session exited
    (when (and neon--target-session-id
               (not (seq-find (lambda (s)
                                (equal (plist-get s :session_id) neon--target-session-id))
                              neon--sessions)))
      (setq neon--target-session-id nil))
    neon--sessions))

(defun neon--refresh-sessions ()
  "Rescan connected MCP sessions and redraw the `*neon*' sidebar."
  (neon--scan-sessions)
  (neon--schedule-pane-redraw)
  (length neon--sessions))

(defun neon--session-short-name (sess)
  "Compact human-readable name for session SESS."
  (let ((client (or (plist-get sess :client) "Agent"))
        (label (plist-get sess :label))
        (repo (plist-get sess :repo))
        (tty (plist-get sess :tty)))
    (cond
     ((and label (not (string-empty-p label)))
      (format "%s: %s" client label))
     ((and repo tty)
      (format "%s [%s · %s]" client repo tty))
     (repo (format "%s [%s]" client repo))
     (t (or (plist-get sess :session_id) client)))))

(defun neon--session-full-name (sess)
  "Detailed label for session SESS used in completion pickers."
  (let* ((listening (plist-get sess :listening))
         (dot (if listening "●" "○"))
         (state (if listening "listening" "idle"))
         (client (or (plist-get sess :client) "Agent"))
         (repo (or (plist-get sess :repo) "?"))
         (branch (plist-get sess :branch))
         (tty (plist-get sess :tty))
         (label (plist-get sess :label))
         (meta (concat repo
                       (if (and branch (not (string-empty-p branch))) (concat "@" branch) "")
                       (if (and tty (not (string-empty-p tty))) (concat " · " tty) ""))))
    (format "%s %s [%s]%s (%s)"
            dot client meta
            (if (and label (not (string-empty-p label))) (concat " — " label) "")
            state)))

(defun neon--resolve-target-session (&optional preferred-id)
  "Choose the best live MCP session to receive an Emacs event.
Honors PREFERRED-ID, then pinned `neon--target-session-id', then a listening
session matching the active project, then any listening session."
  (neon--scan-sessions)
  (let ((cur-root (when-let* ((p (project-current nil)))
                    (directory-file-name (expand-file-name (project-root p))))))
    (or (and preferred-id
             (seq-find (lambda (s) (equal (plist-get s :session_id) preferred-id))
                       neon--sessions))
        (and neon--target-session-id
             (seq-find (lambda (s) (equal (plist-get s :session_id) neon--target-session-id))
                       neon--sessions))
        (and cur-root
             (seq-find (lambda (s)
                         (and (plist-get s :listening)
                              (plist-get s :cwd)
                              (file-equal-p (plist-get s :cwd) cur-root)))
                       neon--sessions))
        (seq-find (lambda (s) (plist-get s :listening)) neon--sessions)
        (car neon--sessions))))

(defun neon-select-target-session ()
  "Choose which connected Neon / Claude Code terminal receives Emacs actions."
  (interactive)
  (neon--scan-sessions)
  (if (null neon--sessions)
      (user-error "No live Neon / Claude Code MCP sessions connected")
    (let* ((choices (mapcar (lambda (s) (cons (neon--session-full-name s)
                                              (plist-get s :session_id)))
                            neon--sessions))
           (picked (completing-read "Target agent session: " choices nil t))
           (sid (cdr (assoc picked choices))))
      (setq neon--target-session-id sid)
      (neon--schedule-pane-redraw)
      (message "◆ Target agent -> %s" picked))))

(defun neon--dispatch-event (event &optional preferred-session-id)
  "Deliver EVENT plist to a listening target MCP session's inbox if available.
Returns (STATUS . SESSION) where STATUS is `sent' or `clipboard'."
  (let ((target (neon--resolve-target-session preferred-session-id)))
    (if (and target (plist-get target :listening))
        (let* ((sid (plist-get target :session_id))
               (inbox (expand-file-name (format "%s.inbox.jsonl" sid) (neon--session-dir)))
               (payload (concat (neon--json event) "\n")))
          (make-directory (neon--session-dir) t)
          (let ((coding-system-for-write 'utf-8))
            (write-region payload nil inbox 'append 'silent))
          (cons 'sent target))
      (cons 'clipboard target))))

;;;; Server management

(defun neon-ensure-server ()
  "Ensure the Emacs server is running so `emacsclient' can connect."
  (interactive)
  (unless (or (daemonp) (and (boundp 'server-process) (process-live-p server-process)))
    (server-start))
  (neon--schedule-pane-redraw)
  (when (called-interactively-p 'interactive)
    (message "Emacs server running (socket: %s)"
             (expand-file-name server-name server-socket-dir))))

(defun neon-server-running-p ()
  "Return non-nil if the Emacs server socket is live."
  (or (daemonp)
      (and (boundp 'server-process) (process-live-p server-process))))

;;;; Window & highlight helpers

(defun neon--editing-window ()
  "Return a live non-sidebar editing window, preferring the selected one."
  (let ((sel (selected-window)))
    (if (and (window-live-p sel)
             (not (window-parameter sel 'window-side))
             (not (window-minibuffer-p sel)))
        sel
      (or (seq-find (lambda (w)
                      (and (not (window-parameter w 'window-side))
                           (not (window-minibuffer-p w))))
                    (window-list nil 'nomini))
          sel))))

(defun neon--maybe-raise (&optional force)
  "Raise the selected frame if FORCE or `neon-raise-frame-on-show' is non-nil."
  (when (and (or force neon-raise-frame-on-show) (display-graphic-p))
    (raise-frame (selected-frame))))

(defun neon-clear-highlights ()
  "Remove all Neon highlight overlays and header-line notes."
  (interactive)
  (dolist (ov neon--overlays)
    (when (overlayp ov) (delete-overlay ov)))
  (setq neon--overlays nil)
  (dolist (entry neon--noted-buffers)
    (let ((buf (car entry))
          (orig (cdr entry)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (setq-local header-line-format orig)))))
  (setq neon--noted-buffers nil))

(defun neon--set-buffer-note (buffer note)
  "Display NOTE in BUFFER's header line, remembering its original value."
  (when (and note (not (string-empty-p note)))
    (with-current-buffer buffer
      (unless (assq buffer neon--noted-buffers)
        (push (cons buffer header-line-format) neon--noted-buffers))
      (setq-local header-line-format
                  (propertize (concat " ◆ Neon: " note " ")
                              'face 'neon-header-note-face)))))

(defun neon--highlight-lines (buffer start-line end-line)
  "Highlight START-LINE through END-LINE in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (forward-line (max 0 (1- start-line)))
      (let ((beg (line-beginning-position)))
        (forward-line (max 0 (- (or end-line start-line) start-line)))
        (let* ((end (min (point-max) (1+ (line-end-position))))
               (ov (make-overlay beg end buffer)))
          (overlay-put ov 'face 'neon-highlight-face)
          (overlay-put ov 'priority 100)
          (overlay-put ov 'neon-highlight t)
          (push ov neon--overlays)
          (pulse-momentary-highlight-region beg end))))))

;;;; Inspection API (called by Neon via MCP / emacsclient)

(defun neon-bridge-state ()
  "Return a JSON snapshot of the current Emacs session state."
  (let* ((win (neon--editing-window))
         (buf (window-buffer win))
         (vis-wins
          (vconcat
           (mapcar
            (lambda (w)
              (with-current-buffer (window-buffer w)
                `(:buffer ,(buffer-name)
                  :file ,(or buffer-file-name :null)
                  :mode ,(symbol-name major-mode)
                  :side ,(if-let* ((s (window-parameter w 'window-side)))
                             (symbol-name s) :null)
                  :point_line ,(line-number-at-pos (window-point w))
                  :selected ,(if (eq w (selected-window)) t :false))))
            (window-list nil 'nomini))))
         (modified
          (vconcat
           (delq nil
                 (mapcar (lambda (b)
                           (when (and (buffer-file-name b) (buffer-modified-p b))
                             (buffer-file-name b)))
                         (buffer-list)))))
         (open-files
          (vconcat
           (seq-take
            (delq nil (mapcar #'buffer-file-name (buffer-list)))
            30)))
         (neon-bufs
          (vconcat
           (delq nil (mapcar (lambda (b)
                               (when (string-prefix-p "*neon:" (buffer-name b))
                                 (buffer-name b)))
                             (buffer-list))))))
    (with-current-buffer buf
      (let* ((proj (when-let* ((p (project-current nil))) (expand-file-name (project-root p))))
             (region (when (use-region-p)
                       (let ((text (buffer-substring-no-properties
                                    (region-beginning) (region-end))))
                         `(:start_line ,(line-number-at-pos (region-beginning))
                           :end_line ,(line-number-at-pos (region-end))
                           :text ,(if (> (length text) 8000)
                                      (concat (substring text 0 8000) "\n... [truncated]")
                                    text))))))
        (neon--json
         `(:active_buffer ,(buffer-name)
           :active_file ,(or buffer-file-name :null)
           :major_mode ,(symbol-name major-mode)
           :default_directory ,(expand-file-name default-directory)
           :project_root ,(or proj :null)
           :line ,(line-number-at-pos (window-point win))
           :column ,(save-excursion (goto-char (window-point win)) (current-column))
           :region ,(or region :null)
           :windows ,vis-wins
           :modified_files ,modified
           :open_files ,open-files
           :neon_buffers ,neon-bufs
           :walkthrough ,(if neon--walkthrough
                             `(:title ,(plist-get neon--walkthrough :title)
                               :index ,(plist-get neon--walkthrough :index)
                               :total ,(length (plist-get neon--walkthrough :stops)))
                           :null)
           :review ,(if (and (boundp 'neon-review--session) neon-review--session)
                        `(:title ,(plist-get neon-review--session :title)
                          :index ,(plist-get neon-review--session :index)
                          :total ,(length (plist-get neon-review--session :commits))
                          :verdict ,(plist-get neon-review--session :overall_verdict))
                      :null)
           :pending_request ,(if neon--pending-request
                                 `(:style ,(plist-get neon--pending-request :style)
                                   :file ,(or (plist-get neon--pending-request :file) :null)
                                   :buffer ,(or (plist-get neon--pending-request :buffer) :null)
                                   :start_line ,(plist-get neon--pending-request :start_line)
                                   :end_line ,(plist-get neon--pending-request :end_line)
                                   :symbol ,(or (plist-get neon--pending-request :symbol) :null)
                                   :scope ,(or (plist-get neon--pending-request :scope) "line")
                                   :question ,(or (plist-get neon--pending-request :question) :null)
                                   :code ,(or (plist-get neon--pending-request :code) "")
                                   :created_at ,(or (plist-get neon--pending-request :created_at) ""))
                               :null)))))))

(defun neon-bridge-read-buffer (&optional target start-line end-line)
  "Return JSON with text from TARGET (buffer or file; default active buffer).
Optional START-LINE and END-LINE (1-based inclusive) slice the buffer."
  (let* ((buf (cond
               ((or (null target) (string-empty-p target))
                (window-buffer (neon--editing-window)))
               ((get-buffer target))
               ((get-file-buffer target))
               ((file-exists-p target) (find-file-noselect target))
               (t nil))))
    (if (not (buffer-live-p buf))
        (neon--json `(:ok :false :error ,(format "Buffer or file not found: %s" target)))
      (with-current-buffer buf
        (save-excursion
          (let* ((total (count-lines (point-min) (point-max)))
                 (s (max 1 (or start-line 1)))
                 (e (min (max total 1) (or end-line (+ s 400))))
                 (beg (progn (goto-char (point-min)) (forward-line (1- s)) (point)))
                 (end (progn (goto-char (point-min)) (forward-line e) (point)))
                 (text (buffer-substring-no-properties beg end)))
            (neon--json
             `(:ok t
               :buffer ,(buffer-name)
               :file ,(or buffer-file-name :null)
               :mode ,(symbol-name major-mode)
               :modified ,(if (buffer-modified-p) t :false)
               :total_lines ,total
               :start_line ,s
               :end_line ,e
               :content ,text))))))))

(defun neon-bridge-diagnostics (&optional target)
  "Return Flymake/Eglot diagnostics as JSON for TARGET, or all open buffers."
  (let ((bufs (if (and target (not (string-empty-p target)))
                  (delq nil (list (or (get-buffer target) (get-file-buffer target))))
                (seq-filter (lambda (b)
                              (and (boundp 'flymake-mode)
                                   (buffer-local-value 'flymake-mode b)))
                            (buffer-list))))
        (results nil))
    (dolist (buf bufs)
      (with-current-buffer buf
        (when (bound-and-true-p flymake-mode)
          (dolist (d (flymake-diagnostics))
            (let* ((beg (flymake-diagnostic-beg d))
                   (type (flymake-diagnostic-type d)))
              (push `(:buffer ,(buffer-name)
                      :file ,(or buffer-file-name :null)
                      :line ,(line-number-at-pos beg)
                      :column ,(save-excursion (goto-char beg) (current-column))
                      :severity ,(symbol-name type)
                      :message ,(flymake-diagnostic-text d))
                    results))))))
    (neon--json `(:ok t :count ,(length results) :diagnostics ,(vconcat (nreverse results))))))

;;;; Display & Control API

(defun neon-bridge-show-file (file &optional line end-line note raise clear-others)
  "Open FILE in the editing window, jump to LINE, highlight range, show NOTE.
When RAISE is non-nil, raise the frame; CLEAR-OTHERS clears prior highlights."
  (let ((path (expand-file-name file)))
    (if (not (file-exists-p path))
        (neon--json `(:ok :false :error ,(format "File does not exist: %s" path)))
      (when clear-others (neon-clear-highlights))
      (let* ((win (neon--editing-window))
             (buf (find-file-noselect path)))
        (select-window win)
        (switch-to-buffer buf)
        (when line
          (goto-char (point-min))
          (forward-line (max 0 (1- line)))
          (recenter)
          (neon--highlight-lines buf line (or end-line line)))
        (when note
          (neon--set-buffer-note buf note)
          (message "Neon: %s" note))
        (neon--maybe-raise raise)
        (neon--log "Showed %s%s"
                   (file-name-nondirectory path)
                   (if line (format ":%d" line) ""))
        (neon--json `(:ok t :buffer ,(buffer-name buf) :file ,path :line ,(or line 1)))))))

(defun neon-bridge-show-magit (&optional directory mode side-by-side raise)
  "Open Magit for DIRECTORY (defaults to current project).
MODE is \"status\" (default), \"diff\", or \"log\".
When SIDE-BY-SIDE is non-nil, show Magit beside the current editing window."
  (require 'magit)
  (let* ((win (neon--editing-window))
         (dir (expand-file-name
               (or (and directory (not (string-empty-p directory)) directory)
                   (with-current-buffer (window-buffer win)
                     (or (when-let* ((p (project-current nil))) (project-root p))
                         default-directory)))))
         (default-directory dir)
         (top (magit-toplevel dir)))
    (if (not top)
        (neon--json `(:ok :false :error ,(format "Not a Git repository: %s" dir)))
      (select-window win)
      (when side-by-side
        (let ((other (window-in-direction 'right win)))
          (if (and other (not (window-parameter other 'window-side)))
              (select-window other)
            (select-window (split-window-right)))))
      (let ((magit-display-buffer-function #'magit-display-buffer-same-window-except-diff-v1))
        (pcase (or mode "status")
          ("diff" (magit-diff-working-tree))
          ("log" (magit-log-current (list "HEAD")))
          (_ (magit-status-setup-buffer top))))
      (neon--maybe-raise raise)
      (neon--log "Opened Magit (%s) in %s"
                 (or mode "status")
                 (file-name-nondirectory (directory-file-name top)))
      (neon--json `(:ok t :repo ,top :mode ,(or mode "status"))))))

(defun neon-bridge-show-buffer (title content &optional mode rendered raise)
  "Create or update `*neon: TITLE*' with CONTENT and display it cleanly.
MODE may be \"markdown\" (default), \"julia\", \"org\", or \"text\".
When RENDERED is non-nil and MODE is \"markdown\", apply `my/markdown-view'."
  (let* ((buf-name (format "*neon: %s*" title))
         (buf (get-buffer-create buf-name))
         (win (neon--editing-window)))
    (select-window win)
    (switch-to-buffer buf)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (when (fboundp 'md-tables-clear) (ignore-errors (md-tables-clear)))
        (erase-buffer)
        (insert content)
        (goto-char (point-min)))
      (pcase (or mode "markdown")
        ("markdown"
         (if (and rendered (fboundp 'my/markdown-view))
             (my/markdown-view)
           (if (fboundp 'gfm-mode) (gfm-mode) (text-mode))))
        ("julia"
         (cond ((fboundp 'julia-ts-mode) (julia-ts-mode))
               ((fboundp 'julia-mode) (julia-mode))
               (t (prog-mode))))
        ("org" (org-mode))
        (_ (text-mode)))
      (visual-line-mode 1)
      (setq-local buffer-read-only t))
    (neon--maybe-raise raise)
    (neon--log "Displayed buffer %s" buf-name)
    (neon--json `(:ok t :buffer ,buf-name))))

;;;; Interactive zero-image Unicode diagrams (clickable nodes -> file:line)

(defconst neon--diagram-colors
  '(("mauve"    . "#cba6f7")
    ("blue"     . "#89b4fa")
    ("teal"     . "#94e2d5")
    ("green"    . "#a6e3a1")
    ("peach"    . "#fab387")
    ("yellow"   . "#f9e2af")
    ("red"      . "#f38ba8")
    ("lavender" . "#b4befe")
    ("sapphire" . "#74c7ec"))
  "Catppuccin Mocha accent colors for Neon diagram nodes.")

(defvar-keymap neon-diagram-mode-map
  :parent special-mode-map
  "RET" #'neon-diagram-follow
  "<mouse-1>" #'neon-diagram-follow
  "TAB" #'forward-button
  "<backtab>" #'backward-button)

(define-derived-mode neon-diagram-mode special-mode "Neon-Diagram"
  "Interactive clickable Unicode diagram rendered by Neon."
  (setq-local truncate-lines t)
  (display-line-numbers-mode -1))

(defun neon-diagram-follow (&optional event)
  "Jump to the file:line associated with the diagram node at point or EVENT."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (let ((file (get-text-property (point) 'neon-link-file))
        (line (get-text-property (point) 'neon-link-line)))
    (unless file (user-error "No jump target on this node"))
    (let* ((diag-win (selected-window))
           (other (or (seq-find (lambda (w)
                                  (and (not (eq w diag-win))
                                       (not (window-parameter w 'window-side))
                                       (not (window-minibuffer-p w))))
                                (window-list nil 'nomini))
                      (split-window-right))))
      (select-window other)
      (find-file file)
      (when line
        (goto-char (point-min))
        (forward-line (max 0 (1- line)))
        (recenter)
        (pulse-momentary-highlight-one-line (point))))))

(defun neon--diagram-colorize-chrome ()
  "Style box-drawing borders, arrows, and title lines in the diagram buffer."
  (save-excursion
    ;; Box borders in subtle overlay gray
    (goto-char (point-min))
    (while (re-search-forward "[╭╮╰╯┌┐└┘├┤┬┴┼─│═║]+" nil t)
      (put-text-property (match-beginning 0) (match-end 0)
                         'face '(:foreground "#6c7086")))
    ;; Arrows in Catppuccin sapphire
    (goto-char (point-min))
    (while (re-search-forward "[▶▼◀▲►◄▸▾]+" nil t)
      (put-text-property (match-beginning 0) (match-end 0)
                         'face '(:foreground "#74c7ec" :weight bold)))
    ;; First line title in bold mauve
    (goto-char (point-min))
    (when (looking-at "^.+$")
      (put-text-property (match-beginning 0) (match-end 0)
                         'face '(:foreground "#cba6f7" :weight bold :height 1.2)))))

(defun neon-bridge-show-diagram (title content &optional links-json raise)
  "Show a zero-image Catppuccin Unicode diagram in `*neon: TITLE*'.
LINKS-JSON is an optional JSON array of objects with `match', `file', `line',
and optional `color' (mauve/blue/teal/green/peach/yellow/red/lavender) that
become clickable jump targets inside the diagram."
  (let* ((buf-name (format "*neon: %s*" title))
         (buf (get-buffer-create buf-name))
         (win (neon--editing-window))
         (links (when (and links-json (not (string-empty-p links-json)))
                  (json-parse-string links-json :object-type 'plist
                                     :array-type 'list :null-object nil))))
    (select-window win)
    (switch-to-buffer buf)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert content)
        (neon-diagram-mode)
        (neon--diagram-colorize-chrome)
        (dolist (lnk links)
          (let* ((needle (plist-get lnk :match))
                 (file (plist-get lnk :file))
                 (line (plist-get lnk :line))
                 (hex (or (cdr (assoc (plist-get lnk :color) neon--diagram-colors))
                          "#89b4fa")))
            (when (and needle (not (string-empty-p needle)))
              (save-excursion
                (goto-char (point-min))
                (while (search-forward needle nil t)
                  (let ((beg (match-beginning 0))
                        (end (match-end 0)))
                    (if file
                        (progn
                          (make-text-button
                           beg end
                           'face `(:foreground ,hex :weight bold :underline t)
                           'mouse-face 'highlight
                           'help-echo (format "Click or RET -> %s:%s"
                                              (file-name-nondirectory file) (or line 1))
                           'action (lambda (_btn) (neon-diagram-follow))
                           'follow-link t)
                          (add-text-properties beg end
                                               (list 'neon-link-file (expand-file-name file)
                                                     'neon-link-line line)))
                      (put-text-property beg end 'face `(:foreground ,hex :weight bold)))))))))
        (goto-char (point-min))))
    (setq neon--pending-request nil)
    (neon--maybe-raise raise)
    (neon--log "Showed diagram %s" title)
    (neon--json `(:ok t :buffer ,buf-name))))

;;;; Interactive inline code annotations (collapsible callout cards, pills, tooltips)

(defun neon--wrap-text (text width)
  "Wrap TEXT to lines of at most WIDTH characters."
  (let ((out nil))
    (dolist (para (split-string (or text "") "\n"))
      (let ((line ""))
        (dolist (word (split-string para " +" t))
          (cond
           ((string-empty-p line) (setq line word))
           ((<= (+ (length line) 1 (length word)) width)
            (setq line (concat line " " word)))
           (t
            (push line out)
            (setq line word))))
        (push line out)))
    (nreverse out)))

(defun neon--md-inline (text &optional base-face)
  "Render basic inline Markdown (`code`, **bold**, *italic*, ***both***) in TEXT.
Returns a propertized string with Markdown delimiters stripped."
  (let* ((base (or base-face 'neon-card-body-face))
         (str (or text ""))
         (len (length str))
         (i 0)
         (parts nil)
         (plain-start 0)
         (flush-plain
          (lambda (end-pos)
            (when (> end-pos plain-start)
              (push (propertize (substring str plain-start end-pos) 'face base) parts)))))
    (while (< i len)
      (let ((ch (aref str i))
            (matched nil))
        (cond
         ;; Inline `code`
         ((= ch ?`)
          (when-let* ((close (string-match "`" str (1+ i)))
                      ((> close (1+ i))))
            (funcall flush-plain i)
            (push (propertize (substring str (1+ i) close) 'face 'neon-card-code-face) parts)
            (setq i (1+ close) plain-start i matched t)))
         ;; ***bold italic***
         ((and (= ch ?*) (string-prefix-p "***" (substring str i)))
          (when-let* ((close (string-match "\\*\\*\\*" str (+ i 3)))
                      ((> close (+ i 3))))
            (funcall flush-plain i)
            (push (propertize (substring str (+ i 3) close) 'face 'neon-card-bold-italic-face) parts)
            (setq i (+ close 3) plain-start i matched t)))
         ;; **bold**
         ((and (= ch ?*) (string-prefix-p "**" (substring str i)))
          (when-let* ((close (string-match "\\*\\*" str (+ i 2)))
                      ((> close (+ i 2))))
            (funcall flush-plain i)
            (push (propertize (substring str (+ i 2) close) 'face 'neon-card-bold-face) parts)
            (setq i (+ close 2) plain-start i matched t)))
         ;; *italic* (avoid matching stray "* " bullets or spaces right after *)
         ((and (= ch ?*) (< (1+ i) len) (/= (aref str (1+ i)) ?\s))
          (when-let* ((close (string-match "\\*" str (1+ i)))
                      ((> close (1+ i)))
                      ((/= (aref str (1- close)) ?\s)))
            (funcall flush-plain i)
            (push (propertize (substring str (1+ i) close) 'face 'neon-card-italic-face) parts)
            (setq i (1+ close) plain-start i matched t)))
         ;; _italic_ only at non-word boundaries so snake_case stays intact
         ((and (= ch ?_)
               (or (= i 0) (not (eq (char-syntax (aref str (1- i))) ?w)))
               (< (1+ i) len)
               (/= (aref str (1+ i)) ?\s)
               (/= (aref str (1+ i)) ?_))
          (when-let* ((close (string-match "_" str (1+ i)))
                      ((> close (1+ i)))
                      ((/= (aref str (1- close)) ?\s))
                      ((or (= (1+ close) len)
                           (not (eq (char-syntax (aref str (1+ close))) ?w)))))
            (funcall flush-plain i)
            (push (propertize (substring str (1+ i) close) 'face 'neon-card-italic-face) parts)
            (setq i (1+ close) plain-start i matched t))))
        (unless matched
          (setq i (1+ i)))))
    (funcall flush-plain len)
    (apply #'concat (nreverse parts))))

(defun neon--md-split-words (pstr)
  "Split propertized string PSTR on ASCII spaces, preserving all text properties."
  (let ((len (length pstr))
        (i 0)
        (words nil))
    (while (< i len)
      (while (and (< i len) (= (aref pstr i) ?\s)) (setq i (1+ i)))
      (let ((start i))
        (while (and (< i len) (/= (aref pstr i) ?\s)) (setq i (1+ i)))
        (when (> i start)
          (push (substring pstr start i) words))))
    (nreverse words)))

(defun neon--md-wrap-line (prefix pstr width cont-indent base-face)
  "Wrap propertized PSTR to WIDTH with initial PREFIX and continuation CONT-INDENT."
  (let* ((words (neon--md-split-words pstr))
         (space (propertize " " 'face base-face))
         (cont (propertize cont-indent 'face base-face))
         (cur prefix)
         (cur-w (string-width prefix))
         (has-word nil)
         (out nil))
    (if (null words)
        (list prefix)
      (dolist (w words)
        (let ((ww (string-width w)))
          (cond
           ((not has-word)
            (setq cur (concat cur w)
                  cur-w (+ cur-w ww)
                  has-word t))
           ((<= (+ cur-w 1 ww) width)
            (setq cur (concat cur space w)
                  cur-w (+ cur-w 1 ww)))
           (t
            (push cur out)
            (setq cur (concat cont w)
                  cur-w (+ (string-width cont) ww))))))
      (push cur out)
      (nreverse out))))

(defun neon--render-markdown-lines (text width &optional base-face)
  "Render basic Markdown TEXT into wrapped (PROPERTIZED-LINE . PAD-FACE) pairs.
Supports fenced ``` code blocks, `inline code`, **bold**, *italic*, headings,
and bullet/numbered lists."
  (let ((base (or base-face 'neon-card-body-face))
        (in-fence nil)
        (out nil))
    (dolist (raw (split-string (or text "") "\n"))
      (cond
       ;; Fenced code block delimiter ```
       ((string-match "^[ \t]*```\\([^ \t]*\\)" raw)
        (setq in-fence (not in-fence)))
       ;; Inside fenced code block: verbatim monospace with subtle left bar
       (in-fence
        (let ((bar (propertize "▏ " 'face '(:foreground "#6c7086" :background "#181825")))
              (code (propertize raw 'face 'neon-card-code-block-face)))
          (push (cons (concat bar code) 'neon-card-code-block-face) out)))
       ;; Blank line
       ((string-match-p "^[ \t]*$" raw)
        (push (cons "" base) out))
       ;; Markdown heading (# / ## / ###)
       ((string-match "^[ \t]*#+[ \t]+\\(.+\\)$" raw)
        (let* ((hface '(:foreground "#cba6f7" :background "#24273a" :weight bold))
               (pstr (neon--md-inline (match-string 1 raw) hface)))
          (dolist (l (neon--md-wrap-line "" pstr width "" hface))
            (push (cons l base) out))))
       ;; Unordered bullet list (- item / * item)
       ((string-match "^\\([ \t]*\\)[-*][ \t]+\\(.+\\)$" raw)
        (let* ((lead (match-string 1 raw))
               (body (match-string 2 raw))
               (pref (concat (propertize lead 'face base)
                             (propertize "• " 'face 'neon-card-bullet-face)))
               (cont (concat lead "  "))
               (pstr (neon--md-inline body base)))
          (dolist (l (neon--md-wrap-line pref pstr width cont base))
            (push (cons l base) out))))
       ;; Numbered list (1. item)
       ((string-match "^\\([ \t]*\\)\\([0-9]+\\.\\)[ \t]+\\(.+\\)$" raw)
        (let* ((lead (match-string 1 raw))
               (num (match-string 2 raw))
               (body (match-string 3 raw))
               (pref (concat (propertize lead 'face base)
                             (propertize (concat num " ") 'face 'neon-card-bullet-face)))
               (cont (concat lead (make-string (1+ (length num)) ?\s)))
               (pstr (neon--md-inline body base)))
          (dolist (l (neon--md-wrap-line pref pstr width cont base))
            (push (cons l base) out))))
       ;; Normal paragraph line (preserving leading indent)
       (t
        (let* ((lead (if (string-match "^\\([ \t]+\\)" raw) (match-string 1 raw) ""))
               (rest (substring raw (length lead)))
               (pref (propertize lead 'face base))
               (pstr (neon--md-inline rest base)))
          (dolist (l (neon--md-wrap-line pref pstr width lead base))
            (push (cons l base) out))))))
    (or (nreverse out) (list (cons "" base)))))

(defun neon--render-annotation-card (indent title body hex collapsed map)
  "Render a Catppuccin callout card (or collapsed pill) with INDENT and HEX color."
  (let* ((border-face `(:foreground ,hex))
         (title-face `(:foreground ,hex :weight bold :background "#24273a"))
         (glyph (if collapsed "▸" "▾"))
         (hint (if collapsed " (click to expand)" " (click to collapse)"))
         (styled-title (neon--md-inline title title-face))
         (title-w (string-width styled-title))
         (tip (if (and body (not (string-empty-p body)))
                  (format "%s\n\n%s" title body)
                title)))
    (if collapsed
        (concat
         indent
         (propertize (concat (propertize (format "╭─ %s ◆ " glyph) 'face title-face)
                             styled-title
                             (propertize hint 'face '(:foreground "#6c7086" :background "#24273a"))
                             (propertize " ─╮" 'face title-face))
                     'mouse-face 'highlight
                     'keymap map
                     'pointer 'hand
                     'help-echo tip)
         "\n")
      (let* ((width 68)
             (rows (if (and body (not (string-empty-p body)))
                       (neon--render-markdown-lines body width 'neon-card-body-face)
                     nil))
             (inner-w (max width (+ title-w 8)
                           (if rows (apply #'max (mapcar (lambda (r) (string-width (car r))) rows)) 0)))
             (pad-len (max 2 (- inner-w title-w 5)))
             (header (concat
                      indent
                      (propertize "╭─ " 'face border-face)
                      (propertize (concat (propertize (format "%s ◆ " glyph) 'face title-face)
                                          styled-title
                                          (propertize " " 'face title-face))
                                  'mouse-face 'highlight
                                  'keymap map
                                  'pointer 'hand
                                  'help-echo "Click to collapse annotation")
                      (propertize (concat (make-string pad-len ?─) "╮") 'face border-face)))
             (body-lines
              (mapcar (lambda (row)
                        (let* ((l (car row))
                               (pface (cdr row))
                               (pad (propertize (make-string (max 0 (- inner-w (string-width l))) ?\s)
                                                'face pface)))
                          (concat indent
                                  (propertize "│ " 'face border-face)
                                  l pad
                                  (propertize " │" 'face border-face))))
                      rows))
             (footer (concat indent
                             (propertize (concat "╰" (make-string (+ inner-w 2) ?─) "╯")
                                         'face border-face))))
        (concat (mapconcat #'identity (append (list header) body-lines (list footer)) "\n")
                "\n")))))

(defun neon--toggle-annotation-overlay (ov)
  "Toggle OV between expanded callout card and collapsed pill."
  (when (overlayp ov)
    (let* ((collapsed (not (overlay-get ov 'neon-collapsed)))
           (indent (overlay-get ov 'neon-indent))
           (title (overlay-get ov 'neon-title))
           (body (overlay-get ov 'neon-body))
           (hex (overlay-get ov 'neon-hex))
           (map (overlay-get ov 'neon-keymap)))
      (overlay-put ov 'neon-collapsed collapsed)
      (overlay-put ov 'before-string
                   (neon--render-annotation-card indent title body hex collapsed map)))))

(defun neon--apply-annotations (buf items)
  "Attach parsed annotation plists ITEMS onto buffer BUF; return first line."
  (let ((first-line nil))
    (with-current-buffer buf
      (dolist (item items)
        (let* ((line (or (plist-get item :line) 1))
               (end-line (plist-get item :end_line))
               (title (or (plist-get item :title) "Note"))
               (body (plist-get item :body))
               (style (or (plist-get item :style) (if body "card" "inline")))
               (hex (or (cdr (assoc (plist-get item :color) neon--diagram-colors))
                        "#cba6f7"))
               (tip (if (and body (not (string-empty-p body)))
                        (format "◆ %s\n\n%s" title body)
                      (format "◆ %s" title))))
          (unless first-line (setq first-line line))
          (save-excursion
            (goto-char (point-min))
            (forward-line (max 0 (1- line)))
            (let* ((line-beg (line-beginning-position))
                   (line-end (line-end-position))
                   ;; If annotating a blank line, inherit indentation from the
                   ;; next non-blank line so cards always align with the code.
                   (indent (save-excursion
                             (while (and (not (eobp)) (looking-at-p "^[ \t]*$"))
                               (forward-line 1))
                             (let ((b (line-beginning-position)))
                               (skip-chars-forward " \t")
                               (buffer-substring-no-properties b (point))))))
              (when end-line
                (save-excursion
                  (goto-char line-beg)
                  (forward-line (max 0 (- end-line line)))
                  (let* ((span-end (min (point-max) (1+ (line-end-position))))
                         (hov (make-overlay line-beg span-end buf)))
                    (overlay-put hov 'face 'neon-highlight-face)
                    (overlay-put hov 'help-echo tip)
                    (overlay-put hov 'priority 90)
                    (overlay-put hov 'neon-highlight t)
                    (push hov neon--overlays))))
              (if (equal style "inline")
                  (let ((ov (make-overlay line-end line-end buf)))
                    (overlay-put ov 'after-string
                                 (propertize (format "   ◆ %s" title)
                                             'face `(:foreground ,hex :slant italic)
                                             'help-echo tip
                                             'pointer 'hand))
                    (overlay-put ov 'neon-highlight t)
                    (push ov neon--overlays))
                (let* ((collapsed (equal style "pill"))
                       (ov (make-overlay line-beg line-beg buf))
                       (map (make-sparse-keymap)))
                  (define-key map [mouse-1]
                              (lambda () (interactive)
                                (neon--toggle-annotation-overlay ov)))
                  (overlay-put ov 'neon-highlight t)
                  (overlay-put ov 'neon-collapsed collapsed)
                  (overlay-put ov 'neon-indent indent)
                  (overlay-put ov 'neon-title title)
                  (overlay-put ov 'neon-body body)
                  (overlay-put ov 'neon-hex hex)
                  (overlay-put ov 'neon-keymap map)
                  (overlay-put ov 'before-string
                               (neon--render-annotation-card
                                indent title body hex collapsed map))
                  (push ov neon--overlays))))))))
    first-line))

(defun neon-bridge-annotate (file annotations-json &optional clear-others raise)
  "Attach interactive inline code annotations from ANNOTATIONS-JSON to FILE.
Each annotation object supports:
  `line' (1-based, required), `end_line' (optional span highlight + tooltip),
  `title' (required), `body' (explanation text), `style' (\"card\" [default],
  \"pill\" [starts collapsed], or \"inline\" [end-of-line tag + tooltip]),
  and `color' (Catppuccin accent name)."
  (let ((path (expand-file-name file)))
    (if (not (file-exists-p path))
        (neon--json `(:ok :false :error ,(format "File does not exist: %s" path)))
      (let* ((items (json-parse-string annotations-json
                                       :object-type 'plist
                                       :array-type 'list
                                       :null-object nil))
             (win (neon--editing-window))
             (buf (find-file-noselect path)))
        (when clear-others (neon-clear-highlights))
        (select-window win)
        (switch-to-buffer buf)
        (when-let* ((first-line (neon--apply-annotations buf items)))
          (with-current-buffer buf
            (goto-char (point-min))
            (forward-line (max 0 (1- first-line)))
            (recenter 4)))
        (setq neon--pending-request nil)
        (neon--maybe-raise raise)
        (neon--log "Annotated %s (%d notes)" (file-name-nondirectory path) (length items))
        (neon--json `(:ok t :file ,path :count ,(length items)))))))

;;;; Guided Code Walkthroughs

(defun neon--walkthrough-show-index (idx)
  "Jump to stop IDX in the active walkthrough, rendering any stop annotations."
  (unless neon--walkthrough
    (user-error "No active Neon walkthrough"))
  (let* ((stops (plist-get neon--walkthrough :stops))
         (total (length stops))
         (idx (max 0 (min idx (1- total))))
         (stop (aref stops idx))
         (file (plist-get stop :file))
         (line (or (plist-get stop :line) 1))
         (end-line (or (plist-get stop :end_line) line))
         (title (or (plist-get stop :title) (file-name-nondirectory file)))
         (note (or (plist-get stop :note) ""))
         (anns (plist-get stop :annotations))
         (banner (format "[%d/%d] %s — %s  (M-]/M-[: next/prev, F2 c: done)"
                         (1+ idx) total title note)))
    (plist-put neon--walkthrough :index idx)
    (neon-bridge-show-file file line end-line banner nil t)
    (when (and anns (> (length anns) 0))
      (neon--apply-annotations (window-buffer (neon--editing-window))
                               (append anns nil)))
    (neon--schedule-pane-redraw)))

(defun neon-bridge-start-walkthrough (title stops-json &optional raise)
  "Start an interactive multi-stop walkthrough titled TITLE from STOPS-JSON."
  (let* ((parsed (json-parse-string stops-json
                                    :object-type 'plist
                                    :array-type 'array
                                    :null-object nil
                                    :false-object nil)))
    (if (or (not (vectorp parsed)) (= (length parsed) 0))
        (neon--json `(:ok :false :error "Walkthrough requires a non-empty JSON array of stops"))
      (setq neon--walkthrough (list :title title :stops parsed :index 0)
            neon--pending-request nil)
      (neon--walkthrough-show-index 0)
      (neon--maybe-raise raise)
      (neon--log "Started walkthrough: %s (%d stops)" title (length parsed))
      (neon--json `(:ok t :title ,title :stops ,(length parsed))))))

(defun neon-walkthrough-next ()
  "Move to the next stop in the active Neon walkthrough."
  (interactive)
  (unless neon--walkthrough (user-error "No active Neon walkthrough"))
  (let* ((idx (plist-get neon--walkthrough :index))
         (total (length (plist-get neon--walkthrough :stops))))
    (if (< (1+ idx) total)
        (neon--walkthrough-show-index (1+ idx))
      (message "End of walkthrough (%d/%d) — press F2 c to clear" total total))))

(defun neon-walkthrough-prev ()
  "Move to the previous stop in the active Neon walkthrough."
  (interactive)
  (unless neon--walkthrough (user-error "No active Neon walkthrough"))
  (let ((idx (plist-get neon--walkthrough :index)))
    (if (> idx 0)
        (neon--walkthrough-show-index (1- idx))
      (message "Already at first walkthrough stop (1/%d)"
               (length (plist-get neon--walkthrough :stops))))))

(defun neon-clear ()
  "Clear Neon highlights, header notes, pending request, and any active walkthrough."
  (interactive)
  (neon-clear-highlights)
  (setq neon--walkthrough nil
        neon--pending-request nil)
  (neon--schedule-pane-redraw)
  (message "Cleared Neon highlights and walkthrough"))

;;;; Layouts

(defun neon-layout-single ()
  "Single editing window beside the sidebar."
  (interactive)
  (let ((win (neon--editing-window)))
    (select-window win)
    (delete-other-windows)))

(defun neon-layout-review (&optional directory)
  "Two-column review layout: code on the left, Magit status on the right."
  (interactive)
  (neon-layout-single)
  (neon-bridge-show-magit directory "status" t nil))

(defun neon-layout-repl (&optional directory)
  "Coding layout: editor on top, project Julia REPL on bottom."
  (interactive)
  (neon-layout-single)
  (require 'julia-ide)
  (julia-ide-repl directory t))

(defun neon-layout-split ()
  "Two editing windows side-by-side beside the sidebar."
  (interactive)
  (neon-layout-single)
  (split-window-right))

(defun neon-bridge-layout (layout &optional directory)
  "Switch the editing area to LAYOUT (\"single\", \"review\", \"repl\", \"split\")."
  (pcase layout
    ("single" (neon-layout-single))
    ("review" (neon-layout-review directory))
    ("repl" (neon-layout-repl directory))
    ("split" (neon-layout-split))
    (_ (error "Unknown layout: %s" layout)))
  (neon--log "Switched layout to %s" layout)
  (neon--json `(:ok t :layout ,layout)))

;;;; Julia REPL & Compilation execution

(defun neon-bridge-julia-eval (code &optional directory show session)
  "Send Julia CODE to the project REPL for DIRECTORY (optional named SESSION)."
  (require 'julia-ide)
  (let ((buf (julia-ide-send-string code directory (if (null show) t show) session)))
    (neon--log "Sent Julia code to %s" (buffer-name buf))
    (neon--json `(:ok t :buffer ,(buffer-name buf)))))

(defun neon-bridge-run-compile (command &optional directory name)
  "Run shell COMMAND in a `compilation-mode' buffer (clickable errors/stacktraces)."
  (let* ((default-directory (expand-file-name
                             (or (and directory (not (string-empty-p directory)) directory)
                                 (with-current-buffer (window-buffer (neon--editing-window))
                                   default-directory))))
         (buf-name (format "*neon-cmd: %s*" (or name "run")))
         (buf (compilation-start command nil (lambda (_) buf-name))))
    (neon--log "Ran command: %s" command)
    (neon--json `(:ok t :buffer ,(buffer-name buf) :directory ,default-directory))))

(defun neon-bridge-notify (msg &optional _level)
  "Log MSG to Neon activity and echo it in Emacs."
  (neon--log "%s" msg)
  (message "◆ Neon: %s" msg)
  (neon--json `(:ok t)))

(defun neon-bridge-eval (elisp-string)
  "Evaluate arbitrary ELISP-STRING in Emacs and return JSON result.
Supports one or more top-level Elisp forms."
  (condition-case err
      (let ((val (eval (read (concat "(progn " elisp-string "\n)")) t)))
        (neon--log "Eval: %s" (truncate-string-to-width elisp-string 50 nil nil "…"))
        (neon--json `(:ok t :result ,(prin1-to-string val))))
    (error
     (neon--json `(:ok :false :error ,(error-message-string err))))))

;;;; Sidebar pane (*neon*) below Treemacs, with draggable resize bar

(defun neon--sidebar-drag-bar (event)
  "Resize the window above the Neon sidebar header bar on mouse drag."
  (interactive "e")
  (when-let* ((win (posn-window (event-start event)))
              ((window-live-p win))
              (above (window-in-direction 'above win t)))
    (let* ((bottom (lambda () (+ (window-pixel-top above) (window-pixel-height above))))
           (offset (- (cddr (mouse-pixel-position)) (funcall bottom)))
           ev)
      (track-mouse
        (setq track-mouse 'dragging)
        (while (mouse-movement-p (setq ev (read-event)))
          (when-let* ((y (cddr (mouse-pixel-position))))
            (ignore-errors
              (adjust-window-trailing-edge above (- y offset (funcall bottom)) nil t)))))
      (unless (eq (event-basic-type ev) 'mouse-1)
        (push ev unread-command-events)))))

(defvar neon--bar-map
  (let ((map (make-sparse-keymap)))
    (define-key map [header-line down-mouse-1] #'neon--sidebar-drag-bar)
    (define-key map [header-line mouse-1] #'ignore)
    map))

(defun neon--sidebar-bar (title)
  "Header-line bar for TITLE that drags to resize."
  (propertize (concat " " title (propertize " " 'display '(space :align-to right)))
              'face '(:inherit header-line :weight bold)
              'keymap neon--bar-map
              'pointer 'nhdrag
              'help-echo "Drag to resize"))

(defconst neon--pane-name "*neon*")
(defconst neon--row-fill (propertize " " 'display '(space :align-to right)))

(defvar-keymap neon-pane-mode-map
  :parent special-mode-map
  "RET" #'neon-pane-activate
  "<mouse-1>" #'neon-pane-activate
  "n" #'neon-walkthrough-next
  "p" #'neon-walkthrough-prev
  "k" #'neon-pane-kill-buffer
  "d" #'neon-pane-kill-buffer
  "c" #'neon-clear
  "g" #'neon--pane-redraw)

(define-derived-mode neon-pane-mode special-mode "Neon"
  "Sidebar status pane for Neon bridge, walkthroughs, and Neon buffers."
  (setq-local truncate-lines t)
  (setq-local cursor-type nil)
  (setq-local mode-line-format nil)
  (setq-local header-line-format (neon--sidebar-bar "Neon")))

(defun neon-pane-activate (&optional event)
  "Activate the review item, walkthrough stop, or Neon buffer on this line."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (cond
   ((get-text-property (point) 'neon-review-overview)
    (require 'neon-review)
    (neon-review-show-overview)
    t)
   ((when-let* ((ridx (get-text-property (point) 'neon-review-commit-index)))
      (require 'neon-review)
      (neon-review-open-commit ridx)
      t))
   ((when-let* ((sid (get-text-property (point) 'neon-session-id)))
      (setq neon--target-session-id sid)
      (neon--pane-redraw)
      (when-let* ((s (seq-find (lambda (x) (equal (plist-get x :session_id) sid))
                               neon--sessions)))
        (message "◆ Target agent -> %s" (neon--session-full-name s)))
      t))
   ((get-text-property (point) 'neon-pending-request)
    (when-let* ((prompt (and neon--pending-request
                             (plist-get neon--pending-request :prompt))))
      (kill-new prompt)
      (message "Re-copied Neon request to clipboard"))
    t)
   ((when-let* ((idx (get-text-property (point) 'neon-stop-index)))
      (neon--walkthrough-show-index idx)
      t))
   ((when-let* ((buf (get-text-property (point) 'neon-buffer)))
      (when (buffer-live-p buf)
        (select-window (neon--editing-window))
        (switch-to-buffer buf))
      t))
   (t (user-error "Nothing actionable on this line"))))

(defun neon-pane-kill-buffer ()
  "Kill the `*neon: ...*' buffer on the current sidebar line."
  (interactive)
  (if-let* ((buf (get-text-property (point) 'neon-buffer)))
      (progn
        (when (buffer-live-p buf) (kill-buffer buf))
        (neon--pane-redraw))
    (user-error "No Neon buffer on this line")))

(defun neon--on-kill-buffer ()
  "Redraw `*neon*' sidebar if a `*neon:*' buffer is killed."
  (when (string-prefix-p "*neon:" (buffer-name))
    (neon--schedule-pane-redraw)))

(add-hook 'kill-buffer-hook #'neon--on-kill-buffer)

(defun neon--pane-buffer ()
  "Return or create the `*neon*' sidebar buffer."
  (or (get-buffer neon--pane-name)
      (with-current-buffer (get-buffer-create neon--pane-name)
        (neon-pane-mode)
        (display-line-numbers-mode -1)
        (neon--pane-redraw)
        (current-buffer))))

(defun neon--pane-redraw ()
  "Redraw the `*neon*' sidebar pane."
  (interactive)
  (when-let* ((buf (get-buffer neon--pane-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        ;; Server status
        (if (neon-server-running-p)
            (insert (propertize "● Server live" 'face 'neon-status-ok-face) "\n")
          (insert (propertize "○ Server stopped" 'face 'warning) "\n"))
        ;; Connected MCP Agent Sessions
        (neon--scan-sessions)
        (when neon--sessions
          (let ((active (neon--resolve-target-session)))
            (insert "\n"
                    (propertize (format "Agents (%d)" (length neon--sessions))
                                'face 'font-lock-function-name-face)
                    "\n")
            (dolist (s neon--sessions)
              (let* ((sid (plist-get s :session_id))
                     (listening (plist-get s :listening))
                     (selected (and active (equal sid (plist-get active :session_id))))
                     (prefix (if selected "▸ " "  "))
                     (dot (if listening
                              (propertize "●" 'face 'neon-status-ok-face)
                            (propertize "○" 'face 'shadow)))
                     (short (truncate-string-to-width (neon--session-short-name s) 22 nil nil "…")))
                (insert (propertize (concat prefix dot " " short neon--row-fill)
                                    'neon-session-id sid
                                    'face (if selected 'bold 'default)
                                    'mouse-face 'highlight
                                    'help-echo (format "%s\nClick or RET to target this agent"
                                                       (neon--session-full-name s)))
                        "\n")))))
        ;; Active code review
        (when (and (boundp 'neon-review--session) neon-review--session
                   (fboundp 'neon-review-insert-sidebar-section))
          (neon-review-insert-sidebar-section neon--row-fill))
        ;; Queued explain/ask request
        (when neon--pending-request
          (let* ((style (plist-get neon--pending-request :style))
                 (file (plist-get neon--pending-request :file))
                 (label (format "%s:%d"
                                (if file (file-name-nondirectory file)
                                  (or (plist-get neon--pending-request :buffer) "buffer"))
                                (or (plist-get neon--pending-request :start_line) 1))))
            (insert "\n" (propertize "Queued Request" 'face 'font-lock-function-name-face) "\n")
            (insert (propertize (concat "  ◆ " style " (" label ")" neon--row-fill)
                                'neon-pending-request t
                                'mouse-face 'highlight
                                'help-echo "Click or RET to re-copy prompt to clipboard")
                    "\n")))
        ;; Active walkthrough
        (when neon--walkthrough
          (let ((stops (plist-get neon--walkthrough :stops))
                (cur (plist-get neon--walkthrough :index)))
            (insert "\n"
                    (propertize (format "Tour: %s" (plist-get neon--walkthrough :title))
                                'face 'font-lock-function-name-face)
                    "\n")
            (dotimes (i (length stops))
              (let* ((stop (aref stops i))
                     (label (or (plist-get stop :title)
                                (file-name-nondirectory (plist-get stop :file))))
                     (prefix (if (= i cur) "▸ " "  "))
                     (face (if (= i cur) 'bold 'default)))
                (insert (propertize (concat prefix (format "%d. %s" (1+ i) label) neon--row-fill)
                                    'face face
                                    'neon-stop-index i
                                    'mouse-face 'highlight
                                    'help-echo "Click or RET to jump to this stop")
                        "\n")))))
        ;; Open *neon: ...* buffers (excluding per-commit review panes shown in Review)
        (let ((nbufs (seq-filter (lambda (b)
                                   (let ((name (buffer-name b)))
                                     (and (string-prefix-p "*neon:" name)
                                          (not (string-prefix-p "*neon: Commit " name)))))
                                 (buffer-list))))
          (when nbufs
            (insert "\n" (propertize "Buffers" 'face 'font-lock-function-name-face) "\n")
            (dolist (b nbufs)
              (let ((short (string-remove-suffix "*" (string-remove-prefix "*neon: " (buffer-name b)))))
                (insert (propertize (concat "  ◆ " short neon--row-fill)
                                    'neon-buffer b
                                    'mouse-face 'highlight
                                    'help-echo "Click or RET to open; `k` to close")
                        "\n")))))
        ;; Recent activity
        (when neon--activity
          (insert "\n" (propertize "Recent" 'face 'font-lock-function-name-face) "\n")
          (dolist (item (seq-take neon--activity 6))
            (insert (propertize (format "  %s %s\n" (car item) (cdr item))
                                'face 'shadow))))
        (goto-char (point-min))))))

(defvar neon--pane-redraw-timer nil)

(defun neon--schedule-pane-redraw ()
  "Redraw the `*neon*' pane when Emacs is idle."
  (unless (timerp neon--pane-redraw-timer)
    (setq neon--pane-redraw-timer
          (run-with-idle-timer 0.1 nil
                               (lambda ()
                                 (setq neon--pane-redraw-timer nil)
                                 (neon--pane-redraw))))))

(defun neon-pane-show ()
  "Display the `*neon*' pane in the left sidebar below Treemacs."
  (interactive)
  (let ((win (display-buffer-in-side-window
              (neon--pane-buffer)
              `((side . left) (slot . 1) (window-height . ,neon-pane-height)
                (window-parameters . ((no-other-window . t)
                                      (no-delete-other-windows . t)))))))
    (set-window-dedicated-p win t)
    win))

(defun neon-sidebar-toggle ()
  "Toggle the left sidebar: Treemacs on top, Neon pane below."
  (interactive)
  (require 'treemacs)
  (let ((pane-win (get-buffer-window neon--pane-name)))
    (if (or (eq (treemacs-current-visibility) 'visible) pane-win)
        (progn
          (when (eq (treemacs-current-visibility) 'visible)
            (when-let* ((tw (treemacs-get-local-window)))
              (delete-window tw)))
          (when (window-live-p pane-win)
            (delete-window pane-win)))
      (let ((origin (selected-window)))
        (treemacs)
        (neon-pane-show)
        (when (window-live-p origin)
          (select-window origin))))))

;;;; Interactive buffer switcher for Neon buffers & log

(defun neon-switch-buffer ()
  "Switch to one of the open `*neon: ...*' buffers."
  (interactive)
  (let ((names (delq nil (mapcar (lambda (b)
                                   (when (string-prefix-p "*neon:" (buffer-name b))
                                     (buffer-name b)))
                                 (buffer-list)))))
    (if names
        (switch-to-buffer (completing-read "Neon buffer: " names nil t))
      (message "No *neon: ...* buffers open"))))

(defun neon-show-log ()
  "Open the `*neon-log*' activity buffer."
  (interactive)
  (pop-to-buffer (get-buffer-create "*neon-log*")))

;;;; Right-click Context Menu: Explain / Diagram / Ask with Neon

(defun neon--explain-target (&optional pos)
  "Capture (:file :buffer :start_line :end_line :symbol :scope :code) at POS or point.
Prefers active selection; else enclosing tree-sitter/Elisp defun; else line."
  (save-excursion
    (let* ((use-reg (use-region-p))
           (sym nil)
           (scope "line")
           beg end)
      (if use-reg
          (setq beg (region-beginning)
                end (region-end)
                scope "selection"
                sym (save-excursion (goto-char beg) (thing-at-point 'symbol t)))
        (when pos (goto-char pos))
        (setq sym (thing-at-point 'symbol t))
        (cond
         ((and (fboundp 'treesit-parser-list) (treesit-parser-list)
               (fboundp 'treesit-defun-at-point)
               (when-let* ((node (treesit-defun-at-point)))
                 (setq beg (treesit-node-start node)
                       end (treesit-node-end node)
                       scope "defun")
                 t)))
         ((when-let* ((bounds (bounds-of-thing-at-point 'defun)))
            (setq beg (car bounds)
                  end (cdr bounds)
                  scope "defun")
            t))
         (t
          (setq beg (line-beginning-position)
                end (line-end-position)
                scope "line"))))
      (let* ((start-line (line-number-at-pos beg))
             (end-line (line-number-at-pos
                        (if (and (> end beg) (save-excursion (goto-char end) (bolp)))
                            (1- end)
                          end)))
             (raw (buffer-substring-no-properties beg end))
             (code (if (> (length raw) 6000)
                       (concat (substring raw 0 6000) "\n... [truncated]")
                     raw)))
        (pulse-momentary-highlight-region beg (min (point-max) (1+ end)))
        (list :file (and buffer-file-name (expand-file-name buffer-file-name))
              :buffer (buffer-name)
              :start_line start-line
              :end_line end-line
              :symbol sym
              :scope scope
              :code code)))))

(defun neon--queue-explain (style &optional question pos target-session-id)
  "Queue an explain request of STYLE for code at POS/point/region.
Routes directly to TARGET-SESSION-ID (or active target) when listening, else
copies the prompt to the clipboard."
  (let* ((target (neon--explain-target pos))
         (file (plist-get target :file))
         (buf-name (plist-get target :buffer))
         (sline (plist-get target :start_line))
         (eline (plist-get target :end_line))
         (sym (plist-get target :symbol))
         (loc (if file
                  (if (> eline sline)
                      (format "%s:%d-%d" file sline eline)
                    (format "%s:%d" file sline))
                (format "buffer %s lines %d-%d" buf-name sline eline)))
         (subj (if (and sym (not (string-empty-p sym)))
                   (format "`%s` (%s)" sym loc)
                 loc))
         (prompt
          (pcase style
            ("annotate"
             (format "Explain %s using inline Emacs annotations (emacs_annotate with collapsible cards/pills)."
                     subj))
            ("diagram"
             (format "Build a clickable Emacs architecture diagram (emacs_show_diagram) explaining %s and how it connects to callers/callees/data flow."
                     subj))
            ("diagram+annotate"
             (format "Explain %s in Emacs with BOTH a clickable architecture diagram (emacs_show_diagram) and inline code annotations (emacs_annotate)."
                     subj))
            ("walkthrough"
             (format "Walk me through %s and its surrounding flow in Emacs using emacs_start_walkthrough with inline annotations."
                     subj))
            ("ask"
             (format "About %s: %s (reply with an inline annotation bubble directly on this code via emacs_annotate — no extra diagram unless asked)."
                     subj (or question "")))
            (_ (format "Explain %s visually in Emacs." subj)))))
    (setq neon--pending-request
          (append target
                  (list :style style
                        :question question
                        :prompt prompt
                        :created_at (format-time-string "%H:%M:%S"))))
    (when target-session-id
      (setq neon--target-session-id target-session-id))
    (let* ((event `(:type "explain_request"
                    :style ,style
                    :file ,(or file :null)
                    :buffer ,(or buf-name :null)
                    :start_line ,sline
                    :end_line ,eline
                    :symbol ,(or sym :null)
                    :scope ,(or (plist-get target :scope) "line")
                    :question ,(or question :null)
                    :prompt ,prompt
                    :code ,(or (plist-get target :code) "")))
           (dispatch (neon--dispatch-event event target-session-id))
           (status (car dispatch))
           (target-sess (cdr dispatch))
           (loc-short (if file
                          (format "%s:%d-%d" (file-name-nondirectory file) sline eline)
                        buf-name)))
      (neon--log "%s %s for %s"
                 (if (eq status 'sent) "Sent" "Queued")
                 style loc-short)
      (neon--schedule-pane-redraw)
      (if (eq status 'sent)
          (message "◆ Sent %s (%s) directly to %s!"
                   style loc-short (neon--session-short-name target-sess))
        (kill-new prompt)
        (if target-sess
            (message "◆ Copied %s prompt (%s) — %s is idle (arm listener for zero copy-paste)"
                     style loc-short (neon--session-short-name target-sess))
          (message "◆ Copied Neon %s prompt (%s) — paste into Neon / Claude Code"
                   style loc-short))))))

(defun neon-explain-inline ()
  "Queue an inline-annotation explanation (`emacs_annotate') for selection/defun at point."
  (interactive)
  (neon--queue-explain "annotate"))

(defun neon-explain-diagram ()
  "Queue a clickable architecture diagram (`emacs_show_diagram') for selection/defun at point."
  (interactive)
  (neon--queue-explain "diagram"))

(defun neon-explain-both ()
  "Queue both a clickable diagram and inline annotations for selection/defun at point."
  (interactive)
  (neon--queue-explain "diagram+annotate"))

(defun neon-explain-walkthrough ()
  "Queue a multi-stop guided walkthrough (`emacs_start_walkthrough') for selection/defun at point."
  (interactive)
  (neon--queue-explain "walkthrough"))

(defun neon-ask-at-point ()
  "Ask Neon / Claude Code a custom question about the selection/defun at point."
  (interactive)
  (let* ((sym (thing-at-point 'symbol t))
         (q (string-trim
             (read-string (if sym
                              (format "Ask Neon about `%s`: " sym)
                            "Ask Neon about this code: ")))))
    (when (string-empty-p q)
      (user-error "Empty question cancelled"))
    (neon--queue-explain "ask" q)))

(defun neon--ask-client-at-pos (pos &optional sess)
  "Prompt for a question about code at POS and send to SESS (or clipboard)."
  (let* ((sym (save-excursion (when (and pos (not (use-region-p))) (goto-char pos))
                              (thing-at-point 'symbol t)))
         (who (if sess (neon--session-short-name sess) "Neon"))
         (q (string-trim
             (read-string (if sym
                              (format "Ask %s about `%s`: " who sym)
                            (format "Ask %s about this code: " who))))))
    (unless (string-empty-p q)
      (neon--queue-explain "ask" q pos (and sess (plist-get sess :session_id))))))

(defun neon-context-menu (menu click)
  "Add a \"◆ Ask Neon\" right-click menu to pick an agent session and ask inline."
  (when (and (or buffer-file-name (derived-mode-p 'prog-mode 'text-mode 'conf-mode))
             (not (derived-mode-p 'treemacs-mode 'neon-pane-mode)))
    (neon--scan-sessions)
    (let* ((pos (posn-point (event-start click)))
           (sub (make-sparse-keymap "Ask Neon")))
      (define-key-after menu [neon-sep] '(menu-item "--"))
      (if neon--sessions
          (progn
            (let ((i 0))
              (dolist (sess neon--sessions)
                (let ((s sess)
                      (key (intern (format "neon-ask-sess-%d" (cl-incf i)))))
                  (define-key-after sub (vector key)
                    `(menu-item ,(neon--session-full-name s)
                                ,(lambda () (interactive) (neon--ask-client-at-pos pos s))
                                :help "Ask this agent session for an inline annotation bubble")))))
            (define-key-after menu [neon-ask-submenu]
              `(menu-item "◆ Ask Neon" ,sub)))
        (define-key-after menu [neon-ask-direct]
          `(menu-item "◆ Ask Neon… (clipboard)"
                      ,(lambda () (interactive) (neon--ask-client-at-pos pos nil))
                      :help "Ask about this code (copies prompt to clipboard)")))
      (when (and (boundp 'neon-review--session) neon-review--session
                 (fboundp 'neon-review-add-comment))
        (define-key-after menu [neon-review-comment]
          `(menu-item "✎ Add Review Comment Here"
                      ,(lambda () (interactive)
                         (when (and pos (not (use-region-p))) (goto-char pos))
                         (neon-review-add-comment))
                      :help "Open the multiline review comment composer at this line")))))
  menu)

(add-hook 'context-menu-functions #'neon-context-menu 60)

;;;; F2 Transient Menu

(transient-define-prefix neon-menu ()
  "Neon (Antigravity) Emacs control."
  [["Neon"
    ("r" "Code review…" neon-review-menu)
    ("t" "Target agent…" neon-select-target-session)
    ("b" "Switch *neon:* buffer" neon-switch-buffer)
    ("n" "Next tour stop" neon-walkthrough-next :if (lambda () neon--walkthrough))
    ("p" "Previous tour stop" neon-walkthrough-prev :if (lambda () neon--walkthrough))
    ("c" "Clear highlights" neon-clear)
    ("l" "Activity log" neon-show-log)]
   ["Explain at Point"
    ("e" "Explain inline (cards)" neon-explain-inline)
    ("d" "Architecture diagram" neon-explain-diagram)
    ("E" "Diagram + inline cards" neon-explain-both)
    ("w" "Guided walkthrough" neon-explain-walkthrough)
    ("?" "Ask Neon…" neon-ask-at-point)]
   ["Layout"
    ("1" "Single window" neon-layout-single)
    ("2" "Code + Magit" neon-layout-review)
    ("3" "Code + Julia REPL" neon-layout-repl)]])

;;;; Startup hook

(require 'neon-review nil t)

(when neon-auto-start-server
  (add-hook 'emacs-startup-hook #'neon-ensure-server))

(provide 'neon-bridge)
;;; neon-bridge.el ends here
