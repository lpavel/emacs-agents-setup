;;; session-delete.el --- Delete a selected provider conversation -*- lexical-binding: t; -*-

(require 'agent-workspace)
(require 'session-archive)

(defun local-session-delete-stamp-profile (read-rows provider)
  "Bind each picker row to the profile from which it was read."
  (if (not (derived-mode-p 'local-session-list-mode))
      (funcall read-rows provider)
    (let ((profile (ignore-errors (local-aw-profile (car provider)))))
      (mapcar (lambda (row) (cons (cons 'profile-at-listing profile) row))
              (funcall read-rows provider)))))

(advice-add 'local-session-read :around #'local-session-delete-stamp-profile)

(defun local-session-delete-target ()
  "Return (PROVIDER ID DIRECTORY TITLE PROFILE) for the exact selection."
  (cond
   ((derived-mode-p 'local-aw-mode)
    (pcase-let ((`(,root ,child ,_) (or (tabulated-list-get-id) (user-error "Select a workspace row"))))
      (when child (user-error "Select a parent conversation to delete"))
      (or (car (sqlite-select (local-aw-db)
                              "SELECT provider,sid,cwd,title,profile FROM sessions WHERE rowid=?"
                              (list root)))
          (user-error "The selected conversation is no longer in the workspace"))))
   ((derived-mode-p 'local-session-list-mode)
    (let* ((key (tabulated-list-get-id))
           (row (gethash key local-session-records)))
      (unless row (user-error "Select a session row"))
      (when (equal (alist-get 'openMode row) "antigravity-desktop")
        (user-error "Delete this Desktop conversation in Antigravity Desktop"))
      (list (car key) (alist-get 'id row) (alist-get 'dir row)
            (alist-get 'title row) (alist-get 'profile-at-listing row))))
   ((derived-mode-p 'agent-shell-mode 'agent-shell-viewport-view-mode 'agent-shell-viewport-edit-mode)
    (with-current-buffer (if (derived-mode-p 'agent-shell-mode) (current-buffer)
                           (or (agent-shell-shell-buffer :viewport-buffer (current-buffer) :no-create t :no-error t)
                               (user-error "This viewport has no shell")))
      (let* ((identifier (map-elt (agent-shell-get-config (current-buffer)) :identifier))
             (provider (car (seq-find (lambda (p) (eq identifier (nth 3 p))) local-session-providers)))
             (live (agent-shell-session-id))
             (key local-session-open-key))
        (when (and key (or (not (equal (car key) provider))
                           (and live (not (equal live (nth 2 key))))))
          (user-error "The buffer changed conversations; select the intended session row"))
        (list provider (or live (nth 2 key)) default-directory (buffer-name) local-aw-profile-id))))
   (t (user-error "Select a workspace row, a session-list row, or an agent shell"))))

(defun local-session-delete-run (provider id directory)
  (let ((status
         (pcase provider
           ("Codex" (call-process "codex" nil nil nil "delete" "--force" id))
           ("Claude"
            (call-process
             "node" nil nil nil "--input-type=module" "-e"
             (concat "import {pathToFileURL} from 'node:url';"
                     "const {deleteSession} = await import(pathToFileURL(process.argv[1]));"
                     "await deleteSession(process.argv[2],{dir:process.argv[3]});")
             (expand-file-name "agent-tools/lib/node_modules/@agentclientprotocol/claude-agent-acp/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs"
                               user-emacs-directory)
             id directory))
           ("Antigravity" (call-process "agy" nil nil nil "conversations" "clean" "--yes" id))
           (_ (user-error "Delete is unavailable for this provider")))))
    (unless (equal status 0)
      (user-error "%s did not confirm deletion. Check its session list and close any active writer before retrying" provider))))

(defun session-delete ()
  "Permanently delete the selected local provider conversation after confirmation."
  (interactive)
  (pcase-let* ((`(,provider ,id ,directory ,title ,profile) (local-session-delete-target))
               (origin (current-buffer))
               (process-environment process-environment))
    (unless (and (stringp id)
                 (string-match-p "\\`[[:xdigit:]]\\{8\\}\\(?:-[[:xdigit:]]\\{4\\}\\)\\{3\\}-[[:xdigit:]]\\{12\\}\\'" id))
      (user-error "Select a saved session with a full UUID"))
    (unless (and (member provider '("Claude" "Codex" "Antigravity")) (equal profile (local-aw-profile provider)))
      (user-error "Refresh the session list under the original provider profile before deleting"))
    (when (equal provider "Claude")
      (unless (and (stringp directory) (file-name-absolute-p directory))
        (user-error "The selected Claude session has no project directory"))
      (setq directory (directory-file-name (expand-file-name directory))))
    (let ((shells
           (seq-filter
            (lambda (b)
              (with-current-buffer b
                (and (equal profile local-aw-profile-id)
                     (eq (nth 3 (assoc provider local-session-providers))
                         (map-elt (agent-shell-get-config b) :identifier))
                     (equal id (or (agent-shell-session-id) (nth 2 local-session-open-key)))
                     (or (not (equal provider "Claude"))
                         (equal directory (directory-file-name (expand-file-name default-directory)))))))
            (agent-shell-buffers))))
      (dolist (shell shells)
        (with-current-buffer shell
          (when (and (not local-session-resume-failed) (local-session-busy-or-drafting-p))
            (user-error "Finish the turn or clear the draft before deleting this session"))))
      (when (yes-or-no-p
             (format "%s local %s conversation %s [%s]%s? "
                     (if shells "Close its Emacs shell(s) and permanently delete" "Permanently delete")
                     provider (local-session-label title) id
                     (if (equal provider "Claude") (format " in %s" directory) "")))
        (dolist (shell shells)
          (unless (kill-buffer shell) (user-error "Session deletion cancelled")))
        (local-session-delete-run provider id directory)
        (if (equal provider "Claude")
            (sqlite-execute (local-aw-db) "UPDATE sessions SET hidden=1 WHERE provider=? AND sid=? AND profile=? AND cwd=?"
                            (list provider id profile directory))
          (sqlite-execute (local-aw-db) "UPDATE sessions SET hidden=1 WHERE provider=? AND sid=? AND profile=?"
                          (list provider id profile)))
        (local-aw-changed)
        (when (buffer-live-p origin)
          (with-current-buffer origin
            (when (derived-mode-p 'local-session-list-mode) (revert-buffer))))
        (message "Deleted local %s conversation %s" provider id)))))

(provide 'session-delete)
