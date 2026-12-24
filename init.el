;;; init.el --- Julia + JETLS + Magit + Neon Emacs 31 config -*- lexical-binding: t; -*-
;; Built for GNU Emacs 31+ (native-comp, PGTK/Wayland, tree-sitter, Eglot,
;; which-key, editorconfig, and built-in JSON).

;;;; Package archives
(require 'package)
(add-to-list 'package-archives '("melpa" . "https://melpa.org/packages/") t)
(add-to-list 'package-archives '("nongnu" . "https://elpa.nongnu.org/nongnu/") t)
(package-initialize)
(unless package-archive-contents
  (package-refresh-contents))

(require 'use-package)
(require 'use-package-ensure)
(setq use-package-always-ensure t)

;; Keep local modules on `load-path'.
(add-to-list 'load-path (locate-user-emacs-file "lisp"))

;; Ensure user tool directories (juliaup, JETLS/runic, ~/.local/bin) are on
;; both `exec-path' and `PATH' even when GUI Emacs starts outside a login shell.
(dolist (dir '("~/.julia/bin" "~/.juliaup/bin" "~/.local/bin"))
  (let ((expanded (expand-file-name dir)))
    (when (file-directory-p expanded)
      (add-to-list 'exec-path expanded)
      (let ((path (or (getenv "PATH") "")))
        (unless (member expanded (split-string path path-separator t))
          (setenv "PATH" (concat expanded path-separator path)))))))

;;;; Machine-specific settings (local.el is gitignored; see local.el.example)
(defvar my/projects nil
  "Project roots registered with project.el and Treemacs at startup.")
(defvar my/font-family nil
  "Preferred monospace font family, or nil to auto-detect a Nerd Font.")
(defvar my/font-height 110
  "Default font height in 1/10 pt (110 = 11pt).")
(load (locate-user-emacs-file "local.el") 'noerror)

;;;; Theme & Visual Polish (loaded first so startup is immediately themed)
(use-package catppuccin-theme
  :config
  (setq catppuccin-flavor 'mocha)
  (load-theme 'catppuccin t))

(use-package nerd-icons)

(use-package doom-modeline
  :init (doom-modeline-mode 1)
  :custom
  (doom-modeline-height 26)
  (doom-modeline-buffer-file-name-style 'truncate-upto-project)
  (doom-modeline-minor-modes nil)
  (doom-modeline-vcs-max-length 28))

;; Fonts: prefer user's choice, else an installed Nerd Font, plus JuliaMono
;; symbol fallback scaled to match line height.
(defun my/setup-fonts ()
  "Configure crisp monospace font and symbol fallback."
  (when (display-graphic-p)
    (let ((family (or my/font-family
                      (seq-find (lambda (f) (find-font (font-spec :family f)))
                                '("JuliaMono" "JetBrainsMono Nerd Font"
                                  "MesloLGS Nerd Font Mono" "MesloLGM Nerd Font Mono"
                                  "FantasqueSansM Nerd Font Mono")))))
      (when family
        (set-face-attribute 'default nil :family family :height my/font-height)))
    ;; Keep Unicode math/symbol glyphs from inflating line height.
    (when-let* ((entity (find-font (font-spec :family "JuliaMono")))
                (default-info (font-info (face-font 'default)))
                (info (font-info (open-font entity (aref default-info 2)))))
      (add-to-list 'face-font-rescale-alist
                   (cons (regexp-quote "JuliaMono")
                         (min 1.0
                              (/ (float (aref default-info 8)) (aref info 8))
                              (/ (float (aref default-info 9)) (aref info 9)))))
      (set-fontset-font t '(#x2000 . #x2BFF) "JuliaMono" nil 'append)
      (dolist (range '((#x20D0 . #x20FF) (#x27C0 . #x27FF) (#x2900 . #x2AFF)))
        (set-fontset-font t range "JuliaMono" nil 'prepend)))))

(add-hook 'emacs-startup-hook #'my/setup-fonts)
(add-hook 'server-after-make-frame-hook #'my/setup-fonts)

;;;; Modeless, IntelliJ-friendly editing behavior
(cua-mode 1)                            ; C-c / C-x / C-v / C-z when text is selected
(delete-selection-mode 1)               ; typing replaces the selection
(global-set-key (kbd "C-S-z") #'undo-redo)
(setopt kill-region-dwim 'emacs-word)   ; Emacs 31: C-w kills word if no region

;; Persistence across sessions (like IntelliJ)
(recentf-mode 1)
(savehist-mode 1)
(save-place-mode 1)

;; Built-in Emacs 30/31 IDE ergonomics
(which-key-mode 1)                      ; show available follow-up keys automatically
(setopt which-key-idle-delay 0.4)
(repeat-mode 1)                         ; repeat C-x o o, M-g n n, window resize, etc.
(editorconfig-mode 1)                   ; respect .editorconfig files
(electric-pair-mode 1)                  ; auto-close (), [], {}, ""
(pixel-scroll-precision-mode 1)         ; smooth Wayland/PGTK scrolling
(setopt show-paren-not-in-comments-or-strings 'all)

;; JetBrains-style saving: auto-save after 5 idle seconds and on focus loss
(auto-save-visited-mode 1)
(add-function :after after-focus-change-function
              (lambda ()
                (unless (frame-focus-state)
                  (save-some-buffers t))))

;; Auto-reload files changed on disk (by Neon, git, or external tools)
(global-auto-revert-mode 1)
(setq global-auto-revert-non-file-buffers t
      auto-revert-verbose nil)

;; Keep working directories clean
(setq auto-save-default nil
      create-lockfiles nil
      backup-directory-alist `(("." . ,(locate-user-emacs-file "backups")))
      use-short-answers t
      inhibit-startup-screen t)

;; Subtle IDE visual cues in code buffers
(add-hook 'prog-mode-hook #'hl-line-mode)
(global-display-line-numbers-mode 1)
(column-number-mode 1)
(advice-add 'display-line-numbers--turn-on :before-until
            (lambda () (derived-mode-p 'eat-mode 'treemacs-mode 'special-mode 'magit-mode)))

;; IDE-style mouse: right-click context menu, Ctrl+click to go to definition,
;; mouse side buttons for navigation back/forward
(context-menu-mode 1)
(global-unset-key (kbd "C-<down-mouse-1>"))
(global-set-key (kbd "C-<mouse-1>") #'xref-find-definitions-at-mouse)
(global-set-key (kbd "<mouse-8>") #'xref-go-back)
(global-set-key (kbd "<mouse-9>") #'xref-go-forward)

(defun my/context-menu-ide-labels (menu _click)
  "Rename the right-click \"Find Definition\" item to \"Go to Definition\"."
  (let ((entry (assq 'xref-find-def (cdr menu))))
    (when (eq (car-safe (cdr entry)) 'menu-item)
      (setcdr entry `(menu-item "Go to Definition" ,@(cdddr entry)))))
  menu)
(add-hook 'prog-mode-hook
          (lambda () (add-hook 'context-menu-functions #'my/context-menu-ide-labels 90 t)))

;; M-. and M-? act on the symbol at point without prompting (C-u to type a name)
(setq xref-prompt-for-identifier
      '(not xref-find-definitions xref-find-definitions-other-window
            xref-find-definitions-other-frame xref-find-references))

;; IntelliJ-style editing helpers: Ctrl+/ comment line, Alt+Up/Down move line
(defun my/move-line-up ()
  "Move the current line up by one line."
  (interactive)
  (let ((col (current-column)))
    (transpose-lines 1)
    (forward-line -2)
    (move-to-column col)))

(defun my/move-line-down ()
  "Move the current line down by one line."
  (interactive)
  (let ((col (current-column)))
    (forward-line 1)
    (transpose-lines 1)
    (forward-line -1)
    (move-to-column col)))

(global-set-key (kbd "C-/") #'comment-line)
(global-set-key (kbd "M-<up>") #'my/move-line-up)
(global-set-key (kbd "M-<down>") #'my/move-line-down)

;;;; Minibuffer completion: Vertico + Orderless + Marginalia + Consult + Embark
(use-package vertico
  :init (vertico-mode 1)
  :custom (vertico-cycle t))

(use-package orderless
  :custom
  (completion-styles '(orderless basic))
  (completion-category-overrides '((file (styles basic partial-completion)))))

(use-package marginalia
  :init (marginalia-mode 1))

(use-package consult
  :bind (("C-x b"   . consult-buffer)
         ("C-x p b" . consult-project-buffer)
         ("C-S-f"   . consult-ripgrep)       ; IntelliJ: Find in Files
         ("C-S-o"   . consult-imenu)         ; IntelliJ: File Structure
         ("M-s l"   . consult-line)          ; Search lines in current file
         ("M-g g"   . consult-goto-line)
         ("M-g e"   . consult-flymake)))     ; Jump to diagnostics

(use-package embark
  :bind (("C-." . embark-act)                ; Context actions on anything at point
         ("C-;" . embark-dwim)))

(use-package embark-consult
  :after (embark consult)
  :demand t
  :hook (embark-collect-mode . consult-preview-at-point-mode))

;;;; In-buffer IntelliJ-style popup completion: Corfu + Cape
(use-package corfu
  :init
  (global-corfu-mode 1)
  (corfu-popupinfo-mode 1)
  :custom
  (corfu-auto t)
  (corfu-auto-delay 0.15)
  (corfu-auto-prefix 2)
  (corfu-cycle t)
  (corfu-preselect 'prompt)
  (corfu-popupinfo-delay '(0.4 . 0.2)))

(use-package nerd-icons-corfu
  :after corfu
  :config
  (add-to-list 'corfu-margin-formatters #'nerd-icons-corfu-formatter))

(use-package cape
  :init
  (add-hook 'completion-at-point-functions #'cape-file)
  (add-hook 'completion-at-point-functions #'cape-dabbrev))

;;;; Buffer list grouped by project
(global-set-key [remap list-buffers] #'ibuffer)
(use-package ibuffer-project
  :hook (ibuffer . (lambda ()
                     (setq ibuffer-filter-groups (ibuffer-project-generate-filter-groups))
                     (ibuffer-update nil t))))

;;;; Code visual aids: Git gutter, sticky breadcrumbs, rainbow parens
(use-package diff-hl
  :hook ((prog-mode . diff-hl-mode)
         (dired-mode . diff-hl-dired-mode)
         (magit-post-refresh . diff-hl-magit-post-refresh))
  :config
  (diff-hl-flydiff-mode 1))

(use-package breadcrumb
  :hook (prog-mode . breadcrumb-local-mode))

(use-package rainbow-delimiters
  :hook (prog-mode . rainbow-delimiters-mode))

;;;; Julia + Bazel + Tree-sitter + Markdown
(use-package julia-mode)

(use-package julia-ts-mode
  :mode "\\.jl\\'"
  :init
  ;; Register Julia & Starlark tree-sitter grammars for `treesit-install-language-grammar'.
  (with-eval-after-load 'treesit
    (add-to-list 'treesit-language-source-alist
                 '(julia "https://github.com/tree-sitter/tree-sitter-julia"))
    (add-to-list 'treesit-language-source-alist
                 '(starlark "https://github.com/tree-sitter-grammars/tree-sitter-starlark"))))

(use-package bazel)                     ; BUILD, BUILD.bazel, WORKSPACE, MODULE.bazel, .bzl, .bazelrc

(use-package mlir-highlight
  :ensure nil
  :mode "\\.mlir\\'")

(use-package treesit-auto
  :custom
  (treesit-auto-install 'prompt)
  :config
  (setq treesit-auto-langs '(julia toml yaml json bash dockerfile markdown))
  (treesit-auto-add-to-auto-mode-alist treesit-auto-langs)
  (global-treesit-auto-mode 1))

(use-package markdown-mode
  :mode (("README\\.md\\'" . gfm-mode)
         ("\\.qmd\\'" . markdown-mode))
  :bind (:map markdown-view-mode-map
              ("e" . my/markdown-edit))
  :custom
  (markdown-fontify-code-blocks-natively t)
  :config
  (require 'md-tables)
  (defun my/markdown-view ()
    "Show the current Markdown buffer rendered: hidden markup, scaled headings, box tables."
    (interactive)
    (gfm-view-mode)
    (display-line-numbers-mode -1)
    (dotimes (n 6)
      (face-remap-add-relative (intern (format "markdown-header-face-%d" (1+ n)))
                               :height (float (nth n markdown-header-scaling-values))))
    (md-tables-render)
    (add-hook 'after-revert-hook #'my/markdown-view-refresh nil t))
  (defun my/markdown-view-refresh ()
    "Re-apply rendered view cleanly after auto-revert."
    (let ((starts (mapcar (lambda (w) (cons w (window-start w)))
                          (get-buffer-window-list nil nil t))))
      (my/markdown-edit)
      (my/markdown-view)
      (dolist (start starts)
        (set-window-start (car start) (cdr start) t))))
  (defun my/markdown-edit ()
    "Return from rendered Markdown view to normal editing."
    (interactive)
    (read-only-mode -1)
    (md-tables-clear)
    (normal-mode)))

;;;; Eglot + JETLS for Julia + inline Flymake diagnostics
(use-package eglot
  :ensure nil
  :hook ((julia-mode julia-ts-mode) . eglot-ensure)
  :bind (:map eglot-mode-map
              ("M-RET"  . eglot-code-actions) ; IntelliJ: Alt+Enter Quick Fix
              ("S-<f6>" . eglot-rename)       ; IntelliJ: Shift+F6 Rename
              ("C-c l f" . eglot-format))
  :custom
  (eglot-autoshutdown t)
  (eglot-events-buffer-config '(:size 0 :format full)) ; maximum LSP speed
  (eglot-sync-connect nil)                             ; never block UI while JETLS warms up
  :config
  ;; Auto-instantiate Julia package environments in JETLS without prompting
  (setq-default eglot-workspace-configuration
                '(:jetls (:full_analysis (:auto_instantiate "always"))))
  (cl-defmethod eglot-handle-request :around
    (_server (_method (eql window/showMessageRequest)) &key message actions &allow-other-keys)
    (if (and (stringp message)
             (string-match-p "Instantiate it now\\?" message)
             (seq-find (lambda (a) (equal (plist-get a :title) "Instantiate")) actions))
        '(:title "Instantiate")
      (cl-call-next-method)))
  (add-to-list 'eglot-server-programs
               '(((julia-mode :language-id "julia")
                  (julia-ts-mode :language-id "julia"))
                 "jetls" "serve" "--socket" :autoport)))

;; Emacs 30/31 inline end-of-line diagnostics (IntelliJ-style)
(use-package flymake
  :ensure nil
  :custom
  (flymake-show-diagnostics-at-end-of-line 'short))

;;;; Terminal: `eat' (pure Elisp, fast on Emacs 31 native-comp, zero C deps)
(use-package eat
  :commands (eat eat-project eat-make)
  :bind ("<f12>" . my/project-terminal)
  :custom
  (eat-kill-buffer-on-exit t)
  (eat-enable-yank-to-terminal t)
  :init
  (defun my/recent-project-root ()
    "Root of the current buffer's project, else of the most recent buffer with one."
    (seq-some (lambda (buf)
                (with-current-buffer buf
                  (unless (file-remote-p default-directory)
                    (when-let* ((proj (project-current nil)))
                      (project-root proj)))))
              (cons (current-buffer) (buffer-list))))
  (defun my/project-terminal (&optional new)
    "Toggle the current project's terminal, or with prefix arg NEW open another."
    (interactive "P")
    (if (and (derived-mode-p 'eat-mode)
             (not (string-prefix-p "*julia:" (buffer-name)))
             (not new))
        (switch-to-buffer (other-buffer (current-buffer) t))
      (let* ((default-directory (or (my/recent-project-root) default-directory))
             (label (file-name-nondirectory (directory-file-name default-directory)))
             (name (format "*term: %s*" label)))
        (if (and (not new) (get-buffer name))
            (switch-to-buffer name)
          (let ((eat-buffer-name (if new (generate-new-buffer-name name) name)))
            (eat nil new)))))))

;;;; Projects & Treemacs sidebar
(setq window-sides-vertical t)          ; left sidebar spans full frame height

(use-package project
  :ensure nil
  :init
  (defvar my/treemacs-pinned nil
    "Non-nil while Treemacs holds a project explicitly chosen with C-x p p or click.")
  (defun my/treemacs-unpin (frame)
    "Unpin Treemacs once an editing window switches to another buffer."
    (when (and my/treemacs-pinned
               (seq-some (lambda (w) (not (or (window-parameter w 'window-side)
                                              (eq (window-old-buffer w) (window-buffer w)))))
                         (window-list frame 'nomini)))
      (setq my/treemacs-pinned nil)))
  (add-hook 'window-buffer-change-functions #'my/treemacs-unpin)
  (defun my/project-show-in-sidebar ()
    "Activate the chosen project in Treemacs and focus it without opening a buffer."
    (interactive)
    (require 'treemacs)
    (setq my/treemacs-pinned t)
    (let ((root (project-root (project-current t))))
      (unless (eq (treemacs-current-visibility) 'visible)
        (neon-sidebar-toggle))
      (my/treemacs-activate root)
      (select-window (treemacs-get-local-window))))
  :custom
  (project-switch-commands #'my/project-show-in-sidebar)
  :config
  (advice-add 'project-try-vc :filter-return
              (lambda (proj)
                (unless (and proj (file-equal-p (project-root proj) "~/"))
                  proj)))
  (dolist (dir my/projects)
    (when-let* ((proj (and (file-directory-p dir) (project-current nil dir))))
      (project-remember-project proj))))

(use-package treemacs
  :hook (emacs-startup . my/treemacs-at-startup)
  :init
  (defun my/treemacs-at-startup ()
    "Open the sidebar (Treemacs + Neon pane) at startup, keeping focus in the editor."
    (unless (or (daemonp) noninteractive)
      (neon-sidebar-toggle)))
  :config
  (setq treemacs-space-between-root-nodes nil
        treemacs-user-mode-line-format 'none)
  (treemacs-follow-mode 1)
  (treemacs-git-mode 'deferred)

  (defface my/treemacs-active-project '((t :inherit (bold highlight)))
    "Face of the active project's name in Treemacs.")
  (defvar my/treemacs-active nil
    "Canonical path of the active project in Treemacs.")

  (defun my/treemacs-add (root)
    "Add ROOT to Treemacs unless already covered; return its project."
    (let* ((path (treemacs-canonical-path (file-truename root)))
           (name (treemacs--filename path)))
      (or (treemacs--find-project-for-path path)
          (pcase (treemacs-do-add-project-to-workspace path name)
            (`(duplicate-name ,_)
             (cadr (treemacs-do-add-project-to-workspace
                    path (format "%s (%s)" name (treemacs--filename (file-name-directory path))))))
            (`(success ,project) project)))))

  (defun my/treemacs-project-bounds (project)
    "Start and end of PROJECT's lines in Treemacs."
    (save-excursion
      (goto-char (treemacs-project->position project))
      (let ((start (line-beginning-position))
            (next (treemacs--next-non-child-button (point))))
        (goto-char (if next
                       (progn (goto-char (treemacs-button-start next)) (line-beginning-position))
                     (treemacs--projects-end)))
        (skip-chars-backward " \t\n")
        (cons start (point)))))

  (defun my/treemacs-sort (&rest _)
    "Sort Treemacs projects alphabetically, preserving open folders."
    (let* ((workspace (treemacs-current-workspace))
           (before (lambda (a b) (string< (downcase (treemacs-project->name a))
                                          (downcase (treemacs-project->name b))))))
      (if-let* ((buf (treemacs-get-local-buffer)))
          (with-current-buffer buf
            (let ((projects (treemacs-workspace->projects workspace))
                  (inhibit-read-only t)
                  swapped)
              (while (progn
                       (setq swapped nil)
                       (cl-loop for i from 0 below (1- (length projects))
                                for a = (nth i projects)
                                for b = (nth (1+ i) projects)
                                when (funcall before b a)
                                do (let ((ba (my/treemacs-project-bounds a))
                                         (bb (my/treemacs-project-bounds b)))
                                     (transpose-regions (car ba) (cdr ba) (car bb) (cdr bb))
                                     (setf (nth i projects) b
                                           (nth (1+ i) projects) a
                                           swapped t)))
                       swapped))
              (my/treemacs-light)))
        (let ((projects (treemacs-workspace->projects workspace)))
          (cl-loop for cell on projects
                   for project in (sort (copy-sequence projects) before)
                   do (setcar cell project))))
      (treemacs--persist)))
  (add-hook 'treemacs-create-project-functions #'my/treemacs-sort)

  (defun my/treemacs-light ()
    "Highlight the active project's root line in Treemacs."
    (when-let* ((buf (treemacs-get-local-buffer)))
      (with-current-buffer buf
        (remove-overlays (point-min) (point-max) 'my/treemacs-active t)
        (when-let* ((project (and my/treemacs-active
                                  (treemacs--find-project-for-path my/treemacs-active)))
                    (pos (treemacs-project->position project)))
          (save-excursion
            (goto-char pos)
            (let ((ov (make-overlay (line-beginning-position) (line-end-position))))
              (overlay-put ov 'my/treemacs-active t)
              (overlay-put ov 'face 'my/treemacs-active-project)))))))

  (defun my/treemacs-activate (root)
    "Expand and highlight ROOT's project in Treemacs, collapsing all others."
    (when-let* ((buf (treemacs-get-local-buffer))
                (project (with-current-buffer buf (my/treemacs-add root))))
      (with-current-buffer buf
        (dolist (other (treemacs-workspace->projects (treemacs-current-workspace)))
          (when-let* ((pos (treemacs-project->position other)))
            (goto-char pos)
            (pcase (treemacs-button-get pos :state)
              ('root-node-open (unless (eq other project) (treemacs--collapse-root-node pos)))
              ('root-node-closed (when (eq other project) (treemacs--expand-root-node pos))))))
        (setq my/treemacs-active (treemacs-project->path project))
        (my/treemacs-light)
        (goto-char (treemacs-project->position project))
        (when-let* ((win (get-buffer-window buf)))
          (set-window-point win (point))))))

  (defun my/treemacs-activate-at-point ()
    "Make the Treemacs project at point the active one."
    (interactive)
    (when-let* ((project (treemacs-project-at-point)))
      (setq my/treemacs-pinned t)
      (my/treemacs-activate (treemacs-project->path project))))

  (dolist (state '(root-node-open root-node-closed))
    (setf (alist-get state treemacs-doubleclick-actions-config) #'my/treemacs-activate-at-point
          (alist-get state treemacs-RET-actions-config) #'my/treemacs-activate-at-point))

  (defvar my/treemacs--follow-timer nil)
  (defun my/treemacs-follow (&rest _)
    "Activate the current buffer's project in Treemacs after a brief idle."
    (unless (timerp my/treemacs--follow-timer)
      (setq my/treemacs--follow-timer
            (run-with-idle-timer
             0.2 nil
             (lambda ()
               (setq my/treemacs--follow-timer nil)
               (unless (or my/treemacs-pinned (window-parameter nil 'window-side) (minibufferp))
                 (when-let* ((proj (project-current nil))
                             (root (treemacs-canonical-path (file-truename (project-root proj)))))
                   (unless (and my/treemacs-active
                                (treemacs-is-path root :in my/treemacs-active))
                     (my/treemacs-activate root)))))))))
  (add-hook 'window-buffer-change-functions #'my/treemacs-follow)
  (add-hook 'window-selection-change-functions #'my/treemacs-follow)
  (add-hook 'treemacs-post-project-refresh-functions (lambda (&rest _) (my/treemacs-light)))

  (treemacs--maybe-load-workspaces)
  (dolist (dir my/projects)
    (when (file-directory-p dir)
      (my/treemacs-add dir)))
  (my/treemacs-sort))

(use-package treemacs-nerd-icons
  :after treemacs
  :config (treemacs-load-theme "nerd-icons"))

(use-package treemacs-magit
  :after (treemacs magit))

;;;; Magit
(use-package magit
  :bind ("C-x g" . magit-status)
  :custom
  (magit-diff-refine-hunk 'all)         ; word-level diff highlighting (IntelliJ-style)
  :config
  (magit-add-section-hook 'magit-status-sections-hook
                          'magit-insert-worktrees 'magit-insert-status-headers t)
  (defun my/magit-resolve-relative-worktrees (worktrees)
    "Resolve relative worktree paths returned by older Git versions."
    (if-let* ((common (magit-rev-parse "--path-format=absolute" "--git-common-dir")))
        (let ((base (expand-file-name "worktrees/id/" common)))
          (dolist (wt worktrees worktrees)
            (unless (file-name-absolute-p (car wt))
              (let ((path (expand-file-name (car wt) base)))
                (setcar wt (or (magit-toplevel path) path))))))
      worktrees))
  (advice-add 'magit-list-worktrees :filter-return #'my/magit-resolve-relative-worktrees))

;;;; Local feature modules: Neon Bridge (F2, F8) & Julia IDE (F3)
(use-package neon-bridge
  :ensure nil
  :demand t
  :bind (("<f2>" . neon-menu)
         ("<f8>" . neon-sidebar-toggle)
         ("C-c r" . neon-review-menu)
         ("M-]"  . neon-walkthrough-next)
         ("M-["  . neon-walkthrough-prev)))

(use-package julia-ide
  :ensure nil
  :hook ((julia-mode julia-ts-mode) . julia-ide-setup-buffer)
  :bind (("<f3>" . julia-ide-menu)
         ("C-c j r" . julia-ide-repl)
         ("C-c j e" . julia-ide-eval-region-or-line)
         ("C-c j f" . julia-ide-eval-defun)
         ("C-c j t" . julia-ide-run-tests)
         ("C-c j u" . julia-ide-format-runic)))

;;;; Mode toggle (F7) & Cheat sheet (F9)
(defun my/mode-toggle ()
  "Toggle Markdown rendered view, or inline type hints in an Eglot buffer."
  (interactive)
  (cond ((derived-mode-p 'markdown-view-mode 'gfm-view-mode) (my/markdown-edit))
        ((derived-mode-p 'markdown-mode) (my/markdown-view))
        ((bound-and-true-p eglot--managed-mode) (call-interactively #'eglot-inlay-hints-mode))
        (t (user-error "F7 has no toggle in %s" major-mode))))
(global-set-key (kbd "<f7>") #'my/mode-toggle)

(defun my/toggle-cheatsheet ()
  "Show EMACS_CHEATSHEET.md, or return to the previous buffer."
  (interactive)
  (let ((file (locate-user-emacs-file "EMACS_CHEATSHEET.md")))
    (if (equal (buffer-file-name) (expand-file-name file))
        (switch-to-buffer (other-buffer (current-buffer) t))
      (find-file file))))
(global-set-key (kbd "<f9>") #'my/toggle-cheatsheet)

;;;; Personal command menu (F1 / C-c m)
(use-package transient
  :bind (("<f1>" . my/menu)
         ("C-c m" . my/menu))
  :config
  (transient-define-prefix my/menu ()
    "Personal command menu."
    [["Project"
      ("p" "Switch project" project-switch-project)
      ("f" "Find file in project" project-find-file)
      ("/" "Search project" consult-ripgrep)
      ("g" "Magit status" magit-status)]
     ["Buffers & Terminal"
      ("b" "Switch buffer" consult-buffer)
      ("B" "Buffers by project" ibuffer)
      ("t" "Project terminal" my/project-terminal)]
     ["View"
      ("s" "Toggle sidebar" neon-sidebar-toggle)
      ("i" "Toggle type hints" eglot-inlay-hints-mode
       :if (lambda () (bound-and-true-p eglot--managed-mode)))
      ("c" "Cheat sheet" my/toggle-cheatsheet)]]))

;;;; Keep Customize output out of init.el
(setq custom-file (locate-user-emacs-file "custom.el"))
(load custom-file 'noerror)

;;; init.el ends here
