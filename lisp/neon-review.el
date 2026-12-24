;;; neon-review.el --- Interactive commit-by-commit code review in Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; Provides a live, interactive code review workflow controlled by Neon
;; (Antigravity) or Claude Code via `lisp/neon-bridge.el' and the Emacs MCP
;; server (`bin/emacs-mcp-server.py'):
;;
;;   - Global change-anatomy diagram + clickable commit stack (`*neon-review*')
;;   - Per-commit clickable architecture diagram + side-by-side Magit commit diff
;;   - Per-commit guided walkthroughs with inline annotation cards
;;   - Reviewer inline comments at point/region (works in source & Magit diffs)
;;   - Per-commit verdicts (approve / request changes) + sign-off + Submit handoff
;;   - Persists review state to `<git-dir>/neon-review.json' across restarts
;;
;; Entry points: `C-c r' or `F2 r' opens `neon-review-menu'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'project)
(require 'pulse)
(require 'seq)
(require 'subr-x)
(require 'transient)

(declare-function magit-show-commit "magit-diff")
(declare-function magit-toplevel "magit-git")
(declare-function magit-git-dir "magit-git")
(declare-function magit-diff-hunk-file "magit-diff")
(declare-function magit-diff-hunk-line "magit-diff")
(declare-function magit-display-buffer-same-window-except-diff-v1 "magit-mode")
(declare-function neon--editing-window "neon-bridge")
(declare-function neon--maybe-raise "neon-bridge")
(declare-function neon--log "neon-bridge")
(declare-function neon--json "neon-bridge")
(declare-function neon--dispatch-event "neon-bridge")
(declare-function neon--session-short-name "neon-bridge")
(declare-function neon--schedule-pane-redraw "neon-bridge")
(declare-function neon--diagram-colorize-chrome "neon-bridge")
(declare-function neon--wrap-text "neon-bridge")
(declare-function neon--render-markdown-lines "neon-bridge")
(declare-function neon-bridge-show-diagram "neon-bridge")
(declare-function neon-bridge-start-walkthrough "neon-bridge")
(declare-function neon-layout-single "neon-bridge")
(declare-function neon-diagram-follow "neon-bridge")
(defvar neon--diagram-colors)
(defvar magit-display-buffer-function)

;;;; Faces

(defface neon-review-approved-face
  '((((class color) (background dark)) :foreground "#a6e3a1" :weight bold)
    (t :inherit success :weight bold))
  "Face for approved commits and resolved comments.")

(defface neon-review-changes-face
  '((((class color) (background dark)) :foreground "#f38ba8" :weight bold)
    (t :inherit error :weight bold))
  "Face for commits with requested changes and open reviewer comments.")

(defface neon-review-pending-face
  '((((class color) (background dark)) :foreground "#f9e2af" :weight bold)
    (t :inherit warning :weight bold))
  "Face for pending commits in a review.")

(defface neon-review-heading-face
  '((((class color) (background dark)) :foreground "#cba6f7" :weight bold :height 1.15)
    (t :inherit bold :height 1.15))
  "Face for section headings in `*neon-review*'.")

(defface neon-review-muted-face
  '((((class color) (background dark)) :foreground "#6c7086")
    (t :inherit shadow))
  "Face for muted metadata in `*neon-review*'.")

(defface neon-review-current-face
  '((((class color) (background dark)) :background "#313244" :extend t)
    (t :inherit highlight :extend t))
  "Face highlighting the selected commit row in `*neon-review*'.")

(defface neon-review-diff-added-face
  '((((class color) (background dark)) :background "#1f332a" :extend t)
    (t :background "#dafbe1" :extend t))
  "Subtle background tint for added/modified lines preserving syntax highlighting.")

(defface neon-review-diff-added-fringe-face
  '((((class color) (background dark)) :foreground "#a6e3a1")
    (t :inherit success))
  "Fringe indicator face for added lines in `neon-review-diff-mode'.")

(defface neon-review-diff-removed-face
  '((((class color) (background dark)) :background "#35212b" :foreground "#eba0ac" :extend t)
    (t :background "#ffebe9" :foreground "#82071e" :extend t))
  "Face for virtual deleted lines rendered inline in `neon-review-diff-mode'.")

(defface neon-review-diff-removed-prefix-face
  '((((class color) (background dark)) :background "#35212b" :foreground "#f38ba8" :weight bold)
    (t :background "#ffebe9" :foreground "#cf222e" :weight bold))
  "Face for the `- ' marker on virtual deleted lines.")

(defface neon-review-diff-header-face
  '((((class color) (background dark)) :background "#24273a" :foreground "#cba6f7" :weight bold)
    (t :inherit header-line :weight bold))
  "Header-line banner face for `neon-review-diff-mode'.")

;;;; State

(defconst neon-review--buffer-name "*neon-review*")

(defvar neon-review--session nil
  "Active code review session plist, or nil when no review is active.")

(defvar neon-review--comment-overlays nil
  "Overlays displaying reviewer inline comments in visited source buffers.")

(defconst neon-review--empty-tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  "Git's canonical empty tree SHA for diffing root commits.")

(defvar-local neon-review--diff-overlays nil
  "Inline commit diff overlays active in this buffer.")

(defvar-local neon-review--diff-hunks nil
  "Vector of (:line INT :end-line INT :removed BOOL) hunks for this buffer.")

(defvar-local neon-review--diff-sha nil
  "Commit SHA whose inline diff is displayed in this buffer.")

(defvar-local neon-review--diff-file nil
  "Canonical file path for this review buffer (supports virtual revision buffers).")

(defvar-local neon-review--diff-relpath nil
  "Repository-relative path for this review buffer.")

(defvar-local neon-review--diff-prev-read-only nil
  "Saved `buffer-read-only' before entering `neon-review-diff-mode'.")

(defvar-local neon-review--diff-prev-header-line nil
  "Saved `header-line-format' before entering `neon-review-diff-mode'.")

;;;; Helpers

(defun neon-review--status-glyph (status)
  "Return a propertized status icon for commit STATUS."
  (pcase status
    ("approved" (propertize "✓" 'face 'neon-review-approved-face))
    ("changes_requested" (propertize "✎" 'face 'neon-review-changes-face))
    (_ (propertize "○" 'face 'neon-review-pending-face))))

(defun neon-review--status-label (status)
  "Return a propertized human label for review STATUS."
  (pcase status
    ("approved" (propertize "APPROVED" 'face 'neon-review-approved-face))
    ("changes_requested" (propertize "CHANGES REQUESTED" 'face 'neon-review-changes-face))
    (_ (propertize "IN REVIEW" 'face 'neon-review-pending-face))))

(defun neon-review--short-sha (sha)
  "Return a 7-character short SHA string for SHA."
  (if (and (stringp sha) (> (length sha) 7))
      (substring sha 0 7)
    (or sha "")))

(defun neon-review--commits ()
  "Return the vector of commits in the active review session."
  (plist-get neon-review--session :commits))

(defun neon-review--current-commit ()
  "Return the currently selected commit plist, or nil."
  (when neon-review--session
    (let* ((commits (neon-review--commits))
           (idx (or (plist-get neon-review--session :index) 0)))
      (when (and (vectorp commits) (> (length commits) 0))
        (aref commits (max 0 (min idx (1- (length commits)))))))))

(defun neon-review--comments-for-commit (sha &optional only-open)
  "Return review comments associated with SHA (or all if SHA is nil)."
  (seq-filter
   (lambda (c)
     (and (or (null sha)
              (equal (plist-get c :commit) sha)
              (equal (neon-review--short-sha (plist-get c :commit))
                     (neon-review--short-sha sha)))
          (or (not only-open) (not (plist-get c :resolved)))))
   (plist-get neon-review--session :comments)))

(defun neon-review--recompute-verdict ()
  "Update `:overall_verdict' on `neon-review--session' from commit states."
  (when neon-review--session
    (let* ((commits (append (neon-review--commits) nil))
           (open-comments (seq-filter (lambda (c) (not (plist-get c :resolved)))
                                      (plist-get neon-review--session :comments)))
           (any-changes (or (seq-some (lambda (c) (equal (plist-get c :status) "changes_requested"))
                                      commits)
                            (and (plist-get neon-review--session :submitted)
                                 (> (length open-comments) 0))))
           (all-approved (and commits
                              (seq-every-p (lambda (c) (equal (plist-get c :status) "approved"))
                                           commits)
                              (null open-comments))))
      (plist-put neon-review--session :overall_verdict
                 (cond (any-changes "changes_requested")
                       (all-approved "approved")
                       (t "in_review"))))))

(defun neon-review--summary-counts ()
  "Return plist of review progress counts."
  (let* ((commits (append (neon-review--commits) nil))
         (total (length commits))
         (approved (cl-count-if (lambda (c) (equal (plist-get c :status) "approved")) commits))
         (changes (cl-count-if (lambda (c) (equal (plist-get c :status) "changes_requested")) commits))
         (pending (- total approved changes))
         (open-comments (cl-count-if (lambda (c) (not (plist-get c :resolved)))
                                     (plist-get neon-review--session :comments))))
    (list :total total
          :approved approved
          :changes_requested changes
          :pending pending
          :open_comments open-comments)))

;;;; Persistence in <git-dir>/neon-review.json (untracked, survives restarts)

(defun neon-review--state-file (&optional repo)
  "Return the persistence file path inside REPO's git directory, or nil."
  (let ((dir (or repo (and neon-review--session (plist-get neon-review--session :repo)))))
    (when (and dir (file-directory-p dir))
      (let ((git-dir (or (ignore-errors
                           (let ((default-directory dir))
                             (require 'magit)
                             (magit-git-dir)))
                         (let ((dotgit (expand-file-name ".git" dir)))
                           (when (file-directory-p dotgit) dotgit)))))
        (when (and git-dir (file-directory-p git-dir))
          (expand-file-name "neon-review.json" git-dir))))))

(defun neon-review--json-normalize (val)
  "Convert Elisp data VAL into a structure safe for `json-serialize'."
  (cond
   ((null val) :null)
   ((eq val t) t)
   ((eq val :false) :false)
   ((eq val :null) :null)
   ((vectorp val) (vconcat (mapcar #'neon-review--json-normalize val)))
   ((and (consp val) (keywordp (car val)))
    (let ((out nil))
      (while val
        (let ((k (pop val))
              (v (pop val)))
          (push k out)
          (push (neon-review--json-normalize v) out)))
      (nreverse out)))
   ((listp val) (vconcat (mapcar #'neon-review--json-normalize val)))
   (t val)))

(defun neon-review--save ()
  "Persist `neon-review--session' to `<git-dir>/neon-review.json' if possible."
  (when-let* ((session neon-review--session)
              (file (neon-review--state-file)))
    (ignore-errors
      (let ((coding-system-for-write 'utf-8))
        (with-temp-file file
          (insert (neon--json (neon-review--json-normalize session)))
          (insert "\n"))))))

(defun neon-review-resume (&optional directory)
  "Load a saved review session from DIRECTORY (or current project) and show it."
  (interactive)
  (let* ((dir (or directory
                  (when-let* ((p (project-current nil))) (project-root p))
                  default-directory))
         (file (neon-review--state-file dir)))
    (unless (and file (file-exists-p file))
      (user-error "No saved Neon review found for %s" dir))
    (let* ((raw (with-temp-buffer
                  (insert-file-contents file)
                  (buffer-string)))
           (parsed (json-parse-string raw
                                      :object-type 'plist
                                      :array-type 'array
                                      :null-object nil
                                      :false-object nil)))
      ;; Convert :comments, :glossary, and :overview_links back to lists for easy mutation.
      (plist-put parsed :comments (append (plist-get parsed :comments) nil))
      (plist-put parsed :overview_links (append (plist-get parsed :overview_links) nil))
      (plist-put parsed :glossary (append (plist-get parsed :glossary) nil))
      (let ((commits (plist-get parsed :commits)))
        (dotimes (i (length commits))
          (let ((c (aref commits i)))
            (plist-put c :files (append (plist-get c :files) nil))
            (plist-put c :links (append (plist-get c :links) nil))
            (plist-put c :glossary (append (plist-get c :glossary) nil)))))
      (setq neon-review--session parsed)
      (neon-review--refresh-all-comment-overlays)
      (neon-review-show-overview)
      (neon--schedule-pane-redraw)
      (message "Resumed review: %s" (plist-get parsed :title)))))

;;;; Inline Reviewer Comment Overlays

(defun neon-review--clear-comment-overlays ()
  "Remove all reviewer comment overlays."
  (dolist (ov neon-review--comment-overlays)
    (when (overlayp ov) (delete-overlay ov)))
  (setq neon-review--comment-overlays nil))

(defun neon-review--wrap-multiline (text width)
  "Wrap multiline TEXT to lines of at most WIDTH chars, preserving indentation."
  (let ((out nil))
    (dolist (para (split-string (or text "") "\n"))
      (if (string-match-p "^[ \t]*$" para)
          (push "" out)
        (let* ((lead (if (string-match "^\\([ \t]+\\)" para) (match-string 1 para) ""))
               (rest (substring para (length lead)))
               (words (split-string rest " +" t))
               (line lead))
          (dolist (word words)
            (cond
             ((string= line lead) (setq line (concat lead word)))
             ((<= (+ (length line) 1 (length word)) width)
              (setq line (concat line " " word)))
             (t
              (push line out)
              (setq line (concat lead word)))))
          (push line out))))
    (or (nreverse out) '(""))))

(defun neon-review--render-comment-card (indent comment &optional drafting)
  "Render a Catppuccin reviewer comment card for COMMENT with INDENT.
When DRAFTING is non-nil, render as a live preview badge while editing."
  (let* ((id (plist-get comment :id))
         (text (or (plist-get comment :text) ""))
         (resolved (and (not drafting) (plist-get comment :resolved)))
         (res-note (plist-get comment :resolution_note))
         (hex (cond (drafting "#b4befe")
                    (resolved "#a6e3a1")
                    (t "#fab387")))
         (border-face `(:foreground ,hex))
         (title-face `(:foreground ,hex :weight bold :background "#24273a"))
         (body-face '(:foreground "#cdd6f4" :background "#24273a" :slant italic))
         (hint-face '(:foreground "#6c7086" :background "#24273a")))
    (if resolved
        (concat indent
                (propertize (format "╭─ ✓ Review #%d resolved%s ─╮"
                                    id
                                    (if (and res-note (not (string-empty-p res-note)))
                                        (concat ": " res-note)
                                      ""))
                            'face title-face
                            'help-echo (format "Original comment:\n%s" text))
                "\n")
      (let* ((title (if drafting
                        (format "✎ Drafting Comment #%d" id)
                      (format "✎ Review Comment #%d" id)))
             (hint (if drafting " (live)" " (click to edit)"))
             (empty-draft (and drafting (string-empty-p (string-trim text))))
             (display-text (if empty-draft
                               "(type your comment below — C-c C-c / C-RET to save)"
                             (if drafting (concat text "▏") text)))
             (width 66)
             (rows (if empty-draft
                       (list (cons (propertize display-text 'face hint-face) hint-face))
                     (neon--render-markdown-lines display-text width 'neon-card-body-face)))
             (header-len (+ (string-width title) (string-width hint)))
             (inner-w (max width (+ header-len 6)
                           (if rows (apply #'max (mapcar (lambda (r) (string-width (car r))) rows)) 0)))
             (pad-len (max 2 (- inner-w header-len 3)))
             (click-map (unless drafting
                          (let ((m (make-sparse-keymap)))
                            (define-key m [mouse-1]
                                        (lambda () (interactive)
                                          (neon-review-edit-comment id)))
                            m)))
             (title-chunk
              (if click-map
                  (propertize (concat title (propertize hint 'face hint-face) " ")
                              'face title-face
                              'mouse-face 'highlight
                              'keymap click-map
                              'pointer 'hand
                              'help-echo "Click to edit or delete this review comment")
                (concat (propertize title 'face title-face)
                        (propertize (concat hint " ") 'face hint-face))))
             (header (concat indent
                             (propertize "╭─ " 'face border-face)
                             title-chunk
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

(defun neon-review--apply-comment-overlays-to-buffer (buf)
  "Render active review comments onto BUF if its file matches."
  (when (and neon-review--session (buffer-live-p buf))
    (when-let* ((raw-file (or (buffer-file-name buf)
                              (buffer-local-value 'neon-review--diff-file buf))))
      (let* ((file (expand-file-name raw-file))
             (matching (seq-filter
                        (lambda (c)
                          (and (plist-get c :file)
                               (string= (expand-file-name (plist-get c :file)) file)))
                        (plist-get neon-review--session :comments))))
        (with-current-buffer buf
          ;; Remove stale overlays for this buffer first
          (setq neon-review--comment-overlays
                (seq-remove (lambda (ov)
                              (when (and (overlayp ov) (eq (overlay-buffer ov) buf))
                                (delete-overlay ov)
                                t))
                            neon-review--comment-overlays))
          (dolist (comment matching)
            (let ((line (max 1 (or (plist-get comment :line) 1)))
                  (end-line (plist-get comment :end_line)))
              (save-excursion
                (goto-char (point-min))
                (forward-line (1- line))
                (let* ((beg (line-beginning-position))
                       (indent (save-excursion
                                 (while (and (not (eobp)) (looking-at-p "^[ \t]*$"))
                                   (forward-line 1))
                                 (let ((b (line-beginning-position)))
                                   (skip-chars-forward " \t")
                                   (buffer-substring-no-properties b (point)))))
                       (ov (make-overlay beg beg buf)))
                  (overlay-put ov 'neon-review-comment t)
                  (overlay-put ov 'neon-review-comment-id (plist-get comment :id))
                  (overlay-put ov 'before-string (neon-review--render-comment-card indent comment))
                  (push ov neon-review--comment-overlays)
                  (when (and end-line (>= end-line line) (not (plist-get comment :resolved)))
                    (forward-line (- end-line line))
                    (let ((hov (make-overlay beg (min (point-max) (1+ (line-end-position))) buf)))
                      (overlay-put hov 'face '(:background "#3b2c38" :extend t))
                      (overlay-put hov 'priority 95)
                      (overlay-put hov 'neon-review-comment t)
                      (push hov neon-review--comment-overlays))))))))))))

(defun neon-review--refresh-all-comment-overlays ()
  "Re-apply reviewer comment overlays across all open file and review buffers."
  (neon-review--clear-comment-overlays)
  (when neon-review--session
    (dolist (buf (buffer-list))
      (when (or (buffer-file-name buf)
                (buffer-local-value 'neon-review--diff-file buf))
        (neon-review--apply-comment-overlays-to-buffer buf)))))

(defun neon-review--on-find-file ()
  "Show any active review comments when opening a file during a review."
  (when neon-review--session
    (neon-review--apply-comment-overlays-to-buffer (current-buffer))))

(add-hook 'find-file-hook #'neon-review--on-find-file)

;;;; Clickable Diagram Rendering Helper (shared inside `*neon-review*')

(defun neon-review--insert-clickable-diagram (content links)
  "Insert Unicode diagram CONTENT with clickable LINKS at point."
  (let ((start (point)))
    (insert content)
    (unless (bolp) (insert "\n"))
    (let ((end (point)))
      (save-restriction
        (narrow-to-region start end)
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
                        (mend (match-end 0)))
                    (if file
                        (progn
                          (make-text-button
                           beg mend
                           'face `(:foreground ,hex :weight bold :underline t)
                           'mouse-face 'highlight
                           'help-echo (format "Click or RET -> %s:%s"
                                              (file-name-nondirectory file) (or line 1))
                           'action (lambda (_btn) (neon-diagram-follow))
                           'follow-link t)
                          (add-text-properties beg mend
                                               (list 'neon-link-file (expand-file-name file)
                                                     'neon-link-line line)))
                      (put-text-property beg mend 'face `(:foreground ,hex :weight bold)))))))))
        (goto-char (point-max))))))

(defun neon-review--insert-glossary (entries &optional width)
  "Insert a formatted Glossary section for ENTRIES (`:term' / `:definition')."
  (when (and entries (> (length entries) 0))
    (let ((w (or width 74)))
      (insert (propertize "Glossary\n" 'face 'neon-review-heading-face))
      (insert (propertize (make-string w ?─) 'face 'neon-review-muted-face) "\n")
      (dolist (item entries)
        (let* ((term (or (plist-get item :term) ""))
               (def (or (plist-get item :definition) ""))
               (lines (neon-review--wrap-multiline def (max 36 (- w (length term) 6)))))
          (insert "  "
                  (propertize term 'face '(:foreground "#f9e2af" :weight bold))
                  (propertize " — " 'face 'neon-review-muted-face)
                  (propertize (or (car lines) "") 'face '(:foreground "#cdd6f4"))
                  "\n")
          (dolist (cont (cdr lines))
            (insert (make-string (+ 5 (length term)) ?\s)
                    (propertize cont 'face '(:foreground "#cdd6f4"))
                    "\n"))))
      (insert "\n"))))

;;;; Overview Buffer (`*neon-review*')

(defvar-keymap neon-review-mode-map
  :parent special-mode-map
  "RET" #'neon-review-activate-at-point
  "<mouse-1>" #'neon-review-activate-at-point
  "TAB" #'forward-button
  "<backtab>" #'backward-button
  "n" #'neon-review-next-commit
  "p" #'neon-review-prev-commit
  "d" #'neon-review-show-commit-diff
  "m" #'neon-review-show-commit-diagram
  "w" #'neon-review-walk-commit
  "c" #'neon-review-add-comment
  "a" #'neon-review-approve-commit
  "x" #'neon-review-request-changes
  "u" #'neon-review-reset-commit
  "A" #'neon-review-approve-all
  "S" #'neon-review-submit
  "E" #'neon-review-edit-comment-at-point
  "r" #'neon-review-toggle-comment-resolved-at-point
  "D" #'neon-review-delete-comment-at-point
  "g" #'neon-review-redraw)

(define-derived-mode neon-review-mode special-mode "Neon-Review"
  "Interactive global code review dashboard and change anatomy."
  (setq-local truncate-lines t)
  (display-line-numbers-mode -1))

(defun neon-review-redraw ()
  "Redraw `*neon-review*' and the `*neon*' sidebar pane."
  (interactive)
  (when-let* ((buf (get-buffer neon-review--buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t)
            (saved-line (line-number-at-pos)))
        (erase-buffer)
        (if (not neon-review--session)
            (insert (propertize "No active code review session.\n" 'face 'neon-review-muted-face)
                    "\nStart one from Neon / Claude Code (`code-review` skill) or run `M-x neon-review-resume`.\n")
          (neon-review--recompute-verdict)
          (let* ((title (or (plist-get neon-review--session :title) "Code Review"))
                 (base (plist-get neon-review--session :base))
                 (counts (neon-review--summary-counts))
                 (verdict (plist-get neon-review--session :overall_verdict))
                 (submitted (plist-get neon-review--session :submitted))
                 (diagram (plist-get neon-review--session :overview_diagram))
                 (links (plist-get neon-review--session :overview_links))
                 (glossary (plist-get neon-review--session :glossary))
                 (commits (neon-review--commits))
                 (cur-idx (or (plist-get neon-review--session :index) 0))
                 (comments (plist-get neon-review--session :comments)))
            ;; Header
            (insert (propertize (format "◆ Code Review: %s" title) 'face 'neon-review-heading-face)
                    "   "
                    (neon-review--status-label verdict)
                    (if submitted (propertize "  [SUBMITTED]" 'face 'neon-review-approved-face) "")
                    "\n")
            (insert (propertize
                     (format "  Base: %s   ·   %d/%d approved   ·   %d changes requested   ·   %d open comments\n"
                             (or base "HEAD")
                             (plist-get counts :approved)
                             (plist-get counts :total)
                             (plist-get counts :changes_requested)
                             (plist-get counts :open_comments))
                     'face 'neon-review-muted-face))
            (insert (propertize
                     "  Keys: [RET] inspect commit  [d] diff  [m] commit diagram  [w] walkthrough  [c] comment  [a] approve  [x] request changes  [A] approve all  [S] submit\n\n"
                     'face 'neon-review-muted-face))

            ;; Global Architecture Diagram
            (when (and diagram (not (string-empty-p diagram)))
              (neon-review--insert-clickable-diagram diagram links)
              (insert "\n"))

            ;; Dedicated Glossary
            (neon-review--insert-glossary glossary 78)

            ;; Commit Stack
            (insert (propertize "Commit Stack\n" 'face 'neon-review-heading-face))
            (insert (propertize (make-string 78 ?─) 'face 'neon-review-muted-face) "\n")
            (dotimes (i (length commits))
              (let* ((c (aref commits i))
                     (sha (neon-review--short-sha (plist-get c :sha)))
                     (subj (or (plist-get c :subject) ""))
                     (summary (plist-get c :summary))
                     (status (or (plist-get c :status) "pending"))
                     (vnote (plist-get c :verdict_note))
                     (files (plist-get c :files))
                     (has-diag (and (plist-get c :diagram)
                                    (not (string-empty-p (plist-get c :diagram)))))
                     (stops (plist-get c :stops))
                     (has-stops (and (vectorp stops) (> (length stops) 0)))
                     (c-comments (neon-review--comments-for-commit (plist-get c :sha) t))
                     (selected (= i cur-idx))
                     (prefix (if selected "▸ " "  "))
                     (row-beg (point)))
                (insert (propertize prefix 'face (if selected 'bold 'default))
                        (propertize (format "[%d/%d] " (1+ i) (length commits)) 'face 'neon-review-muted-face)
                        (neon-review--status-glyph status)
                        "  "
                        (propertize sha 'face '(:foreground "#89b4fa" :weight bold))
                        "  "
                        (propertize subj 'face (if selected 'bold 'default))
                        (if files
                            (propertize (format "  (%d %s)" (length files)
                                                (if (= (length files) 1) "file" "files"))
                                        'face 'neon-review-muted-face)
                          "")
                        (if has-diag (propertize "  [diagram]" 'face '(:foreground "#94e2d5")) "")
                        (if has-stops (propertize (format "  [%d stops]" (length stops)) 'face '(:foreground "#b4befe")) "")
                        "\n")
                (add-text-properties row-beg (point)
                                     (list 'neon-review-commit-index i
                                           'mouse-face 'highlight
                                           'help-echo "Click or RET to inspect commit (diagram + Magit diff)"))
                (when selected
                  (let ((ov (make-overlay row-beg (point))))
                    (overlay-put ov 'face 'neon-review-current-face)))
                (when (and summary (not (string-empty-p summary)))
                  (insert (propertize (format "           %s\n" summary) 'face 'neon-review-muted-face)))
                (when (or vnote c-comments)
                  (insert (propertize
                           (format "           ↳ %s%s\n"
                                   (if c-comments
                                       (format "%d open %s"
                                               (length c-comments)
                                               (if (= (length c-comments) 1) "comment" "comments"))
                                     "")
                                   (if vnote
                                       (format "%s%s" (if c-comments " · " "") vnote)
                                     ""))
                           'face 'neon-review-changes-face)))))

            ;; Review Comments
            (insert "\n" (propertize "Review Comments\n" 'face 'neon-review-heading-face))
            (insert (propertize (make-string 78 ?─) 'face 'neon-review-muted-face) "\n")
            (if (null comments)
                (insert (propertize "  (No inline comments yet — press `c` or `C-c r c` in any buffer or Magit diff to add one.)\n"
                                    'face 'neon-review-muted-face))
              (dolist (cm comments)
                (let* ((cid (plist-get cm :id))
                       (cfile (plist-get cm :file))
                       (cline (plist-get cm :line))
                       (cend (plist-get cm :end_line))
                       (ctext (plist-get cm :text))
                       (resolved (plist-get cm :resolved))
                       (csha (neon-review--short-sha (plist-get cm :commit)))
                       (loc (if cfile
                                (format "%s:%d%s"
                                        (file-name-nondirectory cfile)
                                        (or cline 1)
                                        (if (and cend (> cend (or cline 1)))
                                            (format "-%d" cend) ""))
                              "general"))
                       (beg (point)))
                  (insert (if resolved
                              (propertize (format "  ✓ #%d " cid) 'face 'neon-review-approved-face)
                            (propertize (format "  ✎ #%d " cid) 'face 'neon-review-changes-face))
                          (propertize (format "[%s] " (if (string-empty-p csha) "review" csha))
                                      'face 'neon-review-muted-face)
                          (propertize loc 'face '(:foreground "#89b4fa" :underline t))
                          " — "
                          (propertize ctext 'face (if resolved 'neon-review-muted-face 'default))
                          "\n")
                  (add-text-properties beg (point)
                                       (list 'neon-review-comment-id cid
                                             'neon-link-file (and cfile (expand-file-name cfile))
                                             'neon-link-line cline
                                             'mouse-face 'highlight
                                             'help-echo "Click or RET to jump; `r` toggle resolved; `D` delete")))))))
        (goto-char (point-min))
        (forward-line (max 0 (1- saved-line))))))
  (neon--schedule-pane-redraw))

(defun neon-review-show-overview (&optional raise)
  "Display `*neon-review*' in the main editing window."
  (interactive)
  (let ((buf (get-buffer-create neon-review--buffer-name))
        (win (neon--editing-window)))
    (with-current-buffer buf
      (unless (derived-mode-p 'neon-review-mode)
        (neon-review-mode)))
    (select-window win)
    (switch-to-buffer buf)
    (neon-review-redraw)
    (when raise (neon--maybe-raise t))))

;;;; Syntax-Highlighted Inline Commit Diff Mode (`neon-review-diff-mode')

(defun neon-review--git (repo &rest args)
  "Run git with ARGS in REPO; return (EXIT-CODE . STDOUT)."
  (let ((default-directory (file-name-as-directory (expand-file-name repo))))
    (with-temp-buffer
      (let ((code (apply #'process-file "git" nil t nil args)))
        (cons code (buffer-string))))))

(defun neon-review--parent-ref (repo sha)
  "Return parent ref for SHA in REPO, or git's empty tree for a root commit."
  (if (= 0 (car (neon-review--git repo "rev-parse" "--verify" "--quiet" (concat sha "^"))))
      (concat sha "^")
    neon-review--empty-tree))

(defun neon-review--commit-files (repo commit)
  "Return list of repo-relative files modified by COMMIT in REPO."
  (or (let ((fs (plist-get commit :files)))
        (when (and fs (> (length fs) 0))
          (mapcar (lambda (f)
                    (if (file-name-absolute-p f)
                        (file-relative-name f repo)
                      f))
                  fs)))
      (let* ((sha (plist-get commit :sha))
             (res (neon-review--git repo "diff-tree" "--no-commit-id" "--name-only" "-r" sha)))
        (when (= 0 (car res))
          (split-string (cdr res) "\n" t)))))

(defun neon-review--parse-file-hunks (repo sha relpath)
  "Parse unified=0 diff hunks for RELPATH in commit SHA of REPO.
Returns a list of plists: (:new-start INT :new-count INT :removed LIST)."
  (let* ((parent (neon-review--parent-ref repo sha))
         (res (neon-review--git repo "diff" "--no-color" "--unified=0"
                                parent sha "--" relpath))
         (hunks nil)
         (cur nil))
    (when (= 0 (car res))
      (dolist (line (split-string (cdr res) "\n"))
        (cond
         ((string-match "^@@ -[0-9]+\\(?:,[0-9]+\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@" line)
          (when cur (push cur hunks))
          (let ((ns (string-to-number (match-string 1 line)))
                (nc (if (match-string 2 line)
                        (string-to-number (match-string 2 line))
                      1)))
            (setq cur (list :new-start ns :new-count nc :removed nil))))
         ((and cur (string-prefix-p "-" line) (not (string-prefix-p "--- " line)))
          (plist-put cur :removed
                     (append (plist-get cur :removed) (list (substring line 1))))))))
    (when cur (push cur hunks))
    (nreverse hunks)))

(defun neon-review--clear-diff-overlays ()
  "Clear inline commit diff overlays in the current buffer."
  (dolist (ov neon-review--diff-overlays)
    (when (overlayp ov) (delete-overlay ov)))
  (setq neon-review--diff-overlays nil
        neon-review--diff-hunks nil))

(defun neon-review--diff-header-line ()
  "Build the header-line string for `neon-review-diff-mode'."
  (let* ((c (neon-review--current-commit))
         (idx (or (plist-get neon-review--session :index) 0))
         (total (if neon-review--session (length (neon-review--commits)) 0))
         (sha (neon-review--short-sha (or neon-review--diff-sha (and c (plist-get c :sha)))))
         (rel (or neon-review--diff-relpath
                  (and neon-review--diff-file (file-name-nondirectory neon-review--diff-file))
                  (buffer-name)))
         (nhunks (if (vectorp neon-review--diff-hunks) (length neon-review--diff-hunks) 0))
         (cur-hunk (neon-review--current-hunk-index))
         (hunk-str (cond
                    ((= nhunks 0) "no hunks")
                    (cur-hunk (format "hunk %d/%d" (1+ cur-hunk) nhunks))
                    (t (format "%d %s" nhunks (if (= nhunks 1) "hunk" "hunks")))))
         (status (neon-review--status-glyph (and c (plist-get c :status)))))
    (concat
     (propertize (format " ◆ Review [%d/%d] %s " (1+ idx) (max 1 total) sha)
                 'face 'neon-review-diff-header-face)
     status
     (propertize (format " %s (%s)  " rel hunk-str)
                 'face 'neon-review-diff-header-face)
     (propertize "[n/p:hunk f/b:file c:comment a:approve x:changes d:magit o:overview e:edit]"
                 'face '(:background "#24273a" :foreground "#a6adc8")))))

(defun neon-review--current-hunk-index ()
  "Return 0-based index of the hunk containing or nearest before point, or nil."
  (when (and (vectorp neon-review--diff-hunks) (> (length neon-review--diff-hunks) 0))
    (let ((ln (line-number-at-pos))
          (best nil))
      (dotimes (i (length neon-review--diff-hunks))
        (let* ((h (aref neon-review--diff-hunks i))
               (s (plist-get h :line))
               (e (plist-get h :end-line)))
          (when (and (>= ln s) (<= ln (max s e)))
            (setq best i))))
      best)))

(defun neon-review--apply-diff-overlays (repo sha relpath)
  "Apply syntax-preserving inline commit diff overlays for SHA/RELPATH."
  (neon-review--clear-diff-overlays)
  (let* ((hunks (neon-review--parse-file-hunks repo sha relpath))
         (total-lines (max 1 (count-lines (point-min) (point-max))))
         (whole-new-file (and (= (length hunks) 1)
                              (null (plist-get (car hunks) :removed))
                              (= (plist-get (car hunks) :new-start) 1)
                              (>= (plist-get (car hunks) :new-count) total-lines)))
         (nav-list nil))
    (save-excursion
      (dolist (h hunks)
        (let* ((ns (plist-get h :new-start))
               (nc (plist-get h :new-count))
               (removed (plist-get h :removed))
               (anchor-line (if (> nc 0) ns (max 1 (1+ ns))))
               (end-line (if (> nc 0) (+ ns nc -1) anchor-line)))
          (push (list :line anchor-line :end-line end-line) nav-list)
          ;; Render deleted lines as non-destructive virtual lines above anchor
          (when removed
            (goto-char (point-min))
            (forward-line (1- anchor-line))
            (let* ((pos (if (> anchor-line total-lines) (point-max) (line-beginning-position)))
                   (prefix-nl (if (and (= pos (point-max)) (not (bolp))) "\n" ""))
                   (rendered
                    (concat
                     prefix-nl
                     (mapconcat
                      (lambda (rl)
                        (concat
                         (propertize "- " 'face 'neon-review-diff-removed-prefix-face)
                         (propertize (concat rl "\n") 'face 'neon-review-diff-removed-face)))
                      removed "")))
                   (ov (make-overlay pos pos)))
              (overlay-put ov 'before-string rendered)
              (overlay-put ov 'priority 80)
              (overlay-put ov 'neon-review-diff t)
              (push ov neon-review--diff-overlays)))
          ;; Highlight added/modified lines while preserving full syntax highlighting
          (when (> nc 0)
            (goto-char (point-min))
            (forward-line (max 0 (1- ns)))
            (let ((beg (line-beginning-position)))
              (forward-line (max 0 (1- nc)))
              (let* ((end (min (point-max) (1+ (line-end-position))))
                     (ov (make-overlay beg end)))
                (unless whole-new-file
                  (overlay-put ov 'face 'neon-review-diff-added-face))
                (overlay-put ov 'priority 50)
                (overlay-put ov 'neon-review-diff t)
                (push ov neon-review--diff-overlays))
              ;; Add green left-fringe bars per added line without shifting indentation
              (goto-char beg)
              (dotimes (_ nc)
                (unless (eobp)
                  (let* ((lbeg (line-beginning-position))
                         (fov (make-overlay lbeg lbeg)))
                    (overlay-put fov 'before-string
                                 (propertize " " 'display
                                             '(left-fringe vertical-bar neon-review-diff-added-fringe-face)))
                    (overlay-put fov 'neon-review-diff t)
                    (push fov neon-review--diff-overlays))
                  (forward-line 1))))))))
    (setq neon-review--diff-hunks (vconcat (nreverse nav-list)))))

(defvar-keymap neon-review-diff-mode-map
  :doc "Single-key review bindings inside syntax-highlighted inline commit diff buffers."
  "n" #'neon-review-diff-next-hunk
  "p" #'neon-review-diff-prev-hunk
  "f" #'neon-review-diff-next-file
  "]" #'neon-review-diff-next-file
  "b" #'neon-review-diff-prev-file
  "[" #'neon-review-diff-prev-file
  "c" #'neon-review-add-comment
  "a" #'neon-review-approve-commit
  "x" #'neon-review-request-changes
  "N" #'neon-review-next-commit
  "P" #'neon-review-prev-commit
  "w" #'neon-review-walk-commit
  "d" #'neon-review-show-commit-diff
  "m" #'neon-review-show-commit-diagram
  "o" #'neon-review-show-overview
  "S" #'neon-review-submit
  "e" #'neon-review-diff-edit
  "q" #'neon-review-diff-quit)

(define-minor-mode neon-review-diff-mode
  "Syntax-highlighted inline commit diff and single-key code review mode."
  :lighter " ReviewDiff"
  :keymap neon-review-diff-mode-map
  (if neon-review-diff-mode
      (progn
        (setq neon-review--diff-prev-read-only buffer-read-only
              neon-review--diff-prev-header-line header-line-format
              buffer-read-only t
              header-line-format '(:eval (neon-review--diff-header-line))))
    (neon-review--clear-diff-overlays)
    (setq buffer-read-only neon-review--diff-prev-read-only
          header-line-format neon-review--diff-prev-header-line
          neon-review--diff-sha nil)))

(defun neon-review-diff-edit ()
  "Exit read-only `neon-review-diff-mode' to edit the buffer normally."
  (interactive)
  (if (not buffer-file-name)
      (let ((real neon-review--diff-file)
            (ln (line-number-at-pos)))
        (neon-review-diff-mode -1)
        (when (and real (file-exists-p real))
          (find-file real)
          (goto-char (point-min))
          (forward-line (max 0 (1- ln)))))
    (neon-review-diff-mode -1)
    (message "Exited review mode — buffer is now editable (C-c r for review menu)")))

(defun neon-review-diff-quit ()
  "Exit `neon-review-diff-mode' and return to `*neon-review*'."
  (interactive)
  (neon-review-diff-mode -1)
  (neon-review-show-overview))

(defun neon-review--open-commit-file (repo sha relpath &optional target-line win)
  "Open RELPATH at commit SHA in WIN with syntax-highlighted inline diff overlays.
Uses the live working-tree buffer when unchanged since SHA, otherwise a
syntax-highlighted revision buffer."
  (let* ((abs (expand-file-name relpath repo))
         (same-as-wt (and (file-exists-p abs)
                          (= 0 (car (neon-review--git repo "diff" "--quiet" sha "--" relpath)))))
         (buf (if same-as-wt
                  (find-file-noselect abs)
                (let* ((short (neon-review--short-sha sha))
                       (bname (format "*review: %s@%s*" (file-name-nondirectory relpath) short))
                       (b (get-buffer-create bname))
                       (show (neon-review--git repo "show" (format "%s:%s" sha relpath)))
                       (deleted (/= 0 (car show)))
                       (content (if (not deleted)
                                    (cdr show)
                                  (cdr (neon-review--git repo "show"
                                                         (format "%s:%s"
                                                                 (neon-review--parent-ref repo sha)
                                                                 relpath))))))
                  (with-current-buffer b
                    (let ((inhibit-read-only t))
                      (erase-buffer)
                      (insert (or content "")))
                    (let ((buffer-file-name abs))
                      (ignore-errors (set-auto-mode)))
                    (goto-char (point-min)))
                  b))))
    (when (window-live-p win) (select-window win))
    (switch-to-buffer buf)
    (with-current-buffer buf
      (when neon-review-diff-mode (neon-review-diff-mode -1))
      (setq neon-review--diff-sha sha
            neon-review--diff-file abs
            neon-review--diff-relpath relpath)
      (neon-review-diff-mode 1)
      (neon-review--apply-diff-overlays repo sha relpath)
      (neon-review--apply-comment-overlays-to-buffer buf)
      (let ((ln (or target-line
                    (and (vectorp neon-review--diff-hunks)
                         (> (length neon-review--diff-hunks) 0)
                         (plist-get (aref neon-review--diff-hunks 0) :line))
                    1)))
        (goto-char (point-min))
        (forward-line (max 0 (1- ln)))
        (recenter 6)
        (pulse-momentary-highlight-one-line (point))))
    buf))

(defun neon-review-diff-next-hunk ()
  "Jump to the next diff hunk in this file, or advance to the next commit file."
  (interactive)
  (let* ((hunks neon-review--diff-hunks)
         (ln (line-number-at-pos))
         (next (and (vectorp hunks)
                    (seq-find (lambda (h) (> (plist-get h :line) ln)) hunks))))
    (if next
        (progn
          (goto-char (point-min))
          (forward-line (max 0 (1- (plist-get next :line))))
          (recenter 6)
          (pulse-momentary-highlight-one-line (point))
          (force-mode-line-update))
      (if (neon-review-diff-next-file t)
          nil
        (message "End of changes in this commit — press `a` to approve or `x` to request changes")))))

(defun neon-review-diff-prev-hunk ()
  "Jump to the previous diff hunk in this file, or step to the previous commit file."
  (interactive)
  (let* ((hunks neon-review--diff-hunks)
         (ln (line-number-at-pos))
         (prev (and (vectorp hunks)
                    (seq-find (lambda (h) (< (plist-get h :line) ln))
                              (reverse (append hunks nil))))))
    (if prev
        (progn
          (goto-char (point-min))
          (forward-line (max 0 (1- (plist-get prev :line))))
          (recenter 6)
          (pulse-momentary-highlight-one-line (point))
          (force-mode-line-update))
      (if (neon-review-diff-prev-file t)
          nil
        (message "At first hunk of this commit")))))

(defun neon-review-diff-next-file (&optional quiet-at-end)
  "Open the next file modified in the current commit."
  (interactive)
  (when-let* ((c (neon-review--current-commit))
              (repo (plist-get neon-review--session :repo))
              (files (neon-review--commit-files repo c)))
    (let* ((pos (or (cl-position neon-review--diff-relpath files :test #'equal) -1))
           (next-pos (1+ pos)))
      (if (< next-pos (length files))
          (progn
            (neon-review--open-commit-file repo (plist-get c :sha)
                                           (nth next-pos files) nil (selected-window))
            (message "File %d/%d: %s" (1+ next-pos) (length files) (nth next-pos files))
            t)
        (unless quiet-at-end
          (message "Already at last file (%d/%d) in this commit" (length files) (length files)))
        nil))))

(defun neon-review-diff-prev-file (&optional jump-last-hunk)
  "Open the previous file modified in the current commit."
  (interactive)
  (when-let* ((c (neon-review--current-commit))
              (repo (plist-get neon-review--session :repo))
              (files (neon-review--commit-files repo c)))
    (let* ((pos (or (cl-position neon-review--diff-relpath files :test #'equal) 0))
           (prev-pos (1- pos)))
      (if (>= prev-pos 0)
          (let ((buf (neon-review--open-commit-file repo (plist-get c :sha)
                                                    (nth prev-pos files) nil (selected-window))))
            (when jump-last-hunk
              (with-current-buffer buf
                (when (and (vectorp neon-review--diff-hunks)
                           (> (length neon-review--diff-hunks) 0))
                  (let ((last (aref neon-review--diff-hunks (1- (length neon-review--diff-hunks)))))
                    (goto-char (point-min))
                    (forward-line (max 0 (1- (plist-get last :line))))
                    (recenter 6)
                    (pulse-momentary-highlight-one-line (point))))))
            (message "File %d/%d: %s" (1+ prev-pos) (length files) (nth prev-pos files))
            t)
        (unless jump-last-hunk
          (message "Already at first file (1/%d) in this commit" (length files)))
        nil))))

(defun neon-review--disable-all-diff-modes ()
  "Turn off `neon-review-diff-mode' in all buffers."
  (dolist (buf (buffer-list))
    (when (buffer-local-value 'neon-review-diff-mode buf)
      (with-current-buffer buf
        (neon-review-diff-mode -1)))))

(defun neon-review--after-diagram-follow (&rest _)
  "Activate inline commit diff overlays when clicking a diagram node during review."
  (when (and neon-review--session buffer-file-name)
    (when-let* ((c (neon-review--current-commit))
                (repo (plist-get neon-review--session :repo))
                (sha (plist-get c :sha))
                (rel (file-relative-name (expand-file-name buffer-file-name) repo))
                (files (neon-review--commit-files repo c))
                ((member rel files)))
      (let ((ln (line-number-at-pos)))
        (neon-review--open-commit-file repo sha rel ln (selected-window))))))

(advice-add 'neon-diagram-follow :after #'neon-review--after-diagram-follow)

;;;; Interactive Commit Inspection & Navigation

(defun neon-review--commit-numstat (repo sha)
  "Return alist of (RELPATH . (ADDED . REMOVED)) for commit SHA in REPO."
  (let* ((parent (neon-review--parent-ref repo sha))
         (res (neon-review--git repo "diff" "--numstat" parent sha))
         (out nil))
    (when (= 0 (car res))
      (dolist (line (split-string (cdr res) "\n" t))
        (when (string-match "^\\([0-9-]+\\)\t\\([0-9-]+\\)\t\\(.+\\)$" line)
          (push (cons (match-string 3 line)
                      (cons (match-string 1 line) (match-string 2 line)))
                out))))
    (nreverse out)))

(defun neon-review--show-commit-summary (idx total commit repo)
  "Render a dedicated clickable per-commit summary & file-map buffer for COMMIT."
  (let* ((sha (or (plist-get commit :sha) ""))
         (short (neon-review--short-sha sha))
         (subj (or (plist-get commit :subject) short))
         (summary (plist-get commit :summary))
         (status (or (plist-get commit :status) "pending"))
         (files (neon-review--commit-files repo commit))
         (stats (and sha (not (string-empty-p sha)) (neon-review--commit-numstat repo sha)))
         (stops (plist-get commit :stops))
         (buf-name (format "*neon: Commit %d/%d — %s*"
                           (1+ idx) total (truncate-string-to-width subj 42 nil nil "…")))
         (buf (get-buffer-create buf-name))
         (win (neon--editing-window)))
    (select-window win)
    (switch-to-buffer buf)
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (neon-diagram-mode)
        (insert (propertize (format "Commit %d/%d: %s (%s)\n\n" (1+ idx) total subj short)
                            'face '(:foreground "#cba6f7" :weight bold :height 1.15)))
        (insert "Status: " (neon-review--status-glyph status) " "
                (neon-review--status-label status) "\n")
        (when (and summary (not (string-empty-p summary)))
          (insert "\n")
          (dolist (l (neon-review--wrap-multiline summary 74))
            (insert (propertize (concat l "\n") 'face '(:foreground "#cdd6f4")))))
        (let ((c-glossary (plist-get commit :glossary)))
          (when (and c-glossary (> (length c-glossary) 0))
            (insert "\n")
            (neon-review--insert-glossary c-glossary 74)))
        (insert "\n" (propertize "Changed Files" 'face 'neon-review-heading-face) "\n")
        (insert (propertize (make-string 74 ?─) 'face 'neon-review-muted-face) "\n")
        (dolist (rel files)
          (let* ((abs (expand-file-name rel repo))
                 (st (cdr (assoc rel stats)))
                 (add (car st))
                 (del (cdr st))
                 (beg (point)))
            (insert "  ")
            (let ((lbeg (point)))
              (insert rel)
              (make-text-button
               lbeg (point)
               'face '(:foreground "#89b4fa" :weight bold :underline t)
               'mouse-face 'highlight
               'help-echo (format "Click or RET -> open %s in inline diff view" rel)
               'action (lambda (_btn) (neon-diagram-follow))
               'follow-link t)
              (add-text-properties lbeg (point)
                                   (list 'neon-link-file abs 'neon-link-line 1)))
            (when st
              (insert "   "
                      (propertize (format "+%s" add) 'face 'neon-review-approved-face)
                      " "
                      (propertize (format "-%s" del) 'face 'neon-review-changes-face)))
            (insert "\n")
            (ignore beg)))
        (when (and (vectorp stops) (> (length stops) 0))
          (insert "\n" (propertize "Key Locations" 'face 'neon-review-heading-face) "\n")
          (insert (propertize (make-string 74 ?─) 'face 'neon-review-muted-face) "\n")
          (dotimes (i (length stops))
            (let* ((st (aref stops i))
                   (f (plist-get st :file))
                   (ln (or (plist-get st :line) 1))
                   (stitle (or (plist-get st :title) (file-name-nondirectory f)))
                   (snote (plist-get st :note)))
              (insert (format "  %d. " (1+ i)))
              (let ((lbeg (point)))
                (insert stitle)
                (when f
                  (make-text-button
                   lbeg (point)
                   'face '(:foreground "#94e2d5" :weight bold :underline t)
                   'mouse-face 'highlight
                   'help-echo (format "Click or RET -> %s:%d" (file-name-nondirectory f) ln)
                   'action (lambda (_btn) (neon-diagram-follow))
                   'follow-link t)
                  (add-text-properties lbeg (point)
                                       (list 'neon-link-file (expand-file-name f)
                                             'neon-link-line ln))))
              (insert "\n")
              (when (and snote (not (string-empty-p snote)))
                (insert (propertize (format "     %s\n" snote) 'face 'neon-review-muted-face))))))
        (insert "\n"
                (propertize "Click any file/location (or TAB / RET) · C-c r o: global overview"
                            'face 'neon-review-muted-face))
        (goto-char (point-min))))
    buf))

(defun neon-review-open-commit (idx)
  "Inspect commit IDX side-by-side: per-commit anatomy + syntax-highlighted inline diff."
  (interactive (list (or (get-text-property (point) 'neon-review-commit-index)
                         (plist-get neon-review--session :index)
                         0)))
  (unless neon-review--session (user-error "No active Neon review"))
  (let* ((commits (neon-review--commits))
         (idx (max 0 (min idx (1- (length commits)))))
         (commit (aref commits idx))
         (sha (plist-get commit :sha))
         (subj (or (plist-get commit :subject) sha))
         (diag (plist-get commit :diagram))
         (links (plist-get commit :links))
         (repo (plist-get neon-review--session :repo))
         (files (neon-review--commit-files repo commit)))
    (plist-put neon-review--session :index idx)
    (neon-review--save)
    (neon-review-redraw)
    ;; Left pane: crisp per-commit briefing (summary, glossary, clickable files & stops)
    (neon-layout-single)
    (neon-review--show-commit-summary idx (length commits) commit repo)
    ;; Right pane: syntax-highlighted source file with inline commit diff overlays
    (let* ((left-win (neon--editing-window))
           (right-win (or (let ((w (window-in-direction 'right left-win)))
                            (and w (not (window-parameter w 'window-side)) w))
                          (split-window-right))))
      (if (and files sha (not (string-empty-p sha)))
          (neon-review--open-commit-file repo sha (car files) nil right-win)
        (when (and sha (not (string-empty-p sha)))
          (neon-review--show-magit-commit sha repo t))))
    (neon--log "Reviewing [%d/%d] %s" (1+ idx) (length commits) (neon-review--short-sha sha))))

(defun neon-review--show-magit-commit (sha &optional repo side-by-side)
  "Show Magit diff for commit SHA in REPO, optionally SIDE-BY-SIDE."
  (require 'magit)
  (let* ((win (neon--editing-window))
         (default-directory (or repo
                                (and neon-review--session (plist-get neon-review--session :repo))
                                default-directory)))
    (select-window win)
    (when side-by-side
      (let ((other (window-in-direction 'right win)))
        (if (and other (not (window-parameter other 'window-side)))
            (select-window other)
          (select-window (split-window-right)))))
    (let ((magit-display-buffer-function #'magit-display-buffer-same-window-except-diff-v1))
      (magit-show-commit sha))))

(defun neon-review-show-commit-diff ()
  "Show the Magit commit diff for the current commit."
  (interactive)
  (let ((c (neon-review--current-commit)))
    (unless c (user-error "No active commit in review"))
    (neon-review--show-magit-commit (plist-get c :sha)
                                    (plist-get neon-review--session :repo)
                                    t)))

(defun neon-review-show-commit-diagram ()
  "Show the per-commit clickable diagram for the current commit (or overview)."
  (interactive)
  (let* ((c (neon-review--current-commit))
         (idx (or (plist-get neon-review--session :index) 0))
         (total (length (neon-review--commits))))
    (unless c (user-error "No active commit in review"))
    (let ((diag (plist-get c :diagram))
          (links (plist-get c :links))
          (subj (or (plist-get c :subject) "")))
      (if (and diag (not (string-empty-p diag)))
          (neon-bridge-show-diagram
           (format "Commit %d/%d — %s" (1+ idx) total (truncate-string-to-width subj 42 nil nil "…"))
           diag
           (when links (neon--json (neon-review--json-normalize links)))
           nil)
        (neon-review--show-commit-summary idx total c (plist-get neon-review--session :repo))))))

(defun neon-review-walk-commit (&optional idx)
  "Start the guided walkthrough (with inline annotations) for commit IDX."
  (interactive)
  (unless neon-review--session (user-error "No active Neon review"))
  (let* ((commits (neon-review--commits))
         (idx (or idx (plist-get neon-review--session :index) 0))
         (c (aref commits idx))
         (stops (plist-get c :stops))
         (subj (or (plist-get c :subject) (plist-get c :sha))))
    (if (and (vectorp stops) (> (length stops) 0))
        (progn
          (plist-put neon-review--session :index idx)
          (neon-bridge-start-walkthrough
           (format "[%d/%d] %s" (1+ idx) (length commits) subj)
           (neon--json (neon-review--json-normalize stops))
           nil)
          (neon-review--refresh-all-comment-overlays))
      (user-error "Commit [%d/%d] has no walkthrough stops — press `d` for diff"
                  (1+ idx) (length commits)))))

(defun neon-review-next-commit ()
  "Select and inspect the next commit in the review stack."
  (interactive)
  (unless neon-review--session (user-error "No active Neon review"))
  (let* ((total (length (neon-review--commits)))
         (idx (or (plist-get neon-review--session :index) 0)))
    (if (< (1+ idx) total)
        (if (derived-mode-p 'neon-review-mode)
            (progn
              (plist-put neon-review--session :index (1+ idx))
              (neon-review--save)
              (neon-review-redraw))
          (neon-review-open-commit (1+ idx)))
      (message "Already at last commit (%d/%d)" total total))))

(defun neon-review-prev-commit ()
  "Select and inspect the previous commit in the review stack."
  (interactive)
  (unless neon-review--session (user-error "No active Neon review"))
  (let ((idx (or (plist-get neon-review--session :index) 0)))
    (if (> idx 0)
        (if (derived-mode-p 'neon-review-mode)
            (progn
              (plist-put neon-review--session :index (1- idx))
              (neon-review--save)
              (neon-review-redraw))
          (neon-review-open-commit (1- idx)))
      (message "Already at first commit (1/%d)" (length (neon-review--commits))))))

(defun neon-review-activate-at-point (&optional event)
  "Follow diagram link, inspect commit, or jump to comment at point/EVENT."
  (interactive (list last-nonmenu-event))
  (when (mouse-event-p event) (posn-set-point (event-start event)))
  (cond
   ((when-let* ((idx (get-text-property (point) 'neon-review-commit-index)))
      (neon-review-open-commit idx)
      t))
   ((get-text-property (point) 'neon-link-file)
    (neon-diagram-follow))
   (t (user-error "Nothing actionable on this line"))))

;;;; Reviewer Comments & Verdicts

(defun neon-review--location-at-point ()
  "Extract (:file :line :end_line :snippet) from the current buffer/point.
Supports normal source buffers (with optional region) and Magit diff hunks."
  (cond
   ((derived-mode-p 'magit-diff-mode 'magit-revision-mode 'magit-status-mode)
    (let* ((repo (or (and neon-review--session (plist-get neon-review--session :repo))
                     (ignore-errors (magit-toplevel))
                     default-directory))
           (rel (ignore-errors (magit-diff-hunk-file)))
           (file (when rel (expand-file-name rel repo)))
           (line (or (ignore-errors (magit-diff-hunk-line)) 1))
           (snippet (string-trim (buffer-substring-no-properties
                                  (line-beginning-position) (line-end-position)))))
      (list :file file :line line :end_line line :snippet snippet)))
   ((or buffer-file-name neon-review--diff-file)
    (let* ((file (expand-file-name (or buffer-file-name neon-review--diff-file)))
           (has-reg (use-region-p))
           (beg (if has-reg (region-beginning) (line-beginning-position)))
           (end (if has-reg (region-end) (line-end-position)))
           (start-line (line-number-at-pos beg))
           (end-line (line-number-at-pos
                      (if (and has-reg (> end beg) (save-excursion (goto-char end) (bolp)))
                          (1- end)
                        end)))
           (raw (buffer-substring-no-properties beg end))
           (snippet (if (> (length raw) 600)
                        (concat (substring raw 0 600) "…")
                      raw)))
      (list :file file :line start-line :end_line end-line :snippet snippet)))
   (t
    (list :file nil :line nil :end_line nil :snippet ""))))

(defconst neon-review--comment-buffer-name "*neon-review-comment*")

(defvar-local neon-review--compose-ctx nil
  "Context plist for the active multiline review comment composer.")

(defvar-keymap neon-review-comment-mode-map
  :doc "Keymap for the multiline review comment composer."
  "C-c C-c" #'neon-review-comment-save
  "C-<return>" #'neon-review-comment-save
  "C-RET" #'neon-review-comment-save
  "M-<return>" #'neon-review-comment-save
  "M-RET" #'neon-review-comment-save
  "C-c C-k" #'neon-review-comment-cancel
  "<escape>" #'neon-review-comment-cancel
  "C-c C-d" #'neon-review-comment-delete)

(defvar neon-review--comment-override-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-<return>") #'neon-review-comment-save)
    (define-key map (kbd "C-RET") #'neon-review-comment-save)
    map)
  "High-precedence C-RET override so `cua-mode' does not intercept it.")

(defvar-local neon-review--comment-override-active nil
  "Non-nil in `neon-review-comment-mode' buffers to enable C-RET save.")

(defvar neon-review--comment-emulation-alist
  `((neon-review--comment-override-active . ,neon-review--comment-override-map))
  "Emulation alist entry overriding `cua-mode' C-RET inside comment composer.")

(add-to-list 'emulation-mode-map-alists 'neon-review--comment-emulation-alist)

(define-derived-mode neon-review-comment-mode text-mode "Review-Comment"
  "Multiline review comment composer that live-updates the inline code badge."
  (setq-local neon-review--comment-override-active t)
  (visual-line-mode 1)
  (display-line-numbers-mode -1))

(defun neon-review--clear-all-draft-overlays ()
  "Remove any lingering draft comment overlays across all live buffers."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (dolist (ov (overlays-in (point-min) (point-max)))
        (when (overlay-get ov 'neon-review-draft)
          (delete-overlay ov))))))

(defun neon-review--watch-composer-window ()
  "If `*neon-review-comment*' is no longer visible, clean up its draft badge."
  (when-let* ((cbuf (get-buffer neon-review--comment-buffer-name)))
    (when (and (buffer-local-value 'neon-review--compose-ctx cbuf)
               (not (get-buffer-window cbuf t)))
      (with-current-buffer cbuf
        (setq neon-review--compose-ctx nil))
      (neon-review--clear-all-draft-overlays)
      (neon-review--refresh-all-comment-overlays))))

(add-hook 'window-configuration-change-hook #'neon-review--watch-composer-window)

(defun neon-review--compose-cleanup (&optional restore-win)
  "Clean up draft overlays and close the composer window."
  (let ((src-win (and neon-review--compose-ctx
                      (plist-get neon-review--compose-ctx :source-win))))
    (setq neon-review--compose-ctx nil)
    (neon-review--clear-all-draft-overlays)
    (when restore-win
      (let ((win (get-buffer-window neon-review--comment-buffer-name)))
        (when (and (window-live-p win) (> (length (window-list nil 'nomini)) 1))
          (delete-window win)))
      (when (window-live-p src-win)
        (select-window src-win)))))

(defun neon-review--compose-live-update (&rest _)
  "Mirror the composer buffer text live into the inline badge overlay."
  (when-let* ((ctx neon-review--compose-ctx)
              (draft-ov (plist-get ctx :draft-ov))
              ((overlayp draft-ov))
              ((buffer-live-p (overlay-buffer draft-ov))))
    (let ((text (buffer-substring-no-properties (point-min) (point-max)))
          (indent (or (plist-get ctx :indent) ""))
          (id (plist-get ctx :id)))
      (overlay-put draft-ov 'before-string
                   (neon-review--render-comment-card
                    indent (list :id id :text text :resolved nil) t)))))

(defun neon-review--open-comment-composer (ctx &optional initial-text)
  "Open the multiline comment composer for CTX with optional INITIAL-TEXT."
  ;; Always clear any prior draft overlays before creating a new one
  (neon-review--clear-all-draft-overlays)
  (when-let* ((existing (get-buffer neon-review--comment-buffer-name)))
    (with-current-buffer existing
      (setq neon-review--compose-ctx nil)))
  (let* ((src-buf (plist-get ctx :source-buf))
         (src-win (plist-get ctx :source-win))
         (file (plist-get ctx :file))
         (line (plist-get ctx :line))
         (end-line (plist-get ctx :end-line))
         (id (plist-get ctx :id))
         (edit-id (plist-get ctx :edit-id))
         (indent "")
         (draft-ov nil)
         (span-ov nil))
    ;; When editing an existing comment, hide its static badge while drafting live
    (when (and edit-id (buffer-live-p src-buf))
      (dolist (ov neon-review--comment-overlays)
        (when (and (overlayp ov)
                   (eq (overlay-buffer ov) src-buf)
                   (equal (overlay-get ov 'neon-review-comment-id) edit-id))
          (delete-overlay ov))))
    ;; Attach live-updating draft badge directly above the code line
    (when (and (buffer-live-p src-buf) line)
      (with-current-buffer src-buf
        (save-excursion
          (goto-char (point-min))
          (forward-line (max 0 (1- line)))
          (let ((beg (line-beginning-position)))
            (setq indent
                  (save-excursion
                    (while (and (not (eobp)) (looking-at-p "^[ \t]*$"))
                      (forward-line 1))
                    (let ((b (line-beginning-position)))
                      (skip-chars-forward " \t")
                      (buffer-substring-no-properties b (point)))))
            (setq draft-ov (make-overlay beg beg src-buf))
            (overlay-put draft-ov 'priority 120)
            (overlay-put draft-ov 'neon-review-draft t)
            (when (and end-line (>= end-line line))
              (forward-line (- end-line line))
              (setq span-ov (make-overlay beg (min (point-max) (1+ (line-end-position))) src-buf))
              (overlay-put span-ov 'face '(:background "#3b2c38" :extend t))
              (overlay-put span-ov 'priority 95)
              (overlay-put span-ov 'neon-review-draft t))))))
    (plist-put ctx :indent indent)
    (plist-put ctx :draft-ov draft-ov)
    (plist-put ctx :span-ov span-ov)
    (let* ((buf (get-buffer-create neon-review--comment-buffer-name))
           (loc-str (if file
                        (format "%s:%d%s"
                                (file-name-nondirectory file)
                                (or line 1)
                                (if (and end-line (> end-line (or line 1)))
                                    (format "-%d" end-line) ""))
                      (neon-review--short-sha (plist-get ctx :commit))))
           (action-hint (if edit-id
                            "C-c C-c / C-RET: save  ·  C-c C-d: delete  ·  ESC / C-c C-k: cancel"
                          "C-c C-c / C-RET: save  ·  ESC / C-c C-k: cancel")))
      (with-current-buffer buf
        (neon-review-comment-mode)
        (erase-buffer)
        (when initial-text (insert initial-text))
        (setq neon-review--compose-ctx ctx)
        (setq-local header-line-format
                    (concat
                     (propertize (format " ✎ %s #%d — %s   "
                                         (if edit-id "Edit Comment" "Review Comment")
                                         id loc-str)
                                 'face '(:background "#24273a" :foreground "#fab387" :weight bold))
                     (propertize action-hint
                                 'face '(:background "#24273a" :foreground "#a6adc8"))))
        (add-hook 'after-change-functions #'neon-review--compose-live-update nil t)
        (add-hook 'kill-buffer-hook (lambda () (neon-review--compose-cleanup nil)) nil t)
        (neon-review--compose-live-update))
      (when (window-live-p src-win) (select-window src-win))
      (let ((cwin (display-buffer buf
                                  '((display-buffer-reuse-window
                                     display-buffer-in-direction)
                                    (direction . below)
                                    (window-height . 8)))))
        (select-window cwin)
        (goto-char (point-max))))))

(defun neon-review-comment-save ()
  "Save the multiline review comment and lock in the inline badge."
  (interactive)
  (unless (and neon-review--session neon-review--compose-ctx)
    (user-error "No active review comment composer"))
  (let* ((ctx neon-review--compose-ctx)
         (text (string-trim (buffer-substring-no-properties (point-min) (point-max))))
         (edit-id (plist-get ctx :edit-id)))
    (when (string-empty-p text)
      (neon-review-comment-cancel)
      (user-error "Empty comment cancelled"))
    (if edit-id
        (when-let* ((cm (seq-find (lambda (c) (= (plist-get c :id) edit-id))
                                  (plist-get neon-review--session :comments))))
          (plist-put cm :text text)
          (plist-put neon-review--session :submitted nil)
          (neon--log "Updated review comment #%d" edit-id)
          (message "Updated review comment #%d" edit-id))
      (let* ((id (plist-get ctx :id))
             (sha (plist-get ctx :commit))
             (commit (or (seq-find (lambda (c) (equal (plist-get c :sha) sha))
                                   (append (neon-review--commits) nil))
                         (neon-review--current-commit)))
             (entry (list :id id
                          :commit sha
                          :file (plist-get ctx :file)
                          :line (plist-get ctx :line)
                          :end_line (plist-get ctx :end-line)
                          :snippet (plist-get ctx :snippet)
                          :text text
                          :resolved nil
                          :resolution_note nil
                          :created_at (format-time-string "%Y-%m-%dT%H:%M:%S"))))
        (plist-put neon-review--session :next_comment_id (1+ id))
        (plist-put neon-review--session :comments
                   (append (plist-get neon-review--session :comments) (list entry)))
        (plist-put neon-review--session :submitted nil)
        (when (and commit (equal (plist-get commit :status) "pending"))
          (plist-put commit :status "changes_requested"))
        (neon--log "Added review comment #%d" id)
        (message "Saved review comment #%d (press `S` or `C-c r S` when ready to submit)" id)))
    (neon-review--compose-cleanup t)
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon-review--refresh-all-comment-overlays)
    (neon-review-redraw)))

(defun neon-review-comment-cancel ()
  "Cancel the multiline review comment composer without saving."
  (interactive)
  (neon-review--compose-cleanup t)
  (neon-review--refresh-all-comment-overlays)
  (message "Comment cancelled"))

(defun neon-review-comment-delete ()
  "Delete the comment currently open in the composer."
  (interactive)
  (unless (and neon-review--session neon-review--compose-ctx)
    (user-error "No active review comment composer"))
  (let ((edit-id (plist-get neon-review--compose-ctx :edit-id)))
    (unless edit-id
      (user-error "Not editing an existing comment (use C-c C-k to cancel)"))
    (plist-put neon-review--session :comments
               (seq-remove (lambda (c) (= (plist-get c :id) edit-id))
                           (plist-get neon-review--session :comments)))
    (neon-review--compose-cleanup t)
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon-review--refresh-all-comment-overlays)
    (neon-review-redraw)
    (message "Deleted review comment #%d" edit-id)))

(defun neon-review-add-comment ()
  "Open the multiline composer to attach a review comment at point or selection.
Live-updates a Catppuccin badge directly above the code line as you type."
  (interactive)
  (unless neon-review--session
    (user-error "No active Neon review — start one first"))
  (let* ((loc (neon-review--location-at-point))
         (file (plist-get loc :file))
         (line (plist-get loc :line))
         (end-line (plist-get loc :end_line))
         (snippet (plist-get loc :snippet))
         (commit (neon-review--current-commit))
         (sha (or (and commit (plist-get commit :sha)) "overview"))
         (id (or (plist-get neon-review--session :next_comment_id) 1))
         (src-buf (when (or buffer-file-name neon-review--diff-file) (current-buffer)))
         (ctx (list :id id
                    :edit-id nil
                    :commit sha
                    :file file
                    :line line
                    :end-line end-line
                    :snippet snippet
                    :source-buf src-buf
                    :source-win (selected-window))))
    (neon-review--open-comment-composer ctx)))

(defun neon-review-edit-comment (comment-id)
  "Open the multiline composer to edit existing COMMENT-ID."
  (interactive "nEdit comment ID: ")
  (unless neon-review--session (user-error "No active Neon review"))
  (let ((cm (seq-find (lambda (c) (= (plist-get c :id) comment-id))
                      (plist-get neon-review--session :comments))))
    (unless cm (user-error "Review comment #%d not found" comment-id))
    (let* ((file (plist-get cm :file))
           (src-buf (or (and file (get-file-buffer file))
                        (seq-find (lambda (b)
                                    (and file
                                         (equal (buffer-local-value 'neon-review--diff-file b)
                                                (expand-file-name file))))
                                  (buffer-list))))
           (ctx (list :id comment-id
                      :edit-id comment-id
                      :commit (plist-get cm :commit)
                      :file file
                      :line (plist-get cm :line)
                      :end-line (plist-get cm :end_line)
                      :snippet (plist-get cm :snippet)
                      :source-buf src-buf
                      :source-win (selected-window))))
      (neon-review--open-comment-composer ctx (plist-get cm :text)))))

(defun neon-review-edit-comment-at-point ()
  "Edit the review comment on the current line in `*neon-review*'."
  (interactive)
  (if-let* ((cid (get-text-property (point) 'neon-review-comment-id)))
      (neon-review-edit-comment cid)
    (user-error "No review comment on this line")))

(defun neon-review-toggle-comment-resolved-at-point ()
  "Toggle resolved state of the review comment on the current line."
  (interactive)
  (when-let* ((cid (get-text-property (point) 'neon-review-comment-id))
              (cm (seq-find (lambda (c) (= (plist-get c :id) cid))
                            (plist-get neon-review--session :comments))))
    (plist-put cm :resolved (not (plist-get cm :resolved)))
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon-review--refresh-all-comment-overlays)
    (neon-review-redraw)))

(defun neon-review-delete-comment-at-point ()
  "Delete the review comment on the current line."
  (interactive)
  (when-let* ((cid (get-text-property (point) 'neon-review-comment-id)))
    (plist-put neon-review--session :comments
               (seq-remove (lambda (c) (= (plist-get c :id) cid))
                           (plist-get neon-review--session :comments)))
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon-review--refresh-all-comment-overlays)
    (neon-review-redraw)
    (message "Deleted review comment #%d" cid)))

(defun neon-review-approve-commit ()
  "Mark the current commit approved and advance to the next pending commit."
  (interactive)
  (let ((c (neon-review--current-commit)))
    (unless c (user-error "No active commit in review"))
    (plist-put c :status "approved")
    (plist-put c :verdict_note nil)
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon--log "Approved commit %s" (neon-review--short-sha (plist-get c :sha)))
    ;; Advance to next non-approved commit if any
    (let* ((commits (neon-review--commits))
           (total (length commits))
           (cur (or (plist-get neon-review--session :index) 0))
           (next (cl-loop for offset from 1 below total
                          for i = (mod (+ cur offset) total)
                          unless (equal (plist-get (aref commits i) :status) "approved")
                          return i)))
      (if next
          (if neon-review-diff-mode
              (progn
                (neon-review-open-commit next)
                (message "Approved %s — now reviewing [%d/%d] %s"
                         (neon-review--short-sha (plist-get c :sha))
                         (1+ next) total (plist-get (aref commits next) :subject)))
            (plist-put neon-review--session :index next)
            (neon-review--save)
            (neon-review-redraw)
            (message "Approved %s — next up: [%d/%d] %s"
                     (neon-review--short-sha (plist-get c :sha))
                     (1+ next) total (plist-get (aref commits next) :subject)))
        (when neon-review-diff-mode
          (neon-review--disable-all-diff-modes)
          (neon-review-show-overview))
        (neon-review-redraw)
        (message "All %d commits approved! Press `S` to sign off." total)))))

(defun neon-review-request-changes ()
  "Mark the current commit as needing changes, with an optional summary note."
  (interactive)
  (let ((c (neon-review--current-commit)))
    (unless c (user-error "No active commit in review"))
    (let ((note (string-trim
                 (read-string (format "Changes requested for %s (optional note): "
                                      (neon-review--short-sha (plist-get c :sha)))))))
      (plist-put c :status "changes_requested")
      (unless (string-empty-p note)
        (plist-put c :verdict_note note))
      (plist-put neon-review--session :submitted nil)
      (neon-review--recompute-verdict)
      (neon-review--save)
      (neon-review-redraw)
      (neon--log "Requested changes on %s" (neon-review--short-sha (plist-get c :sha)))
      (message "Marked %s as changes requested (press `c` to add inline comments, `S` to submit)"
               (neon-review--short-sha (plist-get c :sha))))))

(defun neon-review-reset-commit ()
  "Reset the current commit's status back to pending."
  (interactive)
  (let ((c (neon-review--current-commit)))
    (unless c (user-error "No active commit in review"))
    (plist-put c :status "pending")
    (plist-put c :verdict_note nil)
    (neon-review--recompute-verdict)
    (neon-review--save)
    (neon-review-redraw)))

(defun neon-review-approve-all ()
  "Approve every commit in the active review and sign off."
  (interactive)
  (unless neon-review--session (user-error "No active Neon review"))
  (let ((commits (neon-review--commits)))
    (dotimes (i (length commits))
      (plist-put (aref commits i) :status "approved")
      (plist-put (aref commits i) :verdict_note nil)))
  (neon-review-submit))

(defun neon-review-submit ()
  "Finalize current review feedback and route to the owning agent (or clipboard)."
  (interactive)
  (unless neon-review--session (user-error "No active Neon review"))
  (plist-put neon-review--session :submitted t)
  (neon-review--recompute-verdict)
  (neon-review--save)
  (neon-review-redraw)
  (let* ((counts (neon-review--summary-counts))
         (verdict (plist-get neon-review--session :overall_verdict))
         (prompt (if (equal verdict "approved")
                     (format "Review signed off (%d/%d commits approved) — check emacs_review_feedback to finalize."
                             (plist-get counts :approved) (plist-get counts :total))
                   (format "Please address my Emacs code review feedback via emacs_review_feedback (%d changes requested, %d open comments)."
                           (plist-get counts :changes_requested) (plist-get counts :open_comments))))
         (owner (plist-get neon-review--session :owner_session_id))
         (event `(:type "review_submitted"
                  :title ,(or (plist-get neon-review--session :title) "")
                  :repo ,(or (plist-get neon-review--session :repo) "")
                  :overall_verdict ,verdict
                  :summary ,counts
                  :prompt ,prompt))
         (dispatch (if (fboundp 'neon--dispatch-event)
                       (neon--dispatch-event event owner)
                     (cons 'clipboard nil))))
    (neon--log "Submitted review (%s)" verdict)
    (if (eq (car dispatch) 'sent)
        (message "◆ Review (%s) sent directly to %s!"
                 verdict (neon--session-short-name (cdr dispatch)))
      (kill-new prompt)
      (message "%s  [copied to clipboard]" prompt))))

(defun neon-review--kill-review-buffers ()
  "Kill all temporary buffers created by the code review workflow."
  (dolist (buf (buffer-list))
    (let ((name (buffer-name buf)))
      (when (or (equal name neon-review--buffer-name)
                (equal name neon-review--comment-buffer-name)
                (string-prefix-p "*neon: Commit " name)
                (string-prefix-p "*review: " name))
        (kill-buffer buf)))))

(defun neon-review-clear ()
  "End the active review session, clear overlays, and kill review buffers."
  (interactive)
  (when-let* ((file (neon-review--state-file)))
    (when (file-exists-p file)
      (ignore-errors (delete-file file))))
  (neon-review--clear-all-draft-overlays)
  (neon-review--disable-all-diff-modes)
  (neon-review--clear-comment-overlays)
  (setq neon-review--session nil)
  (neon-review--kill-review-buffers)
  (neon--schedule-pane-redraw)
  (message "Cleared active Neon code review"))

;;;; MCP Bridge API (called via bin/emacs-mcp-server.py)

(defun neon-bridge-start-review (payload-json &optional raise)
  "Start or update a code review session from PAYLOAD-JSON."
  (let* ((data (json-parse-string payload-json
                                  :object-type 'plist
                                  :array-type 'array
                                  :null-object nil
                                  :false-object nil))
         (title (or (plist-get data :title) "Code Review"))
         (repo (expand-file-name
                (or (plist-get data :repo)
                    (with-current-buffer (window-buffer (neon--editing-window))
                      (or (when-let* ((p (project-current nil))) (project-root p))
                          default-directory)))))
         (base (plist-get data :base))
         (owner-sid (plist-get data :owner_session_id))
         (overview-diagram (plist-get data :overview_diagram))
         (overview-links (append (plist-get data :overview_links) nil))
         (glossary (append (plist-get data :glossary) nil))
         (raw-commits (plist-get data :commits))
         (preserve (if (plist-member data :preserve_approvals)
                       (plist-get data :preserve_approvals)
                     t))
         (prev neon-review--session)
         (prev-by-sha (make-hash-table :test 'equal))
         (prev-by-subj (make-hash-table :test 'equal)))
    (if (or (not (vectorp raw-commits)) (= (length raw-commits) 0))
        (neon--json `(:ok :false :error "Review requires a non-empty commits array"))
      ;; Preserve prior verdicts/comments when refreshing an in-progress review
      (when (and preserve prev (equal (plist-get prev :repo) repo))
        (let ((old-commits (plist-get prev :commits)))
          (dotimes (i (length old-commits))
            (let ((oc (aref old-commits i)))
              (when (plist-get oc :sha)
                (puthash (plist-get oc :sha) oc prev-by-sha))
              (when (plist-get oc :subject)
                (puthash (plist-get oc :subject) oc prev-by-subj))))))
      (let ((commits (make-vector (length raw-commits) nil)))
        (dotimes (i (length raw-commits))
          (let* ((c (aref raw-commits i))
                 (sha (or (plist-get c :sha) ""))
                 (subj (or (plist-get c :subject) ""))
                 (prior (or (gethash sha prev-by-sha)
                            (gethash subj prev-by-subj)))
                 (status (or (plist-get c :status)
                             (and prior (equal (plist-get prior :status) "approved") "approved")
                             "pending")))
            (aset commits i
                  (list :sha sha
                        :short_sha (neon-review--short-sha sha)
                        :subject subj
                        :summary (plist-get c :summary)
                        :glossary (append (plist-get c :glossary) nil)
                        :files (append (plist-get c :files) nil)
                        :diagram (plist-get c :diagram)
                        :links (append (plist-get c :links) nil)
                        :stops (plist-get c :stops)
                        :status status
                        :verdict_note (and prior (not (equal status "approved"))
                                           (plist-get prior :verdict_note))))))
        (setq neon-review--session
              (list :title title
                    :repo repo
                    :base base
                    :owner_session_id (or owner-sid (and preserve prev (plist-get prev :owner_session_id)))
                    :overview_diagram overview-diagram
                    :overview_links overview-links
                    :glossary glossary
                    :commits commits
                    :index (if (and preserve prev (< (or (plist-get prev :index) 0) (length commits)))
                               (plist-get prev :index)
                             0)
                    :comments (if (and preserve prev (equal (plist-get prev :repo) repo))
                                  (plist-get prev :comments)
                                nil)
                    :next_comment_id (if (and preserve prev (equal (plist-get prev :repo) repo))
                                         (or (plist-get prev :next_comment_id) 1)
                                       1)
                    :overall_verdict "in_review"
                    :submitted nil))
        (neon-review--recompute-verdict)
        (neon-review--save)
        (neon-review--refresh-all-comment-overlays)
        (neon-review-show-overview raise)
        (neon--log "Started review: %s (%d commits)" title (length commits))
        (neon--json `(:ok t
                      :buffer ,neon-review--buffer-name
                      :title ,title
                      :commits ,(length commits)))))))

(defun neon-bridge-review-feedback (&optional include-resolved)
  "Return the current review session verdicts and comments as JSON."
  (if (not neon-review--session)
      (neon--json `(:ok t :active :false))
    (neon-review--recompute-verdict)
    (let* ((commits (neon-review--commits))
           (counts (neon-review--summary-counts))
           (commits-out
            (vconcat
             (cl-loop for i from 0 below (length commits)
                      for c = (aref commits i)
                      collect `(:index ,i
                                :sha ,(or (plist-get c :sha) "")
                                :subject ,(or (plist-get c :subject) "")
                                :status ,(or (plist-get c :status) "pending")
                                :verdict_note ,(or (plist-get c :verdict_note) :null)))))
           (raw-comments (plist-get neon-review--session :comments))
           (filtered (if include-resolved
                         raw-comments
                       (seq-filter (lambda (cm) (not (plist-get cm :resolved))) raw-comments)))
           (comments-out
            (vconcat
             (mapcar (lambda (cm)
                       `(:id ,(plist-get cm :id)
                         :commit ,(or (plist-get cm :commit) "overview")
                         :file ,(or (plist-get cm :file) :null)
                         :line ,(or (plist-get cm :line) :null)
                         :end_line ,(or (plist-get cm :end_line) :null)
                         :snippet ,(or (plist-get cm :snippet) "")
                         :text ,(or (plist-get cm :text) "")
                         :resolved ,(if (plist-get cm :resolved) t :false)))
                     filtered))))
      (neon--json
       `(:ok t
         :active t
         :title ,(or (plist-get neon-review--session :title) "")
         :repo ,(or (plist-get neon-review--session :repo) "")
         :base ,(or (plist-get neon-review--session :base) :null)
         :overall_verdict ,(or (plist-get neon-review--session :overall_verdict) "in_review")
         :submitted ,(if (plist-get neon-review--session :submitted) t :false)
         :summary ,counts
         :commits ,commits-out
         :comments ,comments-out)))))

(defun neon-bridge-resolve-review-comments (ids-json &optional resolution-note)
  "Mark review comments matching IDS-JSON (array of ints or \"all\") resolved."
  (if (not neon-review--session)
      (neon--json `(:ok :false :error "No active review session"))
    (let* ((parsed (if (equal ids-json "all")
                       'all
                     (append (json-parse-string ids-json :array-type 'array) nil)))
           (resolved-count 0))
      (dolist (cm (plist-get neon-review--session :comments))
        (when (and (not (plist-get cm :resolved))
                   (or (eq parsed 'all)
                       (member (plist-get cm :id) parsed)))
          (plist-put cm :resolved t)
          (when (and resolution-note (not (string-empty-p resolution-note)))
            (plist-put cm :resolution_note resolution-note))
          (cl-incf resolved-count)))
      (neon-review--recompute-verdict)
      (neon-review--save)
      (neon-review--refresh-all-comment-overlays)
      (neon-review-redraw)
      (neon--log "Resolved %d review %s"
                 resolved-count (if (= resolved-count 1) "comment" "comments"))
      (neon--json `(:ok t :resolved ,resolved-count)))))

;;;; Sidebar Hook Helper (called by `neon--pane-redraw' in neon-bridge.el)

(defun neon-review-insert-sidebar-section (row-fill)
  "Insert a compact clickable Review section into the `*neon*' sidebar buffer."
  (when neon-review--session
    (let* ((counts (neon-review--summary-counts))
           (commits (neon-review--commits))
           (cur (or (plist-get neon-review--session :index) 0))
           (open-c (plist-get counts :open_comments)))
      (insert "\n"
              (propertize (format "Review (%d/%d ✓%s)"
                                  (plist-get counts :approved)
                                  (plist-get counts :total)
                                  (if (> open-c 0) (format ", %d ✎" open-c) ""))
                          'face 'font-lock-function-name-face)
              "\n")
      (insert (propertize (concat "  ◆ Overview diagram" row-fill)
                          'neon-review-overview t
                          'mouse-face 'highlight
                          'help-echo "Click or RET to open *neon-review*")
              "\n")
      (dotimes (i (length commits))
        (let* ((c (aref commits i))
               (status (or (plist-get c :status) "pending"))
               (subj (truncate-string-to-width (or (plist-get c :subject) "") 22 nil nil "…"))
               (prefix (if (= i cur) "▸ " "  ")))
          (insert (propertize (concat prefix (neon-review--status-glyph status) " " subj row-fill)
                              'neon-review-commit-index i
                              'face (if (= i cur) 'bold 'default)
                              'mouse-face 'highlight
                              'help-echo "Click or RET to inspect this commit")
                  "\n"))))))

;;;; Transient Menu (`C-c r` and `F2 r`)

(transient-define-prefix neon-review-menu ()
  "Interactive Neon Code Review controls."
  [["Navigate"
    ("o" "Overview dashboard" neon-review-show-overview)
    ("n" "Next commit" neon-review-next-commit :if (lambda () neon-review--session))
    ("p" "Previous commit" neon-review-prev-commit :if (lambda () neon-review--session))
    ("]" "Next diff hunk" neon-review-diff-next-hunk :if (lambda () neon-review-diff-mode))
    ("[" "Prev diff hunk" neon-review-diff-prev-hunk :if (lambda () neon-review-diff-mode))
    ("f" "Next file in commit" neon-review-diff-next-file :if (lambda () neon-review--session))
    ("d" "Magit commit diff" neon-review-show-commit-diff :if (lambda () neon-review--session))
    ("m" "Commit diagram" neon-review-show-commit-diagram :if (lambda () neon-review--session))
    ("w" "Commit walkthrough" neon-review-walk-commit :if (lambda () neon-review--session))]
   ["Feedback & Verdict"
    ("c" "Add comment at point" neon-review-add-comment :if (lambda () neon-review--session))
    ("a" "Approve commit" neon-review-approve-commit :if (lambda () neon-review--session))
    ("x" "Request changes" neon-review-request-changes :if (lambda () neon-review--session))
    ("u" "Reset commit status" neon-review-reset-commit :if (lambda () neon-review--session))
    ("A" "Approve all & sign off" neon-review-approve-all :if (lambda () neon-review--session))
    ("S" "Submit feedback" neon-review-submit :if (lambda () neon-review--session))]
   ["Session"
    ("R" "Resume saved review" neon-review-resume)
    ("C" "Clear review" neon-review-clear :if (lambda () neon-review--session))]])

(provide 'neon-review)
;;; neon-review.el ends here
