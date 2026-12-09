;;; init.el --- Agent workspace -*- lexical-binding: t; -*-
(setq custom-file (expand-file-name "custom-local.el" user-emacs-directory))
(load custom-file t t)
(require 'package)
(add-to-list 'package-archives '("melpa" . "https://melpa.org/packages/") t)
(package-initialize)
(require 'markdown-mode)

;; GUI launches also need access to the harnesses and Node.
(let ((dirs (mapcar #'expand-file-name
                    '("~/.emacs.d/agent-tools/bin" "~/.local/bin" "/opt/homebrew/bin"))))
  (setq exec-path (delete-dups (append dirs exec-path)))
  (setenv "PATH" (mapconcat #'identity
                            (delete-dups (append dirs (parse-colon-path (getenv "PATH"))))
                            path-separator)))

(require 'agent-shell)
(setq agent-shell-busy-submit-default-function #'agent-shell-busy-submit-steer
      agent-shell-busy-submit-override-function #'agent-shell-busy-submit-queue)
;; Terminal-only macOS builds lack the native sleep backend.
(when (and (eq system-type 'darwin) (not (featurep 'ns)))
  (setq agent-shell-inhibit-system-sleep nil))
(require 'agent-shell-workspace)
(setq agent-shell-antigravity-acp-command
      '("/opt/homebrew/bin/agy" "acp"))
(setf (alist-get "mode" agent-shell-antigravity-default-config-options nil nil #'equal) "auto")
(setq agent-shell-agent-configs
      (list (agent-shell-antigravity-make-agent-config)
        (agent-shell-anthropic-make-claude-code-config)
        (agent-shell-openai-make-codex-config)))
(define-prefix-command 'local-agent-workspace-map)
(global-set-key (kbd "C-c A") 'local-agent-workspace-map)
(define-key local-agent-workspace-map (kbd "w") #'agent-shell-workspace-toggle)
(define-key local-agent-workspace-map (kbd "n") #'agent-shell-new-shell)

;; Terminal frames can report unspecified colors. Skip the sidebar tint there.
(defun local-agent-workspace-colors-defined-p (foreground background &rest _)
  (and foreground background (color-values foreground) (color-values background)))
(advice-add 'agent-shell-workspace--blend-color :before-while
            #'local-agent-workspace-colors-defined-p)
(load (expand-file-name "claude-history.el" user-emacs-directory))

;; Scroll one line per wheel event and follow the cursor without recentering.
(with-eval-after-load 'mwheel
  (setq mouse-wheel-scroll-amount (cons 1 (cdr mouse-wheel-scroll-amount))
        mouse-wheel-progressive-speed nil))
(setq scroll-conservatively 101)

(defun local-open-terminal ()
  "Open a zsh terminal in the current buffer's directory."
  (interactive)
  (ansi-term "/bin/zsh"))
(global-set-key (kbd "C-c t") #'local-open-terminal)

(load (expand-file-name "session-archive.el" user-emacs-directory))

(load (expand-file-name "terminal-image.el" user-emacs-directory))

(defalias 'start-codex-shell #'agent-shell-openai-start-codex)
(define-obsolete-function-alias 'codex-start-shell #'start-codex-shell "2026-12-08")
(defalias 'start-claude-shell #'agent-shell-anthropic-start-claude-code)
(define-obsolete-function-alias 'claude-start-shell #'start-claude-shell "2026-12-08")
(defalias 'start-antigravity-shell #'agent-shell-antigravity-start-agent)
(define-obsolete-function-alias 'antigravity-start-shell #'start-antigravity-shell "2026-12-08")

(defun local-vc-dir-find-file ()
  "Visit the file at point, preferring another editing window in this frame."
  (interactive)
  (let ((target (seq-find (lambda (window)
                            (and (not (window-dedicated-p window))
                                 (not (window-parameter window 'window-side))))
                          (cdr (window-list nil 'no-minibuffer)))))
    (if target
        (let ((file (expand-file-name (vc-dir-current-file))))
          (select-window target)
          (find-file file))
      (vc-dir-find-file))))

(with-eval-after-load 'vc-dir
  (define-key vc-dir-mode-map [remap vc-dir-find-file] #'local-vc-dir-find-file))

(load (expand-file-name "session-attention.el" user-emacs-directory))

(load (expand-file-name "agent-workspace.el" user-emacs-directory))
(load (expand-file-name "session-delete.el" user-emacs-directory))

;; Terminal frames (e.g. over SSH) match the GUI: light background, dark text.
(setq frame-background-mode (quote light))
(defun local-tty-light-frame (&optional frame)
  (unless (display-graphic-p frame)
    (frame-set-background-mode frame)
    (set-face-attribute (quote default) frame :background "white" :foreground "black")))
(add-hook (quote after-make-frame-functions) (function local-tty-light-frame))
(local-tty-light-frame)
