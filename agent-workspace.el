;;; agent-workspace.el --- Persistent Agent Shell working set -*- lexical-binding: t; -*-
(require 'agent-shell)
(require 'tabulated-list)
(require 'sqlite)
(require 'cl-lib)
(unless (fboundp 'local-session-open-record)
  (load (expand-file-name "claude-history.el" user-emacs-directory)))

(defvar local-aw-directory (expand-file-name "agent/workspace/" user-emacs-directory))
(defvar local-aw-db nil)
(defvar local-aw-timer nil)
(defvar local-aw-watch-timer nil)
(defvar local-aw-last-state nil)
(defvar local-aw-retry-at nil)
(defvar-local local-aw-subscribed nil)
(defvar-local local-aw-root nil)
(defvar-local local-aw-parents nil)
(defvar-local local-aw-profile-id nil)
(defvar-local local-aw-folded nil)
(defvar local-aw-last-visited nil)
(defconst local-aw-buffer "*Agent workspace*")

(defun local-aw-open-database (file &optional read-only)
  ;; Some open failures return nil before a SQLite handle exists.
  (or (sqlite-open file read-only)
      (signal 'sqlite-error '("Unable to open workspace data source" "unable to open database file" 14 14))))

(defun local-aw-db ()
  (or local-aw-db
      (progn
        (make-directory local-aw-directory t)
        (set-file-modes local-aw-directory #o700)
        (let ((db (local-aw-open-database (expand-file-name "sessions.sqlite" local-aw-directory))))
          (sqlite-execute db "PRAGMA busy_timeout=2000")
          (sqlite-execute db "CREATE TABLE IF NOT EXISTS sessions
            (provider TEXT, sid TEXT, cwd TEXT, account TEXT, profile TEXT, title TEXT, transcript TEXT,
             visited REAL, hidden INTEGER DEFAULT 0, UNIQUE(provider,sid,cwd,account,profile))")
          (sqlite-execute db "CREATE TABLE IF NOT EXISTS children
            (root INTEGER, id TEXT, parent TEXT, title TEXT, status TEXT, PRIMARY KEY(root,id))")
          (sqlite-execute db "CREATE TABLE IF NOT EXISTS waits
            (root INTEGER, kind TEXT, req TEXT, owner TEXT, block TEXT, PRIMARY KEY(root,kind,req))")
          (setq local-aw-db db)))))

(defun local-aw-profile (provider)
  "Identify the local launch profile without storing credentials."
  (let* ((root (expand-file-name (pcase provider
                                   ("Claude" (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude"))
                                   ("Codex" (or (getenv "CODEX_HOME") "~/.codex"))
                                   (_ "~/.gemini/antigravity"))))
         (file (pcase provider ("Claude" (concat root ".json"))
                      ("Codex" (expand-file-name "auth.json" root))))
         (identity (when (and file (file-readable-p file))
                     (with-temp-buffer
                       (let ((coding-system-for-read 'utf-8-unix))
                         (insert-file-contents file))
                       (let ((json (json-parse-buffer :object-type 'alist)))
                         (pcase provider
                           ("Claude" (map-nested-elt json '(oauthAccount accountUuid)))
                           ("Codex" (map-nested-elt json '(tokens account_id)))))))))
    (secure-hash 'sha256 (concat root "|" identity))))

(defun local-aw-register ()
  (when-let* ((sid (agent-shell-session-id))
              (provider (seq-find
                         (lambda (p) (eq (nth 3 p) (map-elt (agent-shell-get-config (current-buffer)) :identifier)))
                         local-session-providers)))
    (let* ((account (or (nth 1 local-session-open-key) "Account unrecorded"))
           (cwd (directory-file-name (expand-file-name default-directory)))
           (title (or (and local-session-open-key (car-safe tab-line-format)
                           (stringp (car tab-line-format)) (car tab-line-format))
                      (map-nested-elt (agent-shell--state) '(:session :title)) (buffer-name)))
           (profile (or local-aw-profile-id (setq local-aw-profile-id (local-aw-profile (car provider)))))
           (key (list (car provider) sid cwd account profile))
           (db (local-aw-db)))
      (sqlite-execute db "INSERT INTO sessions(provider,sid,cwd,account,profile,title,transcript,visited)
          VALUES(?,?,?,?,?,?,?,?) ON CONFLICT(provider,sid,cwd,account,profile) DO UPDATE SET
          title=excluded.title,transcript=coalesce(excluded.transcript,sessions.transcript)"
                      (append key (list (truncate-string-to-width (local-session-label (substring-no-properties title)) 160 nil nil "…") local-session-transcript (float-time))))
      (setq local-aw-root (caar (sqlite-select db "SELECT rowid FROM sessions
           WHERE provider=? AND sid=? AND cwd=? AND account=? AND profile=?" key))))))

(defun local-aw-live (root)
  (seq-find (lambda (buffer)
              (and (equal root (buffer-local-value 'local-aw-root buffer))
                   (not (buffer-local-value 'local-session-resume-failed buffer))))
            (agent-shell-buffers)))

(defun local-aw-state-signature ()
  ;; A single SQLite counter catches commits from other Emacs processes.
  ;; Local shell state can settle after the input or completion callback.
  (cons (caar (sqlite-select (local-aw-db) "PRAGMA data_version"))
        (mapcar (lambda (b) (cons b (agent-shell-status :shell-buffer b)))
                (agent-shell-buffers))))

(defun local-aw-handle-read-error (err)
  ;; SQLITE_CANTOPEN can occur during either the open or the first query.
  (unless (or (and (integerp (nth 3 err)) (= (logand (nth 3 err) 255) 14))
              (and (stringp (cadr err))
                   (string-prefix-p "unable to open database" (cadr err))))
    (signal (car err) (cdr err)))
  (setq local-aw-retry-at (+ (float-time) 5))
  (with-current-buffer local-aw-buffer
    (setq mode-line-process " [database unavailable; retrying]")
    (force-mode-line-update)))

(defun local-aw-refresh ()
  (setq local-aw-timer nil)
  (when (get-buffer-window local-aw-buffer t)
    (with-current-buffer local-aw-buffer
      (condition-case err
          ;; Fetch everything before replacing the last successful display.
          (let ((signature (local-aw-state-signature))
                (tabulated-list-entries (local-aw-entries)))
            (tabulated-list-print t)
            (setq local-aw-last-state signature)
            (when local-aw-retry-at
              (setq local-aw-retry-at nil mode-line-process nil)
              (force-mode-line-update)))
        (sqlite-error (local-aw-handle-read-error err))))))

(defun local-aw-changed ()
  (when (and (get-buffer-window local-aw-buffer t) (not local-aw-timer)
             (or (null local-aw-retry-at) (>= (float-time) local-aw-retry-at)))
    (setq local-aw-timer (run-at-time 0.15 nil #'local-aw-refresh))))

(defun local-aw-watch ()
  (if (get-buffer-window local-aw-buffer t)
      (condition-case err
          (when (or local-aw-retry-at (not (equal local-aw-last-state (local-aw-state-signature))))
            (local-aw-changed))
        (sqlite-error (local-aw-handle-read-error err)))
    (when local-aw-watch-timer (cancel-timer local-aw-watch-timer))
    (setq local-aw-watch-timer nil)))

(defun local-aw-window-changed (&rest _)
  (when (and (get-buffer-window local-aw-buffer t) (not local-aw-watch-timer))
    (setq local-aw-watch-timer (run-at-time 1 1 #'local-aw-watch)))
  ;; Returning through the buffer switcher skips the agent-workspace command.
  (local-aw-changed))

(defun local-aw-touch ()
  (when (and local-aw-root (not (eq (current-buffer) local-aw-last-visited)))
    (setq local-aw-last-visited (current-buffer))
    (sqlite-execute (local-aw-db) "UPDATE sessions SET visited=? WHERE rowid=?"
                    (list (float-time) local-aw-root))))

(defun local-aw-visit-window (&rest _)
  (when-let* ((buf (window-buffer (selected-window)))
              (shell (cond ((with-current-buffer buf (derived-mode-p 'agent-shell-mode)) buf)
                           ((with-current-buffer buf (derived-mode-p 'agent-shell-viewport-view-mode
                                                                     'agent-shell-viewport-edit-mode))
                            (agent-shell-shell-buffer :viewport-buffer buf :no-create t)))))
    (with-current-buffer shell (local-aw-touch))))

(defvar local-aw-request-session nil)

(defun local-aw-request-context (original &rest args)
  ;; The shell's permission event omits the wire sessionId. Preserve it
  ;; for the synchronous event without changing request dispatch.
  (let ((local-aw-request-session
         (map-nested-elt (plist-get args :acp-request) '(params sessionId))))
    (apply original args)))

(advice-add 'agent-shell--on-request :around #'local-aw-request-context)

(cl-defun local-aw-child-notification (&key state acp-notification)
  (let* ((params (map-elt acp-notification 'params))
         (update (map-elt params 'update))
         (id (map-elt update 'subagentSessionId)))
    (when (and (stringp id) (member (map-elt update 'sessionUpdate)
                                    '("subagent_spawned" "subagent_state_update")))
      (with-current-buffer (map-elt state :buffer)
        (when (or local-aw-root (local-aw-register))
          (let* ((parent (map-elt params 'sessionId))
                 (sid (agent-shell-session-id)))
            (unless (equal sid id)
              (sqlite-execute (local-aw-db) "INSERT INTO children VALUES(?,?,?,?,?)
                ON CONFLICT(root,id) DO UPDATE SET parent=coalesce(excluded.parent,parent),
                title=coalesce(excluded.title,title),status=coalesce(excluded.status,status)"
                              (list local-aw-root id (unless (equal parent sid) parent)
                                    (map-elt update 'name) (map-elt update 'state)))
              (local-aw-changed))))))))

(advice-add 'agent-shell--on-notification :before #'local-aw-child-notification)

(defun local-aw-tool (data)
  (let* ((meta (map-nested-elt data '(:meta claudeCode)))
         (parent (map-elt meta 'parentToolUseId))
         (id (map-elt data :tool-call-id))
         (tool (map-elt data :tool-call))
         (name (map-elt meta 'toolName))
         (thread (map-nested-elt tool '(:raw-input agentThreadId))))
    (when (and id (stringp thread)) (puthash id thread local-aw-parents))
    (when (or thread (map-nested-elt tool '(:raw-input receiverThreadIds))) (local-aw-changed))
    (when (and id parent)
      (puthash id parent local-aw-parents)
      ;; Replay can omit the earlier Agent/Task launch. Parent attribution
      ;; is still explicit, so retain a child row even without its title.
      (unless (gethash (cons 'known parent) local-aw-parents)
        (sqlite-execute (local-aw-db) "INSERT OR IGNORE INTO children(root,id,title) VALUES(?,?,?)"
                        (list local-aw-root parent "Delegated task"))
        (puthash (cons 'known parent) t local-aw-parents)
        (local-aw-changed)))
    (when (and id (member name '("Agent" "Task")))
      (sqlite-execute (local-aw-db) "INSERT INTO children(root,id,parent,title,status) VALUES(?,?,?,?,?)
        ON CONFLICT(root,id) DO UPDATE SET parent=coalesce(excluded.parent,parent),
        title=coalesce(excluded.title,title),status=coalesce(excluded.status,status)"
                      (list local-aw-root id parent (or (map-elt tool :description) (map-elt tool :title))
                            (map-elt tool :status)))
      (local-aw-changed))))

(defun local-aw-event (event)
  (let* ((kind (map-elt event :event))
         (data (map-elt event :data)))
    (when (or (not local-aw-root) (memq kind '(init-finished session-title-changed)))
      (local-aw-register))
    (when local-aw-root
      (pcase kind
        ('tool-call-update (local-aw-tool data))
        ((or 'permission-request 'elicitation-request)
         (let* ((tool (map-elt data :tool-call-id))
                (req (format "%s" (map-elt data :request-id)))
                (approval (eq kind 'permission-request))
                (owner (or (and local-aw-request-session
                                 (not (equal local-aw-request-session (agent-shell-session-id)))
                                 local-aw-request-session)
                            (gethash tool local-aw-parents)
                           (map-nested-elt data '(:meta claudeCode parentToolUseId)))))
           (sqlite-execute (local-aw-db) "INSERT INTO waits VALUES(?,?,?,?,?)
              ON CONFLICT(root,kind,req) DO UPDATE SET owner=coalesce(excluded.owner,waits.owner),block=excluded.block"
                           (list local-aw-root (if approval "Needs approval" "Needs an answer")
                                 req owner (if approval (concat "permission-" tool) (concat "elicitation-" req))))))
        ((or 'permission-response 'elicitation-response)
         (sqlite-execute (local-aw-db) "DELETE FROM waits WHERE root=? AND kind=? AND req=?"
                         (list local-aw-root (if (eq kind 'permission-response) "Needs approval" "Needs an answer")
                               (format "%s" (map-elt data :request-id)))))
        ('input-submitted
         (local-aw-touch)
         ;; A fresh turn supersedes historical waits; steered input can
         ;; arrive with a live request, which must remain visible.
         (dolist (w (sqlite-select (local-aw-db) "SELECT kind,req,owner,block FROM waits WHERE root=?" (list local-aw-root)))
           (unless (local-aw-live-wait-p (current-buffer) w)
             (sqlite-execute (local-aw-db) "DELETE FROM waits WHERE root=? AND kind=? AND req=?"
                             (list local-aw-root (car w) (cadr w))))))
        ('turn-complete (sqlite-execute (local-aw-db) "DELETE FROM waits WHERE root=?" (list local-aw-root))))
      (unless (eq kind 'tool-call-update) (local-aw-changed)))))

(defun local-aw-attach ()
  (unless local-aw-subscribed
    ;; Negotiate structured questions when this shell next initializes.
    (setq-local agent-shell-elicitation--experimental-feature-enabled t)
    (setq local-aw-parents (make-hash-table :test #'equal))
    (dolist (kind '(init-finished session-title-changed tool-call-update permission-request
                    elicitation-request permission-response elicitation-response input-submitted turn-complete clean-up))
      (agent-shell-subscribe-to :shell-buffer (current-buffer) :event kind :on-event #'local-aw-event))
    (setq local-aw-subscribed t)
    (when (local-aw-register)
      ;; Loading the feature mid-turn must also capture existing prompts.
      (let ((state (agent-shell--state)))
        (dolist (tool (map-elt state :tool-calls))
          (when-let* ((req (map-elt (cdr tool) :permission-request-id)))
            (local-aw-event `((:event . permission-request)
                              (:data (:request-id . ,req) (:tool-call-id . ,(car tool)))))))
        (dolist (form (map-elt state :elicitations))
          (when (eq 'pending (map-elt (cdr form) :status))
            (local-aw-event `((:event . elicitation-request)
                              (:data (:request-id . ,(car form))
                                     (:tool-call-id . ,(map-elt (cdr form) :tool-call-id)))))))))))

(defun local-aw-codex-children (db sid)
  ;; Only inspect edges rooted at this working session. Never scan transcripts.
  (sqlite-select db "WITH RECURSIVE edges(parent,id) AS (
    SELECT parent_thread_id,child_thread_id FROM thread_spawn_edges WHERE parent_thread_id=?
    UNION SELECT e.parent_thread_id,e.child_thread_id FROM thread_spawn_edges e JOIN edges ON e.parent_thread_id=edges.id)
    SELECT id, nullif(parent,?), coalesce(nullif(t.agent_nickname,''),nullif(t.agent_role,''),'Codex child'),
    'Recorded' FROM edges LEFT JOIN threads t USING(id)" (list sid sid)))

(defun local-aw-live-wait-p (buffer wait)
  (when buffer
    (with-current-buffer buffer
      (let ((state (agent-shell--state)) (block (nth 3 wait)))
        (if (string-prefix-p "permission-" block)
            (equal (nth 1 wait) (format "%s" (map-nested-elt state
                    (list :tool-calls (substring block 11) :permission-request-id))))
          (seq-some (lambda (e) (and (equal (format "%s" (car e)) (nth 1 wait))
                                      (eq (map-elt (cdr e) :status) 'pending)))
                    (map-elt state :elicitations)))))))

(defun local-aw-entries ()
  (let* ((rows (sqlite-select (local-aw-db) "SELECT rowid,provider,sid,account,title,visited,profile,transcript
                   FROM sessions WHERE hidden=0 ORDER BY visited DESC"))
         (file (expand-file-name "state_5.sqlite" (or (getenv "CODEX_HOME") "~/.codex")))
         (db (and (seq-find (lambda (row) (equal (nth 1 row) "Codex")) rows)
                  (file-readable-p file) (local-aw-open-database file t))))
    (unwind-protect
        (let* ((tables (and db (mapcar #'car (sqlite-select db "SELECT name FROM sqlite_master
                              WHERE type='table' AND name IN ('threads','thread_spawn_edges')"))))
               (profile (and (member "threads" tables) (local-aw-profile "Codex"))))
          ;; Codex assigns an ID before it saves a thread. A closed empty
          ;; shell cannot be resumed. Filter the view only: another Emacs
          ;; may own the shell, or Codex may still be writing its first turn.
          (when profile
            (setq rows
                  (seq-remove
                   (pcase-lambda (`(,root ,provider ,sid ,_ ,_ ,_ ,record-profile ,path))
                     (and (equal provider "Codex") (equal record-profile profile)
                          (not (local-aw-live root)) (not (local-session-stamp path))
                          (not (sqlite-select db "SELECT 1 FROM threads WHERE id=?" (list sid)))))
                   rows)))
          (local-aw-format-entries rows (and (member "thread_spawn_edges" tables) db)))
      (when db (sqlite-close db)))))

(defun local-aw-format-entries (sessions codex-edges-db)
  (let (groups)
    (pcase-dolist (`(,root ,provider ,sid ,account ,title ,visited . ,_) sessions)
      (let* ((buffer (local-aw-live root))
             (kids (append (sqlite-select (local-aw-db) "SELECT id,parent,title,status FROM children WHERE root=?" (list root))
                           (and codex-edges-db (equal provider "Codex") (local-aw-codex-children codex-edges-db sid))))
             (waits (sqlite-select (local-aw-db) "SELECT kind,req,owner,block FROM waits WHERE root=?" (list root)))
             (current (seq-filter (lambda (w) (local-aw-live-wait-p buffer w)) waits))
             (rank (cond (current 0) (waits 1) (t 2)))
             (owner (lambda (w) (and (assoc (nth 2 w) kids) (nth 2 w))))
             (direct (seq-find (lambda (w) (not (funcall owner w))) current))
             (count (length (delete-dups (delq nil (mapcar owner current)))))
             (summary (string-join (delq nil (list (car direct)
                          (when (> count 0) (format "%d %s waiting" count (if (= count 1) "child" "children"))))) " + "))
             (status (cond ((not (string-empty-p summary)) summary) (waits "Was waiting")
                           (buffer (capitalize (symbol-name (agent-shell-status :shell-buffer buffer))))
                           (t "Ready to resume")))
             (folded (memq root local-aw-folded))
             (rows (list (list (list root nil (nth 3 (or direct (car current))))
                               (vector (concat (cond ((null kids) "  ") (folded "▸ ") (t "▾ ")) (local-session-label title))
                                       (propertize status 'face (cond (current 'warning) (waits 'shadow) (t 'default))) provider account)))))
        (unless folded
          (let (seen)
            (cl-labels ((walk (kid depth)
                          (unless (member (car kid) seen)
                            (push (car kid) seen)
                            (let* ((id (car kid))
                                   (pending (seq-find (lambda (w) (equal id (nth 2 w))) current))
                                   (old (seq-find (lambda (w) (equal id (nth 2 w))) waits)))
                              (push (list (list root id (nth 3 pending))
                                          (vector (concat (make-string (* depth 2) ?\s) "↳ " (local-session-label (or (nth 2 kid) "Child")))
                                                  (cond (pending (propertize (car pending) 'face 'warning)) (old "Was waiting")
                                                        ((member (nth 3 kid) '("completed" "failed" "cancelled" "disconnected")) (capitalize (nth 3 kid)))
                                                        ((and buffer (equal (nth 3 kid) "in_progress")) "Last seen running")
                                                        (t "Recorded")) "" "")) rows)
                              (dolist (child kids) (when (equal (nth 1 child) id) (walk child (1+ depth))))))))
              (dolist (kid kids) (unless (assoc (nth 1 kid) kids) (walk kid 1))))))
        (push (list rank visited (nreverse rows)) groups)))
    (mapcan #'caddr (sort groups (lambda (a b) (if (= (car a) (car b)) (> (cadr a) (cadr b)) (< (car a) (car b))))))))

(defun local-aw-open ()
  (interactive)
  (pcase-let* ((`(,root ,_child ,block) (or (tabulated-list-get-id) (user-error "Select a session")))
               (buffer (local-aw-live root)))
    (if buffer
        (progn (switch-to-buffer buffer)
               (when block
                 (goto-char (point-max))
                 (when-let* ((hit (text-property-search-backward
                                   'agent-shell-ui-state block
                                   (lambda (wanted state) (equal (format "%s-%s" (map-elt (agent-shell--state) :request-count) wanted) (map-elt state :qualified-id))))))
                   (goto-char (prop-match-beginning hit)))))
      (pcase-let* ((`(,provider ,sid ,dir ,account ,title ,path ,profile)
                    (car (sqlite-select (local-aw-db) "SELECT provider,sid,cwd,account,title,transcript,profile
                                                        FROM sessions WHERE rowid=?" (list root))))
                   (key (list provider account sid))
                   (row (list (cons 'id sid) (cons 'dir dir) (cons 'title title) (cons 'transcript path))))
        (unless (equal profile (local-aw-profile provider))
          (user-error "Switch to the original %s profile before resuming this session" provider))
        (local-session-open-record key row)))))

(defun local-aw-toggle ()
  (interactive)
  (when-let* ((root (car (tabulated-list-get-id))))
    (setq local-aw-folded (if (memq root local-aw-folded) (delq root local-aw-folded) (cons root local-aw-folded)))
    (tabulated-list-print t)))

(defun local-aw-remove ()
  (interactive)
  (when-let* ((id (tabulated-list-get-id)))
    (when (nth 1 id) (user-error "Select the parent session to remove its group"))
    (when (y-or-n-p "Remove this conversation from your working set? ")
      (sqlite-execute (local-aw-db) "UPDATE sessions SET hidden=1 WHERE rowid=?" (list (car id)))
      (tabulated-list-print t))))

(defun agent-workspace-add ()
  "Return this live Agent Shell session to the working set."
  (interactive)
  (unless (and (derived-mode-p 'agent-shell-mode) (local-aw-register)) (user-error "Select a live Agent Shell buffer"))
  (sqlite-execute (local-aw-db) "UPDATE sessions SET hidden=0 WHERE rowid=?" (list local-aw-root))
  (local-aw-changed))

(define-derived-mode local-aw-mode tabulated-list-mode "Agent workspace"
  (setq tabulated-list-format [("Conversation" 40 nil) ("Status" 30 nil) ("Agent" 13 nil) ("Account" 24 nil)]
        tabulated-list-entries #'local-aw-entries
        truncate-lines t)
  (define-key local-aw-mode-map (kbd "RET") #'local-aw-open)
  (define-key local-aw-mode-map (kbd "TAB") #'local-aw-toggle)
  (define-key local-aw-mode-map (kbd "d") #'local-aw-remove)
  (tabulated-list-init-header)
  (hl-line-mode 1))

(defun agent-workspace ()
  "Show Emacs working sessions. RET opens, TAB folds, d removes, g refreshes."
  (interactive)
  (let ((fresh (not (get-buffer local-aw-buffer))))
    (pop-to-buffer-same-window (get-buffer-create local-aw-buffer))
    (unless (derived-mode-p 'local-aw-mode) (local-aw-mode))
    (local-aw-refresh)
    (when fresh (goto-char (point-min)))))

(add-hook 'window-buffer-change-functions #'local-aw-window-changed)
(local-aw-window-changed)
(add-hook 'agent-shell-mode-hook #'local-aw-attach)
(add-hook 'window-selection-change-functions #'local-aw-visit-window)
(add-hook 'window-buffer-change-functions #'local-aw-visit-window)
(dolist (buffer (agent-shell-buffers)) (with-current-buffer buffer (local-aw-attach)))
(provide 'agent-workspace)
