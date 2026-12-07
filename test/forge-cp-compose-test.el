;;; forge-cp-compose-test.el --- ERT tests for forge-cp-compose -*- lexical-binding: t; -*-

;;; Commentary:
;; Standalone unit tests for the reusable Magit-style `*forge-cp-compose*'
;; Markdown minor mode, window restoration, and backwards-compatibility alias.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-pane)
(require 'forge-cp-compose)

(ert-deftest forge-cp-test-compose-open-submit-and-cancel ()
  (let ((ret-buf (generate-new-buffer " *forge-cp-compose-ret*"))
        (submitted nil)
        (comp-buf nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer ret-buf)
          (cl-letf (((symbol-function 'forge-cp--display-in-right-pane)
                     (lambda (b) (switch-to-buffer b) (selected-window))))
            ;; 1. Opens with initial text, point-min, and minor mode enabled.
            (forge-cp-compose-open "Comment on #1" nil
                                   (lambda (b) (setq submitted b))
                                   "Initial body")
            (setq comp-buf (get-buffer forge-cp-compose-buffer-name))
            (should (buffer-live-p comp-buf))
            (with-current-buffer comp-buf
              (should forge-cp-compose-minor-mode)
              (should (equal (buffer-string) "Initial body"))
              (should (= (point) (point-min)))
              ;; Empty body rejected when allow-empty-p is nil.
              (erase-buffer)
              (insert "   \n")
              (should-error (forge-cp-compose-submit) :type 'user-error)
              ;; Non-empty body trims and restores return-buffer.
              (erase-buffer)
              (insert "  Looks good!  \n")
              (forge-cp-compose-submit))
            (should (equal submitted "Looks good!"))
            (should-not (buffer-live-p comp-buf))
            (should (eq (window-buffer (selected-window)) ret-buf))
            ;; 2. Backwards-compatible alias + allow-empty-p + cancel.
            (switch-to-buffer ret-buf)
            (setq submitted nil)
            (forge-cp-inspect--open-compose "Approve #2" t
                                            (lambda (b) (setq submitted b)))
            (setq comp-buf (get-buffer forge-cp-compose-buffer-name))
            (with-current-buffer comp-buf
              (forge-cp-compose-submit))
            (should (equal submitted ""))
            ;; 3. Cancel kills buffer without calling submit-fn.
            (switch-to-buffer ret-buf)
            (setq submitted 'untouched)
            (forge-cp-compose-open "Cancel test" nil
                                   (lambda (b) (setq submitted b)))
            (setq comp-buf (get-buffer forge-cp-compose-buffer-name))
            (with-current-buffer comp-buf
              (insert "draft")
              (forge-cp-compose-cancel))
            (should (eq submitted 'untouched))
            (should-not (buffer-live-p comp-buf))
            (should (eq (window-buffer (selected-window)) ret-buf))))
      (when (buffer-live-p ret-buf) (kill-buffer ret-buf))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb)))))

(ert-deftest forge-cp-test-compose-global-window-restoration ()
  (let ((src-buf (generate-new-buffer " *forge-cp-compose-src*"))
        (submitted nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer src-buf)
          (forge-cp-compose-open "Global capture" nil
                                 (lambda (b) (setq submitted b))
                                 "### Context\n" 'global)
          (let ((cb (get-buffer forge-cp-compose-buffer-name)))
            (should (buffer-live-p cb))
            (should (= (length (window-list nil 'no-minibuf)) 2))
            (with-current-buffer cb
              (goto-char (point-min))
              (insert "Bug summary\n\n")
              (forge-cp-compose-submit))
            (should-not (buffer-live-p cb))
            (should (eq (current-buffer) src-buf))
            (should (one-window-p t))
            (should (string-match-p "Bug summary" submitted))))
      (when (buffer-live-p src-buf) (kill-buffer src-buf))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb)))))

(ert-deftest forge-cp-test-compose-from-board-closes-pane ()
  "Right-pane compose opened from the board leaves a single board window.
Finishing must not restore the board into the right pane (duplicate board)."
  (let ((cp-buf (get-buffer-create forge-cp-buffer-name)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          (should (one-window-p t))
          (forge-cp-compose-open "Capture" t #'ignore "draft")
          (should (= 2 (length (window-list nil 'no-minibuf))))
          (let ((cb (get-buffer forge-cp-compose-buffer-name)))
            (should (buffer-live-p cb))
            (with-current-buffer cb
              (forge-cp-compose-submit)))
          (should-not (buffer-live-p (get-buffer forge-cp-compose-buffer-name)))
          (should (= 1 (length (window-list nil 'no-minibuf))))
          (should (eq (window-buffer (selected-window)) cp-buf)))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

(ert-deftest forge-cp-test-compose-from-inspector-restores-inspector ()
  "Right-pane compose opened from the Inspector restores the Inspector.
The board must not be duplicated and the Inspector must come back."
  (let ((cp-buf (get-buffer-create forge-cp-buffer-name))
        (insp-buf (generate-new-buffer " *forge-cp-inspector*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          ;; Simulate an already-open Inspector in the reusable right pane.
          (let ((rw (forge-cp--display-in-right-pane insp-buf)))
            (should (eq (window-buffer rw) insp-buf))
            ;; Compose is invoked while the Inspector is current.
            (with-current-buffer insp-buf
              (forge-cp-compose-open "Comment" t #'ignore "draft"))
            (let ((cb (get-buffer forge-cp-compose-buffer-name)))
              (should (buffer-live-p cb))
              (with-current-buffer cb
                (forge-cp-compose-submit)))
            (should (= 2 (length (window-list nil 'no-minibuf))))
            (should (eq (window-buffer rw) insp-buf))
            (should-not (eq (window-buffer rw) cp-buf))))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p insp-buf) (kill-buffer insp-buf)))))

(ert-deftest forge-cp-test-compose-from-board-restores-prior-pane-buffer ()
  "Compose from the board restores the right pane's prior buffer, not the board.
The old `ret-buf = (current-buffer)' implementation restored the board into
the right pane here (duplicate board windows).  After restoration, plain
`quit-window' must still delete the pane, i.e. `quit-restore' was refreshed."
  (let ((cp-buf (get-buffer-create forge-cp-buffer-name))
        (prior-buf (generate-new-buffer " *forge-cp-prior-view*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          ;; A prior (non-Inspector) view is already open in the right pane.
          (let ((rw (forge-cp--display-in-right-pane prior-buf)))
            (should (eq (window-buffer rw) prior-buf))
            ;; Invoke compose FROM THE BOARD while that view is showing.
            (select-window (get-buffer-window cp-buf))
            (switch-to-buffer cp-buf)
            (forge-cp-compose-open "Capture" t #'ignore "draft")
            (let ((cb (get-buffer forge-cp-compose-buffer-name)))
              (should (buffer-live-p cb))
              (with-current-buffer cb
                (forge-cp-compose-submit)))
            (should (= 2 (length (window-list nil 'no-minibuf))))
            (should (eq (window-buffer rw) prior-buf))
            (should-not (eq (window-buffer rw) cp-buf))
            ;; Plain `quit-window' on the restored pane closes it cleanly.
            (select-window rw)
            (quit-window)
            (should (= 1 (length (window-list nil 'no-minibuf))))
            (should (eq (window-buffer (selected-window)) cp-buf))))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p prior-buf) (kill-buffer prior-buf)))))

(provide 'forge-cp-compose-test)
;;; forge-cp-compose-test.el ends here
