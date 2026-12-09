;;; session-archive.el --- Archive a conversation from its shell or picker -*- lexical-binding: t; -*-

(require 'agent-shell)
(require 'tabulated-list)

(defun local-archive-target ()
  "Return the provider and exact session ID at point."
  (cond
   ((derived-mode-p 'local-session-list-mode)
    (let* ((key (or (tabulated-list-get-id) (user-error "Select a session row")))
           (provider (assoc (car key) local-session-providers)))
      (list (nth 3 provider) (nth 2 key))))
   ((derived-mode-p 'agent-shell-mode 'agent-shell-viewport-view-mode 'agent-shell-viewport-edit-mode)
    (let ((buffer (if (derived-mode-p 'agent-shell-mode) (current-buffer)
                    (agent-shell-shell-buffer :no-create t :no-error t))))
      (unless buffer (user-error "This viewport has no shell"))
      (with-current-buffer buffer
        (let* ((provider (map-elt (agent-shell-get-config buffer) :identifier))
               (key (bound-and-true-p local-session-open-key))
               (saved-provider (nth 3 (assoc (car key) local-session-providers)))
               (live-id (agent-shell-session-id :shell-buffer buffer)))
          (if (and (eq provider 'codex) (eq saved-provider 'codex))
              (progn
                (when (and live-id (not (equal live-id (nth 2 key))))
                  (user-error "This buffer changed sessions; archive the intended row in M-x codex-sessions"))
                (list provider (nth 2 key)))
            (list provider live-id))))))
   (t (user-error "Run this from an agent shell or a session list"))))

(defun local-archive-run (name program &rest args)
  (unless (equal 0 (apply #'call-process program nil nil nil args))
    (user-error "%s could not archive this session" name)))

(defun local-codex-call (destination id &rest options)
  (apply #'call-process "python3" nil destination nil
         (expand-file-name "codex-archive.py" user-emacs-directory) id options))

(defun local-codex-read-history (id)
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix))
      (unless (equal 0 (local-codex-call (list t nil) id "--history"))
        (user-error "Codex could not read this conversation")))
    (if (= 0 (buffer-size)) "No saved messages yet." (buffer-string))))

(defun codex-saved-history ()
  "Read saved user and assistant messages from the selected Codex conversation."
  (interactive)
  (pcase-let ((`(,provider ,id) (local-archive-target)))
    (unless (and (eq provider 'codex) id) (user-error "Select a saved Codex conversation"))
    (let ((history (local-codex-read-history id))
          (buffer (get-buffer-create (format "*Codex history %s*" id))))
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert history)
          (goto-char (point-min)))
        (special-mode))
      (pop-to-buffer buffer))))

(defun local-saved-history-at-point ()
  (interactive)
  (if (equal (car (tabulated-list-get-id)) "Codex")
      (codex-saved-history)
    (claude-saved-history)))

(defun local-bind-saved-history ()
  (define-key local-session-list-mode-map (kbd "v") #'local-saved-history-at-point))

(add-hook 'local-session-list-mode-hook #'local-bind-saved-history)
(local-bind-saved-history)

(defvar-local local-codex-history-shown nil)

(defun local-codex-show-failed-history (buffer)
  "Display the saved messages at the top of a failed Codex shell."
  (with-current-buffer buffer
    (when (and (equal (car local-session-open-key) "Codex")
               (not local-codex-history-shown))
      (let ((history (condition-case nil
                         (local-codex-read-history (nth 2 local-session-open-key))
                       (error nil))))
        (when history
          (let ((inhibit-read-only t))
            (goto-char (point-min))
            (insert (propertize "Saved conversation (read-only)\n\n" 'face 'bold)
                    history "\n\n")
            (setq-local local-codex-history-shown t)
            (goto-char (point-min))
            (dolist (window (get-buffer-window-list buffer nil t))
              (set-window-point window (point-min))
              (set-window-start window (point-min))))
          (message "Showing saved Codex history. Reopen from the picker to retry live access."))))))

(advice-add 'local-session-report-load-failure :after #'local-codex-show-failed-history)

(defvar-local local-codex-archive-state nil)

(defun local-codex-archive-owner (id)
  "Find the exact owner in this shell, viewport, or saved-session row."
  (let ((shell
         (cond
          ((derived-mode-p 'agent-shell-mode) (current-buffer))
          ((derived-mode-p 'agent-shell-viewport-view-mode 'agent-shell-viewport-edit-mode)
           (agent-shell-shell-buffer :viewport-buffer (current-buffer) :no-create t :no-error t))
          ((derived-mode-p 'local-session-list-mode)
           (let ((key (tabulated-list-get-id)))
             (seq-find (lambda (b) (equal key (buffer-local-value 'local-session-open-key b)))
                       (agent-shell-buffers)))))))
    (when (and shell
               (eq (map-elt (agent-shell-get-config shell) :identifier) 'codex)
               (equal id (agent-shell-session-id :shell-buffer shell))
               (with-current-buffer shell
                 (or local-codex-archive-state (map-elt (agent-shell--state) :client))))
      shell)))

(defun local-codex-archive-live (shell id origin)
  "Release this conversation through its owner before archiving the same ID."
  (with-current-buffer shell
    (when (eq local-codex-archive-state 'pending)
      (user-error "Archive is already in progress"))
    (let ((closed (eq local-codex-archive-state 'closed))
          (root (bound-and-true-p local-aw-root)))
      (cl-labels
          ((finish (retries)
             (when (buffer-live-p shell)
               (with-current-buffer shell
                 (pcase (local-codex-call nil id)
                   (0
                    (setq local-codex-archive-state 'closed)
                    (when (and root (fboundp 'local-aw-db))
                      (sqlite-execute (local-aw-db)
                                      "UPDATE sessions SET hidden=1 WHERE rowid=? AND sid=?"
                                      (list root id))
                      (local-aw-changed))
                    (kill-buffer shell)
                    (when (buffer-live-p origin)
                      (with-current-buffer origin
                        (when (derived-mode-p 'local-session-list-mode) (revert-buffer))))
                    (message "Session archived"))
                   (3
                    (if retries
                        (run-at-time (car retries) nil #'finish (cdr retries))
                      (setq local-codex-archive-state 'closed)
                      (message "Archive incomplete: Codex still reports an active writer after this shell closed.")))
                   (_ (setq local-codex-archive-state 'closed)
                      (message "Session closed here, but archive failed. Retry M-x archive-session."))))))
           (release ()
             ;; session/close acknowledges the conversation close. The
             ;; per-shell adapter and its app-server may still hold the writer.
             (setq local-session-resume-failed t buffer-read-only t)
             (when (map-elt (agent-shell--state) :client) (agent-shell--shutdown))
             (run-at-time 0 nil #'finish '(0.25 0.5 1 2))))
        (setq local-codex-archive-state 'pending)
        (if closed (release)
          (condition-case err
              (acp-send-request
               :client (map-elt (agent-shell--state) :client)
               :buffer shell
               :request `((:method . "session/close") (:params (sessionId . ,id)))
               :on-success (lambda (_response) (release))
               :on-failure (lambda (_error)
                             (setq local-codex-archive-state nil)
                             (message "Codex could not close this session. Archive was not requested.")))
            (error (setq local-codex-archive-state nil) (signal (car err) (cdr err)))))))))

(defun local-archive-live-shell (id)
  "Return the live Agent Shell buffer holding session ID, if any."
  (seq-find (lambda (buffer) (equal id (agent-shell-session-id :shell-buffer buffer)))
            (agent-shell-buffers)))

(defun local-archive-end-shell (shell)
  "Stop SHELL's agent and mark it ended, so it is neither used nor resumed."
  (with-current-buffer shell
    (setq-local local-session-resume-failed t)
    (setq buffer-read-only t)
    (when (map-elt (agent-shell--state) :client) (agent-shell--shutdown))))

(defun local-archive-hide-in-workspace (id)
  "Remove session ID from the agent workspace's working set."
  (when (fboundp 'local-aw-db)
    (sqlite-execute (local-aw-db) "UPDATE sessions SET hidden=1 WHERE sid=?" (list id))
    (local-aw-changed)))

(cl-defun archive-session ()
  "Archive the current conversation, or the selected session-list row."
  (interactive)
  (pcase-let ((`(,provider ,id) (local-archive-target)))
    (unless (and (stringp id) (> (length id) 0)) (user-error "No saved session selected yet; wait for startup or archive its session-list row"))
    (pcase provider
      ('claude-code
       (let ((sdk (expand-file-name
                   "agent-tools/lib/node_modules/@agentclientprotocol/claude-agent-acp/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs"
                   user-emacs-directory))
             (shell (local-archive-live-shell id)))
         ;; End the conversation first so no turn writes to it after the mark.
         (when shell (local-archive-end-shell shell))
         (local-archive-run "Claude" "node" "--input-type=module" "-e"
                            "import {pathToFileURL} from 'node:url'; const {archiveSession} = await import(pathToFileURL(process.argv[1])); await archiveSession(process.argv[2]);"
                            sdk id)
         (local-archive-hide-in-workspace id)
         (when (buffer-live-p shell)
           (let ((kill-buffer-query-functions nil)) (kill-buffer shell)))))
      ('codex
       (when-let* ((owner (local-codex-archive-owner id)))
         (cl-return-from archive-session
           (local-codex-archive-live owner id (current-buffer))))
       (pcase (local-codex-call nil id)
         (0 nil)
         (3 (user-error "Codex reports an active writer. Archive this chat in the app that has it open"))
         (_ (user-error "Codex could not archive the selected session"))))
      (_ (user-error "Archive is unavailable for this provider")))
    (when (derived-mode-p 'local-session-list-mode) (revert-buffer))
    (message "Session archived")))

(define-obsolete-function-alias 'session-archive #'archive-session "2026-12-08")

(provide 'session-archive)
