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

(defvar-local forge-cp-compose--return-target nil
  "Buffer the right pane showed before compose took it over.
Restored into the pane on finish when `forge-cp-compose--close-pane' is nil.
Never set to `*forge-control-plane*', so the board is not duplicated.")

(defvar-local forge-cp-compose--close-pane nil
  "When non-nil, delete the right-pane window after compose finishes.
Set when compose created the pane or its prior buffer was the board, so
finishing leaves a single `*forge-control-plane*' window.")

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

(defun forge-cp-compose--restore-window (ret-buf &optional ret-wconf
                                                  close-pane return-target)
  "Kill compose buffer and restore the caller's layout.
RET-WCONF (global compose) restores an exact window configuration.  For a
right-pane compose, non-nil CLOSE-PANE (or a dead RETURN-TARGET) deletes the
right-pane window, leaving a single `*forge-control-plane*' window.  Otherwise
RETURN-TARGET is restored into the pane and a fresh `quit-restore' is set so
plain `quit-window' (e.g. Evil's `q' in a restored diff/Dired buffer) still
deletes the pane rather than restoring the board.  When the compose window is
not a forge-cp right pane (e.g. a caller that stubbed the display function),
fall back to restoring RET-BUF."
  (let ((compose-buf (current-buffer))
        (win (selected-window)))
    (cond
     ((window-configuration-p ret-wconf)
      (when (buffer-live-p compose-buf)
        (kill-buffer compose-buf))
      (ignore-errors (set-window-configuration ret-wconf)))
     ((and (window-live-p win)
           (window-parameter win 'forge-cp-right-pane))
      (if (or close-pane (not (buffer-live-p return-target)))
          (progn
            (when (and (window-live-p win)
                       (> (length (window-list nil 'no-minibuf)) 1))
              (delete-window win))
            (let ((board-win (get-buffer-window forge-cp-buffer-name)))
              (when (window-live-p board-win)
                (select-window board-win))))
        (set-window-buffer win return-target)
        ;; Refresh (do not clear) the pane state after restoring a different
        ;; buffer: clear prev/next buffers and re-arm `quit-restore' exactly
        ;; as `forge-cp--display-in-right-pane' does.  Clearing `quit-restore'
        ;; here would let `quit-window' restore the board into the pane again.
        (set-window-prev-buffers win nil)
        (set-window-next-buffers win nil)
        (set-window-parameter
         win 'quit-restore
         (list 'window 'window (get-buffer-window forge-cp-buffer-name)
               return-target))
        (set-window-parameter win 'magit-dedicated t))
      (when (buffer-live-p compose-buf)
        (kill-buffer compose-buf)))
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
        (ret-wconf forge-cp-compose--return-wconf)
        (close-pane forge-cp-compose--close-pane)
        (return-target forge-cp-compose--return-target))
    (unless (functionp submit-fn)
      (user-error "No submit action associated with this compose buffer"))
    (when (and (not allow-empty) (string-empty-p body))
      (user-error "Comment body cannot be empty (press C-c C-k to cancel)"))
    (forge-cp-compose--restore-window ret-buf ret-wconf close-pane return-target)
    (funcall submit-fn body)))

(defun forge-cp-compose-cancel ()
  "Abort the current compose buffer without posting to GitHub."
  (interactive)
  (let ((ret-buf forge-cp-compose--return-buffer)
        (ret-wconf forge-cp-compose--return-wconf)
        (close-pane forge-cp-compose--close-pane)
        (return-target forge-cp-compose--return-target))
    (forge-cp-compose--restore-window ret-buf ret-wconf close-pane return-target)
    (message "Canceled")))

(defun forge-cp-compose-open (prompt allow-empty-p submit-fn
                                     &optional initial-text display-mode)
  "Open `*forge-cp-compose*' with header PROMPT.
When INITIAL-TEXT is a string, pre-populates the compose buffer with it.
When DISPLAY-MODE is `'global', pops up in a temporary bottom split and
restores the caller's exact window configuration on submit or cancel without
touching `*forge-control-plane*' panes or Doom workspaces.  Otherwise opens in
the control-plane right split.

For right-pane compose, the return target is the buffer the right pane was
showing before compose took it over, never the board: if compose created the
pane (or that prior buffer was the board) the pane is closed on finish,
leaving a single board window; otherwise the prior buffer (e.g. the
Inspector) is restored into the pane."
  (let* ((global-p (eq display-mode 'global))
         (ret-buf (current-buffer))
         (ret-wconf (when global-p (current-window-configuration)))
         ;; Capture the right pane's prior buffer BEFORE compose displays in
         ;; it.  `forge-cp-ui--find-right-pane' never returns a board window.
         (prior-win (unless global-p (forge-cp-ui--find-right-pane)))
         (prior-buf (and prior-win (window-live-p prior-win)
                         (window-buffer prior-win)))
         (board-buf (get-buffer forge-cp-buffer-name))
         (compose-name forge-cp-compose-buffer-name)
         (return-target (and (buffer-live-p prior-buf)
                             (not (eq prior-buf board-buf))
                             (not (string= (buffer-name prior-buf)
                                           compose-name))
                             prior-buf))
         (close-pane-p (and (not global-p)
                            (or (null prior-win)
                                (null return-target))))
         (buf (get-buffer-create compose-name)))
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
                  forge-cp-compose--return-target return-target
                  forge-cp-compose--close-pane close-pane-p
                  header-line-format
                  (format " %s — C-c C-c to post, C-c C-k to cancel" prompt)))
    (if global-p
        (let ((win (pop-to-buffer
                    buf
                    '((display-buffer-reuse-window
                       display-buffer-below-selected)
                      (window-height . 0.35)))))
          (when (window-live-p win)
            (set-window-point win (point-min))))
      (let ((win (forge-cp--display-in-right-pane buf)))
        ;; Compose has its own C-c C-c / C-c C-k; do not hijack `q' here.
        (with-current-buffer buf
          (forge-cp-pane-quit-mode -1))
        (set-window-parameter win 'magit-dedicated nil)
        (when (window-live-p win)
          (set-window-point win (point-min)))))))

(defalias 'forge-cp-inspect--open-compose #'forge-cp-compose-open)

(provide 'forge-cp-compose)
;;; forge-cp-compose.el ends here
