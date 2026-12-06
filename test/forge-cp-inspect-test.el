;;; forge-cp-inspect-test.el --- ERT tests for forge-cp-inspect -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit and UI tests for Story/PR right-pane inspector rendering,
;; follow-cursor mode, Markdown compose, checklist toggling, and issue triage.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)

(ert-deftest forge-cp-test-inspector-story-and-pr-rendering ()
  (let* ((forge-cp-inspect--cache (make-hash-table :test 'equal))
         (forge-cp-inspect--in-flight (make-hash-table :test 'equal))
         (tkt (forge-cp-ticket-create
               :id "roaur/app#12" :short-id "app#12" :repo "roaur/app" :number 12
               :title "OAuth refresh" :board-status "In Progress"
               :body "- [x] Design\n- [ ] Ship" :labels '("auth")))
         (cr (forge-cp-cr-create
              :forge 'github :ticket-id "roaur/app#12" :repo "roaur/app" :number 48
              :title "Refresh guard" :status 'open :branch "gh-12/refresh"
              :base-branch "main" :ci-status 'pass))
         (th-open (forge-cp-review-thread-create
                   :id "PRRT_open" :path "src/auth.rs" :line 25 :is-resolved nil
                   :diff-hunk "@@ -20,2 +20,3 @@\n+retry()"
                   :comments (list (forge-cp-comment-create
                                    :id "C1" :author "alice" :body "Add jitter here"))))
         (th-done (forge-cp-review-thread-create
                   :id "PRRT_done" :path "src/old.rs" :line 5 :is-resolved t
                   :comments (list (forge-cp-comment-create
                                    :id "C2" :author "bob" :body "Fixed")))))
    (puthash (forge-cp-inspect--cr-cache-key cr)
             (list :ok t :body "Implements refresh guard"
                   :threads (list th-open th-done) :comments nil)
             forge-cp-inspect--cache)
    (with-temp-buffer
      (forge-cp-inspect-mode)
      (setq forge-cp-inspect--target-kind 'cr
            forge-cp-inspect--target cr
            forge-cp-inspect--parent-ticket tkt)
      (forge-cp-inspect--render-buffer (current-buffer))
      (let ((txt (buffer-string)))
        (should (string-match-p "Linked Story: app#12" txt))
        (should (string-match-p "Unresolved Review Threads (1)" txt))
        (should (string-match-p "src/auth.rs:25" txt))
        (should (string-match-p "Add jitter here" txt))
        (should (string-match-p "Resolved Review Threads (1)" txt))))))

(ert-deftest forge-cp-test-inspector-follow-guard-and-compose ()
  ;; Compose submit invokes callback with trimmed body and closes compose buffer.
  (let ((submitted nil)
        (insp-buf (generate-new-buffer " *forge-cp-insp-ret*"))
        (comp-buf (get-buffer-create forge-cp-compose-buffer-name)))
    (unwind-protect
        (save-window-excursion
          (switch-to-buffer comp-buf)
          (text-mode)
          (forge-cp-compose-minor-mode 1)
          (insert "  @alice good catch!  \n")
          (setq-local forge-cp-compose--submit-fn (lambda (b) (setq submitted b))
                      forge-cp-compose--allow-empty nil
                      forge-cp-compose--return-buffer insp-buf)
          (forge-cp-compose-submit)
          (should (equal submitted "@alice good catch!"))
          (should-not (buffer-live-p comp-buf))
          (should (eq (window-buffer (selected-window)) insp-buf)))
      (when (buffer-live-p insp-buf) (kill-buffer insp-buf))
      (when (buffer-live-p comp-buf) (kill-buffer comp-buf))))
  ;; Follow-cursor guard: does NOT clobber a right pane displaying a non-inspector buffer.
  (let ((forge-cp-inspect-follow-mode-enabled t)
        (forge-cp-inspect--last-follow-ident nil)
        (cp-buf (get-buffer-create forge-cp-buffer-name))
        (term-buf (generate-new-buffer " *mock-ghostel*"))
        (insp-buf (get-buffer-create forge-cp-inspect-buffer-name)))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          (forge-control-plane-mode)
          (let ((right-win (split-window-right)))
            (set-window-parameter right-win 'forge-cp-right-pane t)
            (set-window-buffer right-win term-buf)
            (forge-cp-inspect--maybe-follow-cursor)
            (should (eq (window-buffer right-win) term-buf))
            (should (null forge-cp-inspect--follow-timer))))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p term-buf) (kill-buffer term-buf))
      (when (buffer-live-p insp-buf) (kill-buffer insp-buf)))))

(ert-deftest forge-cp-test-inspector-checklist-toggle-and-issue-triage ()
  ;; Label diff helper
  (should (equal (forge-cp-inspect-compute-label-diff
                  '("bug" "backend" "old")
                  '("backend" " enhancement " "bug" "enhancement"))
                 '(:add-labels ("enhancement") :remove-labels ("old"))))
  ;; Compose pre-populates initial-text for in-place issue body editing.
  (let ((comp-buf nil))
    (unwind-protect
        (save-window-excursion
          (cl-letf (((symbol-function 'forge-cp--display-in-right-pane)
                     (lambda (b) (switch-to-buffer b) (selected-window))))
            (forge-cp-inspect--open-compose "Edit Issue body" t #'ignore "## Existing\n- [ ] Item")
            (setq comp-buf (get-buffer forge-cp-compose-buffer-name))
            (should (buffer-live-p comp-buf))
            (with-current-buffer comp-buf
              (should (equal (buffer-string) "## Existing\n- [ ] Item"))
              (should (= (point) (point-min))))))
      (when (buffer-live-p comp-buf) (kill-buffer comp-buf))))
  ;; Interactive checklist properties & toggling in *forge-cp-inspect*
  (let* ((forge-cp-inspect--cache (make-hash-table :test 'equal))
         (forge-cp-inspect--in-flight (make-hash-table :test 'equal))
         (forge-cp-inspect--issue-edit-in-flight (make-hash-table :test 'equal))
         (forge-cp-ui-update-ticket-fn nil)
         (forge-cp-ui-refresh-fn nil)
         (body "Plan\n- [x] Done step\n```md\n- [ ] Fenced\n```\n- [ ] Next step")
         (tkt (forge-cp-ticket-create
               :id "roaur/forge-cp#1" :short-id "forge-cp#1"
               :repo "roaur/forge-cp" :number 1
               :title "Phase 1a" :board-status "In Progress" :state "OPEN"
               :body body :labels '("enhancement")
               :checklist-done 1 :checklist-total 2))
         (edited-calls nil)
         (should-succeed t)
         (forge-cp-inspect-edit-issue-fn
          (lambda (repo num changes cb)
            (push (list repo num changes) edited-calls)
            (if should-succeed
                (funcall cb t nil)
              (funcall cb nil "network error")))))
    (puthash (forge-cp-inspect--ticket-cache-key tkt)
             (list :ok t :title "Phase 1a" :body body :state "OPEN"
                   :labels '("enhancement")
                   :comments (list (forge-cp-comment-create
                                    :id "IC_1" :author "alice"
                                    :body "- [ ] Comment task")))
             forge-cp-inspect--cache)
    (with-temp-buffer
      (forge-cp-inspect-mode)
      (setq forge-cp-inspect--target-kind 'ticket
            forge-cp-inspect--target tkt)
      (forge-cp-inspect--render-buffer (current-buffer))
      ;; Fenced line and comment checkbox must NOT have interactive checklist index.
      (goto-char (point-min))
      (search-forward "Fenced")
      (should (null (forge-cp-inspect--checklist-at-point)))
      (goto-char (point-min))
      (search-forward "Comment task")
      (should (null (forge-cp-inspect--checklist-at-point)))
      ;; Real task #1 ("Next step") has index 1 and toggles cleanly.
      (goto-char (point-min))
      (search-forward "Next step")
      (should (equal (cdr (forge-cp-inspect--checklist-at-point)) 1))
      (forge-cp-inspect-toggle-checkbox)
      (should (= (length edited-calls) 1))
      (should (string-match-p "- \\[x\\] Next step"
                              (plist-get (nth 2 (car edited-calls)) :body)))
      (should (string-match-p "☑ 2/2 tasks" (buffer-string)))
      ;; Failed edit rolls back optimistic update.
      (setq should-succeed nil)
      (goto-char (point-min))
      (search-forward "Next step")
      (forge-cp-inspect-toggle-checkbox)
      (should (string-match-p "☑ 2/2 tasks" (buffer-string))))))

(provide 'forge-cp-inspect-test)
;;; forge-cp-inspect-test.el ends here
