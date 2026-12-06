;;; forge-cp-ui-test.el --- ERT tests for forge-cp-ui -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit and rendering tests for `forge-cp-ui': magit-section rendering,
;; fold/cursor preservation, KPI computation & pure ticket filtering,
;; Tier-2 lazy cache, repo faces, next-action priority, and Antigravity badges.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-github)
(require 'forge-cp-ui)

(defun forge-cp-ui-test--init-board-buffer ()
  "Initialize a temporary `magit-section-mode' buffer with default UI grouping."
  (magit-section-mode)
  (setq-local forge-cp-ui--group-by forge-cp-default-grouping))

(ert-deftest forge-cp-test-ui-fold-and-cursor-preservation ()
  (let* ((chk (forge-cp-check-create :name "unit-tests" :status 'pass :url "https://ci/1"))
         (cr1 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                  :repo "roaur/app" :number 101 :title "First PR"
                                  :status 'open :branch "gh-12/first"
                                  :ci-status 'pass :checks (list chk)))
         (cr2 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                  :repo "roaur/app" :number 102 :title "Second PR"
                                  :status 'draft :branch "gh-12/second"
                                  :ci-status 'running :checks nil))
         (t1 (forge-cp-ticket-create :id "roaur/app#12" :short-id "app#12"
                                     :repo "roaur/app" :number 12
                                     :title "Power curve" :board-status "In Progress"
                                     :crs (list cr1 cr2)))
         (t2 (forge-cp-ticket-create :id "roaur/app#13" :short-id "app#13"
                                     :repo "roaur/app" :number 13
                                     :title "Todo story" :board-status "Todo"
                                     :crs nil))
         (meta (list :project-title "Roadmap" :last-sync "08:00:00")))
    (let ((forge-cp-default-grouping 'story))
      (with-temp-buffer
        (forge-cp-ui-test--init-board-buffer)
        (forge-cp-ui-render (list t1 t2) meta nil)
        ;; Verify ticket #12 starts expanded and Todo #13 starts folded.
        (let* ((sec-t1 (cl-find-if (lambda (s) (object-of-class-p s 'forge-cp-ticket-section))
                                   (oref magit-root-section children)))
               (sec-t2 (nth 1 (oref magit-root-section children)))
               (sec-cr1 (nth 0 (oref sec-t1 children)))
               (sec-cr2 (nth 1 (oref sec-t1 children))))
          (should (null (oref sec-t1 hidden)))
          (should (oref sec-t2 hidden))
          ;; Folded sections must actually carry `invisible' overlays on their bodies.
          (should (invisible-p (oref sec-t2 content)))
          (should (invisible-p (oref sec-cr1 content)))
          (should (invisible-p (oref sec-cr2 content)))
          (should-not (invisible-p (oref sec-t1 content)))
          ;; Expand cr1 and t2, leave cr2 folded, move point to cr2.
          (magit-section-show sec-cr1)
          (should (null (oref sec-cr1 hidden)))
          (should-not (invisible-p (oref sec-cr1 content)))
          (magit-section-show sec-t2)
          (should (null (oref sec-t2 hidden)))
          (should-not (invisible-p (oref sec-t2 content)))
          (goto-char (oref sec-cr2 start))
          (let ((ident-before (magit-section-ident (magit-current-section))))
            ;; Re-render with updated title on cr1 (new struct instances, same identity).
            (let* ((cr1-new (copy-forge-cp-cr cr1))
                   (t1-new (copy-forge-cp-ticket t1)))
              (setf (forge-cp-cr-title cr1-new) "First PR (updated)")
              (setf (forge-cp-ticket-crs t1-new) (list cr1-new cr2))
              (forge-cp-ui-render (list t1-new (copy-forge-cp-ticket t2)) meta nil))
            ;; Verify cursor stayed on cr2 and fold states (including overlays!) survived refresh.
            (should (equal (magit-section-ident (magit-current-section)) ident-before))
            (let* ((new-t1 (nth 0 (oref magit-root-section children)))
                   (new-t2 (nth 1 (oref magit-root-section children)))
                   (new-cr1 (nth 0 (oref new-t1 children)))
                   (new-cr2 (nth 1 (oref new-t1 children))))
              (should (null (oref new-cr1 hidden)))
              (should-not (invisible-p (oref new-cr1 content)))
              (should (oref new-cr2 hidden))
              (should (invisible-p (oref new-cr2 content)))
              (should (null (oref new-t2 hidden)))
              (should-not (invisible-p (oref new-t2 content)))
              ;; Now fold t1 and re-render: t1 must stay visually folded after refresh.
              (magit-section-hide new-t1)
              (should (invisible-p (oref new-t1 content)))
              (forge-cp-ui-render (list (copy-forge-cp-ticket t1) (copy-forge-cp-ticket t2)) meta nil)
              (let ((after-t1 (nth 0 (oref magit-root-section children))))
                (should (oref after-t1 hidden))
                (should (invisible-p (oref after-t1 content)))))))))))

(ert-deftest forge-cp-test-non-selected-window-point-and-right-pane ()
  (let* ((cr1 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                  :repo "roaur/app" :number 101 :title "PR 1"
                                  :status 'open :branch "gh-12/one" :ci-status 'pass))
         (cr2 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                  :repo "roaur/app" :number 102 :title "PR 2"
                                  :status 'draft :branch "gh-12/two" :ci-status 'none))
         (t1 (forge-cp-ticket-create :id "roaur/app#12" :short-id "app#12"
                                     :repo "roaur/app" :number 12
                                     :title "Story" :board-status "In Progress"
                                     :crs (list cr1 cr2)))
         (cp-buf (get-buffer-create forge-cp-buffer-name))
         (other-buf (generate-new-buffer " *forge-cp-test-other*")))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer cp-buf)
          (forge-cp-ui-test--init-board-buffer)
          (forge-cp-ui-render (list t1) (list :project-title "Test") nil)
          ;; Sticky right-pane tag on the control-plane window must be ignored.
          (set-window-parameter (selected-window) 'forge-cp-right-pane t)
          (should (null (forge-cp-ui--find-right-pane)))
          (set-window-parameter (selected-window) 'forge-cp-right-pane nil)
          ;; Move point to CR 2 (inside Repo -> Issue -> CR), then open another window.
          (let* ((cp-win (selected-window))
                 (sec-repo (car (oref magit-root-section children)))
                 (sec-t1 (car (oref sec-repo children)))
                 (sec-cr2 (nth 1 (oref sec-t1 children)))
                 (ident-before (magit-section-ident sec-cr2)))
            (set-window-point cp-win (oref sec-cr2 start))
            (let ((right-win (split-window-below)))
              (set-window-buffer right-win other-buf)
              (select-window right-win)
              ;; Re-render cp-buf while right-win is selected (simulates 60s background poll).
              (with-current-buffer cp-buf
                (forge-cp-ui-render (list t1) (list :project-title "Test" :last-sync "09:00:00") nil))
              ;; Verify cp-win's window-point stayed on CR 2 instead of jumping to line 1.
              (with-current-buffer cp-buf
                (should (equal (magit-section-ident (magit-section-at (window-point cp-win)))
                               ident-before))))))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))
      (when (buffer-live-p other-buf) (kill-buffer other-buf)))))

(ert-deftest forge-cp-test-actions-url-and-review-threads ()
  ;; Actions URL parsing (job URL, run-only URL, non-Actions URL)
  (should (equal (forge-cp-github-parse-actions-url
                  "https://github.com/roaur/ha-collector/actions/runs/123456/job/789012")
                 '(:repo "roaur/ha-collector" :run-id "123456" :job-id "789012")))
  (should (equal (forge-cp-github-parse-actions-url
                  "https://github.com/roaur/ha-collector/actions/runs/123456")
                 '(:repo "roaur/ha-collector" :run-id "123456" :job-id nil)))
  (should (null (forge-cp-github-parse-actions-url "https://example.com/ci/1")))
  ;; GraphQL reviewThreads unresolved count parsing + badge rendering
  (let* ((json
          "{
            \"data\": {
              \"viewer\": { \"login\": \"roaur\", \"projectsV2\": { \"nodes\": [] } },
              \"recentPRs\": {
                \"nodes\": [
                  {
                    \"number\": 77,
                    \"title\": \"PR with comments\",
                    \"url\": \"https://github.com/roaur/app/pull/77\",
                    \"body\": \"\",
                    \"state\": \"OPEN\",
                    \"isDraft\": false,
                    \"mergeable\": \"MERGEABLE\",
                    \"reviewDecision\": \"REVIEW_REQUIRED\",
                    \"headRefName\": \"gh-7/fix\",
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                    \"reviewThreads\": {
                      \"nodes\": [
                        { \"isResolved\": false },
                        { \"isResolved\": true },
                        { \"isResolved\": false }
                      ]
                    },
                    \"commits\": { \"nodes\": [] },
                    \"closingIssuesReferences\": { \"nodes\": [] }
                  }
                ]
              }
            }
          }")
         (res (forge-cp-github-parse-response json))
         (cr (car (plist-get res :prs))))
    (should (= (forge-cp-cr-unresolved-comments cr) 2))
    (should (string-match-p "💬2" (forge-cp-ui--format-review-conflict cr)))))

(ert-deftest forge-cp-test-ui-agy-badge-formatting ()
  (should (equal (forge-cp-ui--format-agy-badge '(:status running)) "[agy:run]"))
  (should (equal (forge-cp-ui--format-agy-badge '(:status waiting)) "[agy:wait!]"))
  (should (equal (forge-cp-ui--format-agy-badge '(:status error)) "[agy:err!]")))

(ert-deftest forge-cp-test-tier2-lazy-cache-and-expandable-sections ()
  (let* ((forge-cp-ui--detail-cache (make-hash-table :test 'equal))
         (forge-cp-ui--detail-in-flight (make-hash-table :test 'equal))
         (cr1 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#1"
                                  :repo "roaur/app" :number 10 :title "Feature"
                                  :status 'open :branch "gh-1/feat"
                                  :updated-at "2026-12-02T10:00:00Z"))
         (cr2 (copy-forge-cp-cr cr1))
         (tkt (forge-cp-ticket-create :id "roaur/app#1" :short-id "app#1"
                                      :repo "roaur/app" :number 1 :title "Story"
                                      :board-status "In Progress" :crs (list cr1)))
         (fc (forge-cp-file-change-create :path "src/lib.rs" :status 'modified
                                          :additions 14 :deletions 2))
         (cm (forge-cp-commit-create :sha "deadbeef" :short-sha "deadbee"
                                     :subject "Add lib" :author "roaur")))
    ;; Cache key changes when updatedAt changes.
    (setf (forge-cp-cr-updated-at cr2) "2026-12-02T11:00:00Z")
    (should-not (equal (forge-cp-ui--cr-cache-key cr1)
                       (forge-cp-ui--cr-cache-key cr2)))
    ;; Populate cache and verify Files and Commits sections render under CR.
    (puthash (forge-cp-ui--cr-cache-key cr1)
             (list :files (list fc) :commits (list cm))
             forge-cp-ui--detail-cache)
    (with-temp-buffer
      (forge-cp-ui-test--init-board-buffer)
      (forge-cp-ui-render (list tkt) (list :project-title "Test") nil)
      (let ((txt (buffer-string)))
        (should (string-match-p "Files (1)" txt))
        (should (string-match-p "src/lib.rs" txt))
        (should (string-match-p "Commits (1)" txt))
        (should (string-match-p "deadbee" txt))))))

(ert-deftest forge-cp-test-repo-face-deterministic-and-override ()
  (let ((forge-cp-repo-face-alist nil))
    (let ((f1 (forge-cp-ui-repo-face "roaur/forge-cp"))
          (f2 (forge-cp-ui-repo-face "forge-cp"))
          (f3 (forge-cp-ui-repo-face "roaur/forge-cp")))
      (should (eq f1 f2))
      (should (eq f1 f3))
      (should (cl-find f1 forge-cp-ui--repo-palette)))
    (should (eq (forge-cp-ui-repo-face nil) 'forge-cp-ticket-id))
    (should (eq (forge-cp-ui-repo-face "UNLINKED") 'forge-cp-ticket-id)))
  ;; Custom override supports both full owner/repo and short repo name.
  (let ((forge-cp-repo-face-alist '(("roaur/homelab-infra" . forge-cp-repo-5)
                                    ("forge-cp" . forge-cp-repo-0))))
    (should (eq (forge-cp-ui-repo-face "roaur/homelab-infra") 'forge-cp-repo-5))
    (should (eq (forge-cp-ui-repo-face "roaur/forge-cp") 'forge-cp-repo-0))))

(ert-deftest forge-cp-test-cr-next-action-priority ()
  (let* ((now (float (truncate (float-time))))
         (wt-agy-wait (forge-cp-worktree-create
                       :repo "roaur/app" :repo-root "/tmp/app"
                       :branch "gh-1/a" :path "/tmp/wt/agy-wait"))
         (wt-agy-run (forge-cp-worktree-create
                      :repo "roaur/app" :repo-root "/tmp/app"
                      :branch "gh-1/r" :path "/tmp/wt/agy-run"))
         (wt-ahead (forge-cp-worktree-create
                    :repo "roaur/app" :repo-root "/tmp/app"
                    :branch "gh-1/ahead" :path "/tmp/wt/ahead"
                    :dirty nil :ahead 2 :behind 0))
         (wt-dirty (forge-cp-worktree-create
                    :repo "roaur/app" :repo-root "/tmp/app"
                    :branch "gh-1/dirty" :path "/tmp/wt/dirty"
                    :dirty t :ahead 0 :behind 0))
         (forge-cp-ui--agy-acked (make-hash-table :test 'equal))
         (forge-cp-ui--agy-states
          (list (cons (forge-cp-ui--normalize-path-key "/tmp/wt/agy-wait")
                      (list :status 'waiting :conversation-id "c1" :updated-at now))
                (cons (forge-cp-ui--normalize-path-key "/tmp/wt/agy-run")
                      (list :status 'running :conversation-id "c2" :updated-at now))))
         (cr-agy-wait (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 1
                                          :status 'open :ci-status 'fail :worktree wt-agy-wait))
         (cr-ci-fail  (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 2
                                          :status 'open :ci-status 'fail :mergeable 'conflicting))
         (cr-conflict (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 3
                                          :status 'open :ci-status 'pass :mergeable 'conflicting))
         (cr-changes  (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 4
                                          :status 'open :ci-status 'pass :review-state "CHANGES_REQUESTED"))
         (cr-unres    (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 5
                                          :status 'open :ci-status 'pass :unresolved-comments 3))
         (cr-agy-run  (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 6
                                          :status 'not-opened :worktree wt-agy-run))
         (cr-ready    (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 7
                                          :status 'open :ci-status 'pass :mergeable 'mergeable
                                          :review-state "APPROVED"))
         (cr-ci-run   (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 8
                                          :status 'open :ci-status 'running))
         (cr-review   (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 9
                                          :status 'open :ci-status 'pass :review-state "REVIEW_REQUIRED"))
         (cr-open-pr  (forge-cp-cr-create :forge 'github :repo "roaur/app" :status 'not-opened
                                          :branch "gh-1/ahead" :worktree wt-ahead))
         (cr-dirty    (forge-cp-cr-create :forge 'github :repo "roaur/app" :status 'not-opened
                                          :branch "gh-1/dirty" :worktree wt-dirty))
         (cr-draft    (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 10
                                          :status 'draft :ci-status 'none))
         (cr-merged   (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 11
                                          :status 'merged :ci-status 'fail))
         (cr-closed   (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 12
                                          :status 'closed :ci-status 'fail)))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-agy-wait) :label) "! AGY WAIT"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-ci-fail)  :label) "✗ FIX CI"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-conflict) :label) "⚠ CONFLICT"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-changes)  :label) "✎ CHANGES"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-unres)    :label) "⚠ 3 UNRES"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-agy-run)  :label) "● AGY RUN"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-ready)    :label) "✓ MERGE"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-ci-run)   :label) "● CI RUN"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-review)   :label) "◌ REVIEW"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-open-pr)  :label) "↑ OPEN PR"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-dirty)    :label) "✎ DIRTY"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-draft)    :label) "◐ DRAFT"))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-merged)   :label) "✓ MERGED"))
    (should (eq (plist-get (forge-cp-ui--cr-next-action cr-merged) :terminal) t))
    (should (equal (plist-get (forge-cp-ui--cr-next-action cr-closed)   :label) "✕ CLOSED"))
    (should (eq (plist-get (forge-cp-ui--cr-next-action cr-closed) :terminal) t))
    ;; Fixed display-width action pill is always 10 columns.
    (should (= (string-width (forge-cp-ui--format-action-pill cr-ci-fail)) 10))
    (should (= (string-width (forge-cp-ui--format-action-pill cr-ready)) 10))))

(ert-deftest forge-cp-test-ui-hidden-ghostel-suppresses-badges ()
  "Hidden (pane-closed) shell/agent buffers drop `[term]'/`[agent:...]' tags.
A pure re-render cannot do this: the process stays alive while hidden, so
`forge-cp-ui-find-ghostel-buffer' still finds it.  The hide path marks the
buffer hidden and the badge helper skips it."
  (let* ((shell-buf (generate-new-buffer " *probe-shell*"))
         (agent-buf (generate-new-buffer " *probe-agent*"))
         (wt (forge-cp-worktree-create :repo "roaur/app" :branch "gh-1/x"
                                       :path "/tmp/wt/app"))
         (cr (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#1"
                                 :repo "roaur/app" :number 1 :title "PR"
                                 :status 'open :worktree wt)))
    (unwind-protect
        (cl-letf (((symbol-function 'forge-cp-ui-find-ghostel-buffer)
                   (lambda (_path _repo role)
                     (pcase role
                       ('shell shell-buf)
                       ('agent agent-buf)))))
          ;; Visible shell/agent -> both badges present.
          (let ((tags (forge-cp-ui--format-worktree-tags cr)))
            (should (string-match-p "\\[term\\]" tags))
            (should (string-match-p "\\[agent:" tags)))
          ;; Hide both -> badges disappear.
          (with-current-buffer shell-buf
            (setq-local forge-cp-ghostel-hidden t))
          (with-current-buffer agent-buf
            (setq-local forge-cp-ghostel-hidden t))
          (let ((tags (forge-cp-ui--format-worktree-tags cr)))
            (should-not (string-match-p "\\[term\\]" tags))
            (should-not (string-match-p "\\[agent:" tags)))
          ;; Show again -> badges return.
          (with-current-buffer shell-buf
            (setq-local forge-cp-ghostel-hidden nil))
          (with-current-buffer agent-buf
            (setq-local forge-cp-ghostel-hidden nil))
          (let ((tags (forge-cp-ui--format-worktree-tags cr)))
            (should (string-match-p "\\[term\\]" tags))
            (should (string-match-p "\\[agent:" tags))))
      (when (buffer-live-p shell-buf) (kill-buffer shell-buf))
      (when (buffer-live-p agent-buf) (kill-buffer agent-buf)))))

(provide 'forge-cp-ui-test)
;;; forge-cp-ui-test.el ends here
