;;; forge-cp-compose.el --- Magit-style Markdown compose buffer for forge-cp -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Reusable Magit-style Markdown compose minor mode (`*forge-cp-compose*')
;; shared by Inspector comments/reviews, in-place issue body editing,
;; Antigravity prompt editing, and global contextual issue capture.

;;; Code:

(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-pane)

;;;; External Declarations

(declare-function markdown-mode "markdown-mode" ())

;;;; Constants & Buffer-Local State

(defconst forge-cp-compose-buffer-name "*forge-cp-compose*"
  "Name of the Magit-style Markdown comment/review compose buffer.")

(defvar-local forge-cp-compose--submit-fn nil
  "Buffer-local `(fn body)' callback invoked on `C-c C-c'.")

(defvar-local forge-cp-compose--allow-empty nil
  "When non-nil, `C-c C-c' permits submitting an empty body.")

(defvar-local forge-cp-compose--return-buffer nil
  "Buffer to restore in the right pane after compose finishes or cancels.")

(defvar-local forge-cp-compose--return-wconf nil
  "Saved window configuration to restore after global compose finishes or cancels.")

;;;; Magit-Style Markdown Compose Mode

(defvar forge-cp-compose-minor-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'forge-cp-compose-submit)
    (define-key map (kbd "C-c C-k") #'forge-cp-compose-cancel)
    map)
  "Keymap for `forge-cp-compose-minor-mode'.")

(define-minor-mode forge-cp-compose-minor-mode
  "Magit-style compose minor mode (`C-c C-c' to submit, `C-c C-k' to cancel)."
  :lighter " Forge-Compose"
  :keymap forge-cp-compose-minor-mode-map)

(defun forge-cp-compose--restore-window (ret-buf &optional ret-wconf)
  "Kill compose buffer and restore RET-WCONF or RET-BUF if live."
  (let ((compose-buf (current-buffer))
        (win (selected-window)))
    (cond
     ((window-configuration-p ret-wconf)
      (when (buffer-live-p compose-buf)
        (kill-buffer compose-buf))
      (ignore-errors (set-window-configuration ret-wconf)))
     (t
      (when (and (window-live-p win)
                 (buffer-live-p ret-buf))
        (set-window-buffer win ret-buf))
      (when (buffer-live-p compose-buf)
        (kill-buffer compose-buf))))))

(defun forge-cp-compose-submit ()
  "Submit the current Markdown compose buffer to GitHub."
  (interactive)
  (let ((body (string-trim (buffer-string)))
        (submit-fn forge-cp-compose--submit-fn)
        (allow-empty forge-cp-compose--allow-empty)
        (ret-buf forge-cp-compose--return-buffer)
        (ret-wconf forge-cp-compose--return-wconf))
    (unless (functionp submit-fn)
      (user-error "No submit action associated with this compose buffer"))
    (when (and (not allow-empty) (string-empty-p body))
      (user-error "Comment body cannot be empty (press C-c C-k to cancel)"))
    (forge-cp-compose--restore-window ret-buf ret-wconf)
    (funcall submit-fn body)))

(defun forge-cp-compose-cancel ()
  "Abort the current compose buffer without posting to GitHub."
  (interactive)
  (let ((ret-buf forge-cp-compose--return-buffer)
        (ret-wconf forge-cp-compose--return-wconf))
    (forge-cp-compose--restore-window ret-buf ret-wconf)
    (message "Canceled")))

(defun forge-cp-compose-open (prompt allow-empty-p submit-fn
                                     &optional initial-text display-mode)
  "Open `*forge-cp-compose*' with header PROMPT.
When INITIAL-TEXT is a string, pre-populates the compose buffer with it.
When DISPLAY-MODE is `'global', pops up in a temporary bottom split and
restores the caller's exact window configuration on submit or cancel without
touching `*forge-control-plane*' panes or Doom workspaces.  Otherwise opens in
the control-plane right split."
  (let ((ret-buf (current-buffer))
        (ret-wconf (when (eq display-mode 'global)
                     (current-window-configuration)))
        (buf (get-buffer-create forge-cp-compose-buffer-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (when (stringp initial-text)
          (insert initial-text)
          (goto-char (point-min))))
      (if (require 'markdown-mode nil t)
          (markdown-mode)
        (text-mode))
      (forge-cp-compose-minor-mode 1)
      (setq-local forge-cp-compose--submit-fn submit-fn
                  forge-cp-compose--allow-empty allow-empty-p
                  forge-cp-compose--return-buffer ret-buf
                  forge-cp-compose--return-wconf ret-wconf
                  header-line-format
                  (format " %s — C-c C-c to post, C-c C-k to cancel" prompt)))
    (if (eq display-mode 'global)
        (let ((win (pop-to-buffer
                    buf
                    '((display-buffer-reuse-window
                       display-buffer-below-selected)
                      (window-height . 0.35)))))
          (when (window-live-p win)
            (set-window-point win (point-min))))
      (let ((win (forge-cp--display-in-right-pane buf)))
        (set-window-parameter win 'magit-dedicated nil)
        (when (window-live-p win)
          (set-window-point win (point-min)))))))

(defalias 'forge-cp-inspect--open-compose #'forge-cp-compose-open)

(provide 'forge-cp-compose)
;;; forge-cp-compose.el ends here
