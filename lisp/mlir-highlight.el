;;; mlir-highlight.el --- Catppuccin MLIR syntax highlighting for Julia REPLs -*- lexical-binding: t; -*-

;;; Commentary:
;; Highlights MLIR modules printed inside `eat' Julia REPL buffers (via
;; `println(mod)', `stage1_mlir_string', or `-mlir-print-ir-after-all') using
;; non-intrusive Emacs overlays so terminal emulation is completely untouched.
;;
;; Also provides a lightweight `mlir-mode' for visiting standalone `.mlir' files.

;;; Code:

(require 'cl-lib)

(defgroup mlir-highlight nil
  "Catppuccin MLIR syntax highlighting for REPL output and `.mlir' files."
  :group 'languages)

(defface mlir-hl-keyword-face
  '((((class color) (background dark)) :foreground "#cba6f7" :weight bold)
    (t :inherit font-lock-keyword-face))
  "Face for MLIR structural keywords (module, return, attributes, dense).")

(defface mlir-hl-op-face
  '((((class color) (background dark)) :foreground "#89b4fa" :weight bold)
    (t :inherit font-lock-function-name-face))
  "Face for MLIR dialect operations (stablehlo.*, enzymexla.*, func.func).")

(defface mlir-hl-symbol-face
  '((((class color) (background dark)) :foreground "#f9e2af" :weight bold)
    (t :inherit font-lock-constant-face))
  "Face for MLIR @symbol references.")

(defface mlir-hl-ssa-face
  '((((class color) (background dark)) :foreground "#fab387")
    (t :inherit font-lock-variable-name-face))
  "Face for MLIR %ssa values.")

(defface mlir-hl-type-face
  '((((class color) (background dark)) :foreground "#94e2d5")
    (t :inherit font-lock-type-face))
  "Face for MLIR tensor/memref/scalar types.")

(defface mlir-hl-attr-face
  '((((class color) (background dark)) :foreground "#b4befe")
    (t :inherit font-lock-builtin-face))
  "Face for MLIR attribute names.")

(defface mlir-hl-literal-face
  '((((class color) (background dark)) :foreground "#a6e3a1")
    (t :inherit font-lock-string-face))
  "Face for MLIR string and numeric literals.")

(defface mlir-hl-comment-face
  '((((class color) (background dark)) :foreground "#6c7086" :slant italic)
    (t :inherit font-lock-comment-face))
  "Face for MLIR // comments.")

;; Priority order: higher priority wins when patterns overlap (e.g., quoted ops
;; override plain strings; types override inner numbers).
(defconst mlir-hl--rules
  '(;; 1. Comments
    ("//[^\n]*" 0 mlir-hl-comment-face 60)
    ;; 2. Quoted generic dialect ops like "enzymexla.ml.attention"
    ("\"[a-z][a-z0-9_]*\\.[a-zA-Z0-9_.$-]+\"" 0 mlir-hl-op-face 55)
    ;; 3. Other quoted strings
    ("\"\\(?:[^\"\\\\]\\|\\\\.\\)*\"" 0 mlir-hl-literal-face 40)
    ;; 4. Compound types (tensor<...>, memref<...>, vector<...>), tolerating wrapped lines
    ("\\b\\(?:tensor\\|memref\\|vector\\)<[^>\n]+\\(?:\n[^>\n]+\\)?>" 0 mlir-hl-type-face 50)
    ;; 5. Standalone scalar/index types
    ("\\b\\(?:bf16\\|f16\\|f32\\|f64\\|i1\\|i8\\|i16\\|i32\\|i64\\|ui8\\|ui16\\|ui32\\|ui64\\|index\\)\\b"
     0 mlir-hl-type-face 30)
    ;; 6. Unquoted dialect operations (stablehlo.dot_general, func.func, arith.addf, ...)
    ("\\b\\(?:func\\|stablehlo\\|mhlo\\|chlo\\|enzymexla\\|enzyme\\|arith\\|scf\\|cf\\|linalg\\|tensor\\|memref\\|vector\\|llvm\\|gpu\\|tosa\\|math\\|affine\\|builtin\\|sdy\\|sharding\\)\\.[a-zA-Z0-9_.]+"
     0 mlir-hl-op-face 45)
    ;; 7. Symbol refs (@main, @attn, @__cudnn$fmhaSoftmax)
    ("@[a-zA-Z0-9_.$-]+" 0 mlir-hl-symbol-face 45)
    ;; 8. SSA values (%0, %arg0, %output, %cst_1, %0#0, %0:2)
    ("%[a-zA-Z0-9_.$#:-]+" 0 mlir-hl-ssa-face 45)
    ;; 9. Structural keywords
    ("\\b\\(?:module\\|return\\|attributes\\|dense\\|array\\|loc\\|applies\\|across\\|dimensions\\|init\\|dims\\|true\\|false\\)\\b"
     0 mlir-hl-keyword-face 35)
    ;; 10. Attribute keys before =
    ("\\b\\([a-zA-Z_][a-zA-Z0-9_.]*\\)[ \t]*=" 1 mlir-hl-attr-face 25)
    ;; 11. Numeric constants (hex, scientific floats, ints)
    ("\\b\\(?:0x[0-9a-fA-F]+\\|[0-9]+\\.[0-9]+\\(?:e[+-]?[0-9]+\\)?\\)\\b"
     0 mlir-hl-literal-face 20))
  "List of (REGEXP GROUP FACE PRIORITY) rules for MLIR highlighting.")

(defun mlir-hl--apply-region (beg end)
  "Apply Catppuccin MLIR highlight overlays across BEG..END."
  (remove-overlays beg end 'mlir-hl t)
  (save-excursion
    (dolist (rule mlir-hl--rules)
      (pcase-let ((`(,re ,grp ,face ,prio) rule))
        (goto-char beg)
        (while (re-search-forward re end t)
          (let* ((mb (match-beginning grp))
                 (me (match-end grp)))
            (when (and mb me (< mb me))
              (let ((ov (make-overlay mb me)))
                (overlay-put ov 'mlir-hl t)
                (overlay-put ov 'evaporate t)
                (overlay-put ov 'priority prio)
                (overlay-put ov 'face face)))))))))

(defun mlir-highlight-buffer (&optional start)
  "Highlight all MLIR `module { ... }' blocks in the current buffer from START."
  (interactive)
  (save-excursion
    (goto-char (or start (point-min)))
    (while (re-search-forward "^[ \t]*module\\(?:[ \t]+@[a-zA-Z0-9_.$-]+\\)?\\b[^{]*{" nil t)
      (let ((beg (line-beginning-position))
            (end (if (re-search-forward "^[ \t]*}[ \t]*$" nil t)
                     (line-end-position)
                   (point-max))))
        (mlir-hl--apply-region beg end)))))

;;;; Automatic minor mode for Julia `eat' REPL buffers

(defvar-local mlir-hl--timer nil
  "Idle debounce timer for refreshing MLIR highlights in this buffer.")

(defun mlir-hl--schedule (&rest _)
  "Schedule an MLIR highlight pass once terminal output settles."
  (when (timerp mlir-hl--timer)
    (cancel-timer mlir-hl--timer))
  (let ((buf (current-buffer)))
    (setq mlir-hl--timer
          (run-with-idle-timer
           0.25 nil
           (lambda ()
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (setq mlir-hl--timer nil)
                 ;; Scan the recent window (last 40k chars) to stay instant even
                 ;; in long REPL sessions.
                 (mlir-highlight-buffer (max (point-min) (- (point-max) 40000))))))))))

(defun mlir-hl--cleanup ()
  "Cancel pending timer and clear MLIR overlays."
  (when (timerp mlir-hl--timer)
    (cancel-timer mlir-hl--timer)
    (setq mlir-hl--timer nil))
  (remove-overlays (point-min) (point-max) 'mlir-hl t))

;;;###autoload
(define-minor-mode mlir-repl-highlight-mode
  "Automatically syntax-highlight MLIR blocks printed in this REPL buffer."
  :lighter " MLIR"
  (if mlir-repl-highlight-mode
      (progn
        (add-hook 'after-change-functions #'mlir-hl--schedule nil t)
        (add-hook 'kill-buffer-hook #'mlir-hl--cleanup nil t)
        (mlir-highlight-buffer))
    (remove-hook 'after-change-functions #'mlir-hl--schedule t)
    (remove-hook 'kill-buffer-hook #'mlir-hl--cleanup t)
    (mlir-hl--cleanup)))

;;;; Lightweight major mode for standalone `.mlir' files

(defconst mlir-mode--font-lock-keywords
  (mapcar (lambda (rule)
            (pcase-let ((`(,re ,grp ,face ,_prio) rule))
              (list re grp `(quote ,face))))
          mlir-hl--rules))

;;;###autoload
(define-derived-mode mlir-mode prog-mode "MLIR"
  "Lightweight Catppuccin major mode for `.mlir' files."
  (setq-local comment-start "// ")
  (setq-local comment-end "")
  (setq-local font-lock-defaults '(mlir-mode--font-lock-keywords)))

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.mlir\\'" . mlir-mode))

(provide 'mlir-highlight)
;;; mlir-highlight.el ends here
