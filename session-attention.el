;;; session-attention.el --- Agent Shell attention notifications -*- lexical-binding: t; -*-
(require 'agent-shell)

(defvar-local local-agent-attention-subscribed nil)
(defvar-local local-agent-attention-seen nil)

(defun local-agent-attention-label ()
  ;; Session titles can contain the first prompt. Keep those inside Emacs.
  (let ((id (agent-shell-session-id))
        (provider (map-elt (agent-shell-get-config (current-buffer)) :mode-line-name)))
    (format "%s %s" (or provider "Agent") (if (stringp id) (substring id (max 0 (- (length id) 8))) "(new)"))))

(defun agent-sessions-needing-input ()
  "Jump to a blocked session, or choose among the sessions awaiting input."
  (interactive)
  (let (choices)
    (dolist (buffer (agent-shell-buffers))
      (with-current-buffer buffer
        (when (eq (agent-shell-status) 'blocked)
          (push (cons (format "%s • %s • %s"
                              (local-agent-attention-label)
                              (or (map-nested-elt (agent-shell--state) '(:session :title))
                                  (and (bound-and-true-p local-session-open-key)
                                       (stringp (car-safe tab-line-format)) (car tab-line-format))
                                  "Untitled")
                              (buffer-name)) buffer)
                choices))))
    (unless choices (user-error "No agent session is waiting for input"))
    (switch-to-buffer (if (cdr choices)
                          (cdr (assoc (completing-read "Needs you: " choices nil t) choices))
                        (cdar choices)))))

(defun local-agent-attention-event (event)
  (let* ((kind (map-elt event :event))
         (id (map-nested-elt event '(:data :request-id)))
         (key (cons (if (memq kind '(permission-request permission-response))
                        'permission 'question) id)))
    (pcase kind
      ((or 'permission-request 'elicitation-request)
       (unless (member key local-agent-attention-seen)
         (push key local-agent-attention-seen)
         (let ((title (format "%s needs %s" (local-agent-attention-label)
                              (if (eq kind 'permission-request) "approval" "an answer")))
               (hint "In Emacs, press C-c A ! to open the waiting session."))
           (message "%s. %s" title hint)
           (when (and (getenv "CMUX_WORKSPACE_ID") (getenv "CMUX_SURFACE_ID")
                      (executable-find "cmux"))
             (make-process
              :name "agent-session-attention" :buffer nil :noquery t
              :command (list "cmux" "notify" "--workspace" (getenv "CMUX_WORKSPACE_ID")
                             "--surface" (getenv "CMUX_SURFACE_ID")
                             "--title" title "--body" hint)
              :sentinel (lambda (proc _)
                          (when (and (memq (process-status proc) '(exit signal))
                                     (not (zerop (process-exit-status proc))))
                            (message "cmux notification failed. %s" hint))))))))
      ((or 'permission-response 'elicitation-response)
       (setq local-agent-attention-seen (delete key local-agent-attention-seen)))
      ('turn-complete (setq local-agent-attention-seen nil)))))

(defun local-agent-enable-attention ()
  (unless local-agent-attention-subscribed
    (dolist (kind '(permission-request elicitation-request permission-response
                    elicitation-response turn-complete))
      (agent-shell-subscribe-to :shell-buffer (current-buffer) :event kind
                                :on-event #'local-agent-attention-event))
    (setq local-agent-attention-subscribed t)))

(add-hook 'agent-shell-mode-hook #'local-agent-enable-attention)
(dolist (buffer (agent-shell-buffers))
  (with-current-buffer buffer (local-agent-enable-attention)))
(define-key local-agent-workspace-map (kbd "!") #'agent-sessions-needing-input)
(provide 'session-attention)
