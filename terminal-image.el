;;; terminal-image.el --- Paste a Mac clipboard image into agent-shell -*- lexical-binding: t; -*-

(require 'agent-shell)

(defconst local-agent-image-script
  "ObjC.import('AppKit');
function run(args) {
  const board = $.NSPasteboard.generalPasteboard;
  let data = board.dataForType($.NSPasteboardTypePNG);
  if (!data || !data.length) {
    const tiff = board.dataForType($.NSPasteboardTypeTIFF);
    if (!tiff || !tiff.length) throw Error('No clipboard image');
    const bitmap = $.NSBitmapImageRep.imageRepWithData(tiff);
    data = bitmap.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
  }
  if (!data.length || !data.writeToFileAtomically(args[0], true)) throw Error('Cannot save image');
}")

(defun session-paste-image ()
  "Insert the Mac clipboard image into the current agent prompt."
  (interactive)
  (unless (derived-mode-p 'agent-shell-mode 'agent-shell-viewport-edit-mode)
    (user-error "Open a live agent prompt first"))
  (let ((shell (if (derived-mode-p 'agent-shell-mode) (current-buffer)
                 (agent-shell-shell-buffer :viewport-buffer (current-buffer) :no-create t))))
    (with-current-buffer shell
      (when (or buffer-read-only (bound-and-true-p local-session-resume-failed))
        (user-error "This history is read-only; open a live agent prompt")))
    (let* ((dir (with-current-buffer shell (agent-shell--dot-subdir "screenshots")))
           (file (make-temp-file (expand-file-name "clipboard-" dir) nil ".png"))
           (inserted nil))
      (unwind-protect
          (progn
            (unless (equal 0 (call-process "/usr/bin/osascript" nil nil nil
                                           "-l" "JavaScript" "-e" local-agent-image-script file))
              (user-error "Could not paste an image. Copy the image itself and try again"))
            (agent-shell-insert :shell-buffer shell
                                :text (agent-shell--get-files-context :files (list file)))
            (setq inserted t))
        (unless inserted (delete-file file))))))

(define-key local-agent-workspace-map (kbd "p") #'session-paste-image)
(defconst local-agent-inline-image-regexp
  (rx (optional "!") "[@image](data:image/"
      (+ (any "A-Za-z0-9.+-")) ";base64," (+ (any "A-Za-z0-9+/=")) ")"))

(defun local-agent-cmux-p ()
  (and (getenv "CMUX_SURFACE_ID") (getenv "CMUX_WORKSPACE_ID")
       (executable-find "cmux")))

(defun local-agent-cmux-open (file)
  "Open local FILE in this cmux workspace."
  (unless (equal 0 (call-process "cmux" nil nil nil "open"
                                 "--workspace" (getenv "CMUX_WORKSPACE_ID")
                                 "--surface" (getenv "CMUX_SURFACE_ID")
                                 "--focus" "true"
                                 (expand-file-name file)))
    (user-error "cmux could not open the preview in this workspace")))

(defun local-agent-cmux-image-file-p (file)
  (member (downcase (or (file-name-extension file) ""))
          '("png" "jpg" "jpeg" "webp" "gif" "tiff" "tif" "bmp")))

(defun local-agent-cmux-preview-file (file)
  (if (local-agent-cmux-image-file-p file)
      (with-temp-buffer
        (set-buffer-multibyte nil)
        (insert-file-contents-literally file)
        (let* ((bytes (buffer-string))
               (type (image-type-from-data bytes)))
          (unless (memq type '(png jpeg webp gif tiff bmp))
            (user-error "Unsupported image data"))
          (local-agent-cmux-image bytes type)))
    (local-agent-cmux-open file)))

(defun local-agent-cmux-external-image (original file)
  ;; Binary Markdown links go through a separate external-open prompt.
  (if (and (local-agent-cmux-image-file-p file) (local-agent-cmux-p)
           (not (file-remote-p file)))
      (when (y-or-n-p "Preview this image in cmux? ")
        (local-agent-cmux-preview-file file))
    (funcall original file)))

(advice-add 'agent-shell-markdown--open-externally :around #'local-agent-cmux-external-image)

(defun local-agent-cmux-file-link (original &rest args)
  "Preview standalone HTML and image links, retaining Emacs source jumps."
  (let ((file (plist-get args :file)))
    (if (and file (not (plist-get args :line-start))
             (or (local-agent-cmux-image-file-p file)
                 (member (downcase (or (file-name-extension file) "")) '("html" "htm")))
             (local-agent-cmux-p) (not (file-remote-p file)) (file-regular-p file))
        (progn (local-agent-cmux-preview-file file) nil)
      (apply original args))))

(advice-add 'agent-shell-markdown-visit-file :around #'local-agent-cmux-file-link)

(defun local-agent-cmux-image (bytes type)
  (let* ((coding-system-for-write 'no-conversion)
         ;; cmux opens HTML in a browser split and raw image files as tabs.
         (file (make-temp-file
                "agent-preview-" nil ".html"
                (concat "<!doctype html><meta charset=utf-8><title>Image preview</title>"
                        "<style>html{color-scheme:light dark}body{margin:0}"
                        "img{display:block;max-width:100%;height:auto;margin:auto}</style>"
                        "<img alt='Image preview' src='data:image/" (symbol-name type)
                        ";base64," (base64-encode-string bytes t) "'>")))
         opened)
    (unwind-protect
        (progn (local-agent-cmux-open file)
               (setq opened t)
               (add-hook 'kill-emacs-hook
                         (lambda () (when (file-exists-p file) (delete-file file)))))
      (unless opened (delete-file file)))))

(defun local-agent-preview-image (&optional event)
  "Preview the pasted image at point or at mouse EVENT."
  (interactive (list (when (mouse-event-p last-input-event) last-input-event)))
  (when event (mouse-set-point event))
  (let* ((label (seq-find (lambda (o) (overlay-get o 'local-agent-image-label))
                          (overlays-at (point))))
         (bounds (and label (cons (overlay-start label) (overlay-end label)))))
    (unless bounds (user-error "Select a pasted image first"))
    (let* ((bytes (save-excursion
                    (goto-char (car bounds))
                    (search-forward ";base64," (cdr bounds))
                    (base64-decode-string
                     (buffer-substring-no-properties (point) (1- (cdr bounds))))))
           (type (image-type-from-data bytes)))
      (unless (memq type '(png jpeg gif webp tiff bmp))
        (user-error "Unrecognized or unsupported pasted image format"))
      (cond
       ((local-agent-cmux-p) (local-agent-cmux-image bytes type))
       ((and (display-images-p) (image-type-available-p type))
          (let ((buffer (get-buffer-create "*Pasted image preview*")))
            (with-current-buffer buffer
              (special-mode)
              (let ((inhibit-read-only t))
                (erase-buffer)
                (insert-image (create-image bytes type t))
                (goto-char (point-min))))
            (pop-to-buffer buffer)))
       (t
        ;; Quick Look needs a local file. Remove it when its window closes.
        (let ((file (make-temp-file "agent-image-" nil (concat "." (symbol-name type))))
              started)
          (unwind-protect
              (progn
                (let ((coding-system-for-write 'no-conversion))
                  (write-region bytes nil file nil 'silent))
                (make-process :name "agent-image-quick-look" :buffer nil :noquery t
                              :command (list "/usr/bin/qlmanage" "-p" file)
                              :sentinel (lambda (process _event)
                                          (when (memq (process-status process) '(exit signal))
                                            (when (file-exists-p file) (delete-file file))
                                            (unless (zerop (process-exit-status process))
                                              (message "Quick Look closed without a successful preview")))))
                (setq started t))
            (unless started (delete-file file)))))))))

(defvar local-agent-image-label-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'local-agent-preview-image)
    (define-key map [mouse-2] #'local-agent-preview-image)
    (define-key map [mouse-1] #'local-agent-preview-image)
    map))

(defun local-agent-refresh-image-labels (beg end &optional _old-size)
  "Cover inline image links on changed lines without editing the prompt."
  (save-excursion
    (save-match-data
      (goto-char end)
      (let ((limit (line-end-position)))
        (goto-char beg)
        (beginning-of-line)
        (dolist (overlay (overlays-in (point) limit))
          (when (overlay-get overlay 'local-agent-image-label)
            (delete-overlay overlay)))
        (while (re-search-forward local-agent-inline-image-regexp limit t)
          (let ((overlay (make-overlay (match-beginning 0) (match-end 0) nil t)))
            (overlay-put overlay 'local-agent-image-label t)
            (overlay-put overlay 'evaporate t)
            (overlay-put overlay 'keymap local-agent-image-label-map)
            (overlay-put overlay 'mouse-face 'highlight)
            (overlay-put overlay 'help-echo "Click or press Return to preview")
            (overlay-put overlay 'display
                         (propertize "[Pasted image]" 'face 'link
                                     'keymap local-agent-image-label-map
                                     'mouse-face 'highlight))))))))

(defun local-agent-enable-image-labels ()
  (add-hook 'after-change-functions #'local-agent-refresh-image-labels nil t)
  (save-restriction
    (widen)
    (local-agent-refresh-image-labels (point-min) (point-max))))

(dolist (hook '(agent-shell-mode-hook agent-shell-viewport-edit-mode-hook
                agent-shell-viewport-view-mode-hook))
  (add-hook hook #'local-agent-enable-image-labels))

;; Re-evaluating this file also fixes conversations already on screen.
(dolist (buffer (buffer-list))
  (with-current-buffer buffer
    (when (derived-mode-p 'agent-shell-mode 'agent-shell-viewport-edit-mode
                          'agent-shell-viewport-view-mode)
      (local-agent-enable-image-labels))))

(provide 'terminal-image)
