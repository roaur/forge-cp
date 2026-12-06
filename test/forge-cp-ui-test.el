;;; forge-cp-ui-test.el --- ERT tests for forge-cp-ui -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit and UI tests for magit-section rendering, fold/cursor preservation,
;; KPI pills & composable filters, Evil navigation, Project v2 triage,
;; Antigravity hook states, and dedicated workspace lifecycle.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-github)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-agy)
(require 'forge-cp)

(defvar persp-mode)
(defvar +workspace--last)
(defvar +workspaces-main)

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
        (forge-control-plane-mode)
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
          (forge-control-plane-mode)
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

(ert-deftest forge-cp-test-attention-jump ()
  (let* ((cr-ok (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#1"
                                    :repo "roaur/app" :number 10 :title "Clean PR"
                                    :status 'open :branch "gh-1/ok" :ci-status 'pass))
         (cr-fail (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#2"
                                      :repo "roaur/app" :number 11 :title "Failing PR"
                                      :status 'open :branch "gh-2/fail" :ci-status 'fail))
         (t1 (forge-cp-ticket-create :id "roaur/app#1" :short-id "app#1"
                                     :repo "roaur/app" :number 1 :title "Clean"
                                     :board-status "In Progress" :crs (list cr-ok)))
         (t2 (forge-cp-ticket-create :id "roaur/app#2" :short-id "app#2"
                                     :repo "roaur/app" :number 2 :title "Needs attn"
                                     :board-status "Todo" :crs (list cr-fail))))
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render (list t1 t2) (list :project-title "Test") nil)
      (goto-char (point-min))
      (forge-cp-ui-next-attention)
      (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-2/fail")))))

(ert-deftest forge-cp-test-antigravity-hook-states-and-ack ()
  (let* ((tmp-dir (make-temp-file "forge-cp-agy-test-" t))
         (now (float (truncate (float-time))))
         (forge-cp-ui--agy-acked (make-hash-table :test 'equal))
         (forge-cp-ui--agy-states nil))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "conv-1.json" tmp-dir)
            (insert (format "{\"conversationId\":\"conv-1\",\"workspaces\":[\"/mnt/c/users/roman/git/worktrees/ha-collector/gh-1-fix\"],\"status\":\"running\",\"updatedAt\":%.2f}" now)))
          (with-temp-file (expand-file-name "conv-2.json" tmp-dir)
            (insert (format "{\"conversationId\":\"conv-2\",\"workspaces\":[\"/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix\"],\"status\":\"waiting\",\"updatedAt\":%.2f}" now)))
          (let ((states (forge-cp-ui-read-antigravity-states tmp-dir now)))
            (setq forge-cp-ui--agy-states states)
            ;; Case-insensitive matching under /mnt/c/
            (let ((s1 (forge-cp-ui-antigravity-status-for-path
                       "/mnt/c/Users/roman/git/worktrees/ha-collector/gh-1-fix"))
                  (s2 (forge-cp-ui-antigravity-status-for-path
                       "/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix")))
              (should (eq (plist-get s1 :status) 'running))
              (should (equal (forge-cp-ui--format-agy-badge s1) "[agy:run]"))
              (should (eq (plist-get s2 :status) 'waiting))
              (should (equal (forge-cp-ui--format-agy-badge s2) "[agy:wait!]"))
              ;; Acking clears waiting until a newer updatedAt arrives
              (puthash "conv-2" now forge-cp-ui--agy-acked)
              (should (null (forge-cp-ui-antigravity-status-for-path
                             "/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix"))))))
      (delete-directory tmp-dir t))))

(ert-deftest forge-cp-test-diffstat-rollup-and-kpi-filters ()
  (let* ((wt-dirty (forge-cp-worktree-create
                    :repo "roaur/app" :repo-root "/tmp/app" :branch "gh-12/refresh"
                    :path "/tmp/wt/refresh" :dirty t :ahead 1 :behind 0
                    :additions 190 :deletions 24 :changed-files 4 :updated-at 1000.0))
         (cr-fail (forge-cp-cr-create
                   :forge 'github :ticket-id "roaur/app#12" :repo "roaur/app" :number 48
                   :title "Refresh loop" :status 'open :branch "gh-12/refresh"
                   :ci-status 'fail :mergeable 'mergeable :unresolved-comments 2
                   :additions 50 :deletions 10 :changed-files 2
                   :worktree wt-dirty))
         (cr-ready (forge-cp-cr-create
                    :forge 'github :ticket-id "roaur/app#12" :repo "roaur/app" :number 49
                    :title "Ready PR" :status 'open :branch "gh-12/ready"
                    :ci-status 'pass :mergeable 'mergeable :review-state "APPROVED"
                    :additions 40 :deletions 5 :changed-files 2))
         (cr-merged (forge-cp-cr-create
                     :forge 'github :ticket-id "roaur/app#12" :repo "roaur/app" :number 47
                     :title "Prep" :status 'merged :branch "gh-12/prep"
                     :ci-status 'pass :additions 100 :deletions 20 :changed-files 3))
         (tkt (forge-cp-ticket-create
               :id "roaur/app#12" :short-id "app#12" :repo "roaur/app" :number 12
               :title "OAuth refresh" :board-status "In Progress"
               :checklist-done 3 :checklist-total 5
               :crs (list cr-fail cr-ready cr-merged))))
    ;; Dirty local worktree diffstat takes precedence over stale GitHub PR counts.
    (should (equal (forge-cp-cr-effective-diffstat cr-fail)
                   '(:additions 190 :deletions 24 :changed-files 4)))
    ;; Diffbar renders non-zero both sides.
    (should (equal (substring-no-properties (forge-cp-ui--format-diffbar 190 24 5))
                   "++++-"))
    (should (equal (substring-no-properties (forge-cp-ui--format-diffbar 0 0 5))
                   "·····"))
    ;; Story rollup sums stages and diffstat.
    (let ((rollup (forge-cp-ticket-rollup tkt)))
      (should (= (plist-get rollup :open) 1))
      (should (= (plist-get rollup :review) 1))
      (should (= (plist-get rollup :merged) 1))
      (should (= (plist-get rollup :total) 3))
      (should (= (plist-get rollup :additions) 330))
      (should (= (plist-get rollup :deletions) 49)))
    ;; KPIs and filter slices
    (let ((kpis (forge-cp-ui--compute-kpis (list tkt))))
      (should (= (plist-get kpis :attention) 1))
      (should (= (plist-get kpis :ci-fail) 1))
      (should (= (plist-get kpis :ready) 1))
      (should (= (plist-get kpis :active) 1)))
    (let ((only-ready (forge-cp-ui-filter-tickets (list tkt) 'ready))
          (only-ci (forge-cp-ui-filter-tickets (list tkt) 'ci-fail)))
      (should (= (length (forge-cp-ticket-crs (car only-ready))) 1))
      (should (= (forge-cp-cr-number (car (forge-cp-ticket-crs (car only-ready)))) 49))
      (should (= (forge-cp-cr-number (car (forge-cp-ticket-crs (car only-ci)))) 48)))
    ;; Header KPI strip & rollup render cleanly in default Repo view and Story view.
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render (list tkt) (list :project-title "Test") nil)
      (let ((txt (buffer-string)))
        (should (string-match-p "⚠ 1 attn" txt))
        (should (string-match-p "✓ 1 ready" txt))
        (should (string-match-p "☑ 3/5" txt)))
      (forge-cp-ui-toggle-grouping)
      (should (string-match-p "Pipeline:" (buffer-string))))))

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
      (forge-control-plane-mode)
      (forge-cp-ui-render (list tkt) (list :project-title "Test") nil)
      (let ((txt (buffer-string)))
        (should (string-match-p "Files (1)" txt))
        (should (string-match-p "src/lib.rs" txt))
        (should (string-match-p "Commits (1)" txt))
        (should (string-match-p "deadbee" txt))))))

(ert-deftest forge-cp-test-project-v2-status-transitions-and-add-item ()
  (let* ((events nil)
         (forge-cp-ui-project-meta-fn
          (lambda () (list :project-id "PVT_1"
                           :status-field-id "PVTSSF_1"
                           :status-options '(("Todo" . "opt_todo")
                                             ("In Progress" . "opt_ip")
                                             ("Done" . "opt_done")))))
         (forge-cp-ui-update-ticket-fn nil)
         (forge-cp-ui-refresh-fn nil)
         (forge-cp-ui-fetch-issue-node-id-fn
          (lambda (repo num cb)
            (push (list :resolve-node repo num) events)
            (funcall cb t "I_resolved")))
         (forge-cp-ui-add-project-item-fn
          (lambda (pid cid cb)
            (push (list :add-item pid cid) events)
            (funcall cb (list :ok t :item-id "PVTI_new" :error nil :scope-error-p nil))))
         (forge-cp-ui-update-project-status-fn
          (lambda (pid iid fid oid cb)
            (push (list :update-status pid iid fid oid) events)
            (funcall cb (list :ok t :error nil :scope-error-p nil)))))
    ;; 1. On-board ticket updates directly without adding.
    (let ((on-board (forge-cp-ticket-create :id "roaur/app#1" :short-id "app#1"
                                            :repo "roaur/app" :number 1
                                            :board-status "Todo"
                                            :project-item-id "PVTI_existing"
                                            :node-id "I_1")))
      (forge-cp-ui-transition-ticket-status on-board "In Progress")
      (should (equal (nreverse events)
                     '((:update-status "PVT_1" "PVTI_existing" "PVTSSF_1" "opt_ip")))))
    ;; 2. Off-board ticket without node-id resolves node-id -> adds item -> sets status.
    (setq events nil)
    (let ((off-board (forge-cp-ticket-create :id "roaur/app#2" :short-id "app#2"
                                             :repo "roaur/app" :number 2
                                             :board-status "Active"
                                             :project-item-id nil
                                             :node-id nil)))
      (forge-cp-ui-transition-ticket-status off-board "Done")
      (should (equal (nreverse events)
                     '((:resolve-node "roaur/app" 2)
                       (:add-item "PVT_1" "I_resolved")
                       (:update-status "PVT_1" "PVTI_new" "PVTSSF_1" "opt_done")))))))

(ert-deftest forge-cp-test-resolve-default-new-issue-status ()
  "Default status resolution prefers Backlog, Todo, Ready, or configured override."
  (let ((kanban '(("Backlog" . "opt-1")
                  ("Ready" . "opt-2")
                  ("In progress" . "opt-3")
                  ("Done" . "opt-4")))
        (todo-board '(("Todo" . "opt-t")
                      ("In Progress" . "opt-ip")
                      ("Done" . "opt-d")))
        (custom-board '(("Done" . "opt-done")
                        ("Triage" . "opt-triage"))))
    (let ((forge-cp-default-new-issue-status nil))
      (should (equal (forge-cp-ui-resolve-default-new-issue-status kanban) "Backlog"))
      (should (equal (forge-cp-ui-resolve-default-new-issue-status todo-board) "Todo"))
      (should (equal (forge-cp-ui-resolve-default-new-issue-status custom-board) "Triage"))
      (should-not (forge-cp-ui-resolve-default-new-issue-status nil)))
    (let ((forge-cp-default-new-issue-status "Ready"))
      (should (equal (forge-cp-ui-resolve-default-new-issue-status kanban) "Ready")))))

(ert-deftest forge-cp-test-auto-add-ticket-to-project ()
  "Auto-add delegates to `forge-cp-ui-transition-ticket-status' with Backlog."
  (let* ((tkt (forge-cp-ticket-create
               :id "roaur/forge-cp#99"
               :short-id "#99"
               :repo "roaur/forge-cp"
               :number 99
               :title "New issue"))
         (captured nil)
         (meta (list :project-id "PVT_2"
                     :status-field-id "PVTSSF_1"
                     :status-options '(("Backlog" . "opt-b")
                                       ("Ready" . "opt-r")
                                       ("Done" . "opt-d"))))
         (forge-cp-ui-project-meta-fn (lambda () meta))
         (forge-cp-auto-add-created-issues t)
         (forge-cp-default-new-issue-status nil))
    (cl-letf (((symbol-function 'forge-cp-ui-transition-ticket-status)
               (lambda (ticket status quiet-p &optional on-done)
                 (setq captured (list ticket status quiet-p))
                 (when (functionp on-done) (funcall on-done t nil))
                 t)))
      (should (forge-cp-ui-auto-add-ticket-to-project tkt))
      (should (equal (nth 1 captured) "Backlog"))
      (should (eq (nth 2 captured) t)))
    ;; Disabled via defcustom: graceful no-op and calls on-done with (nil nil).
    (let ((forge-cp-auto-add-created-issues nil)
          (cb-res :unset))
      (should-not (forge-cp-ui-auto-add-ticket-to-project
                   tkt (lambda (ok err) (setq cb-res (list ok err)))))
      (should (equal cb-res '(nil nil))))))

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

(ert-deftest forge-cp-test-repo-summary-strip-and-composable-filters ()
  (let* ((cr-ha (forge-cp-cr-create :forge 'github :ticket-id "roaur/ha-collector#1"
                                    :repo "roaur/ha-collector" :number 10
                                    :title "Fix default URL" :status 'open
                                    :branch "gh-1/fix" :ci-status 'fail))
         (cr-infra (forge-cp-cr-create :forge 'github :ticket-id "roaur/ha-collector#1"
                                       :repo "roaur/homelab-infra" :number 20
                                       :title "Provision collector" :status 'open
                                       :branch "ha-collector-1/podman" :ci-status 'pass
                                       :mergeable 'mergeable :review-state "APPROVED"))
         (t1 (forge-cp-ticket-create :id "roaur/ha-collector#1" :short-id "ha-collector#1"
                                     :repo "roaur/ha-collector" :number 1
                                     :title "Collector default" :board-status "In Progress"
                                     :crs (list cr-ha cr-infra)))
         (t2 (forge-cp-ticket-create :id "roaur/wordstream#2" :short-id "wordstream#2"
                                     :repo "roaur/wordstream" :number 2
                                     :title "Planned story" :board-status "In Progress"
                                     :crs nil))
         (summaries (forge-cp-ui--compute-repo-summaries (list t1 t2))))
    ;; Attention repo sorts first, followed by active ready repo, then planned-only repo.
    (should (equal (mapcar (lambda (s) (plist-get s :short)) summaries)
                   '("ha-collector" "homelab-infra" "wordstream")))
    (should (= (plist-get (nth 0 summaries) :attn) 1))
    (should (= (plist-get (nth 1 summaries) :ready) 1))
    ;; Composable filtering: repo-only keeps CR-less stories in that repo too.
    (let ((only-ws (forge-cp-ui-filter-tickets (list t1 t2) nil "roaur/wordstream"))
          (only-infra (forge-cp-ui-filter-tickets (list t1 t2) nil "roaur/homelab-infra"))
          (infra-ready (forge-cp-ui-filter-tickets (list t1 t2) 'ready "roaur/homelab-infra"))
          (infra-fail (forge-cp-ui-filter-tickets (list t1 t2) 'ci-fail "roaur/homelab-infra")))
      (should (equal (mapcar #'forge-cp-ticket-id only-ws) '("roaur/wordstream#2")))
      (should (= (length (forge-cp-ticket-crs (car only-infra))) 1))
      (should (equal (forge-cp-cr-repo (car (forge-cp-ticket-crs (car only-infra))))
                     "roaur/homelab-infra"))
      (should (= (length infra-ready) 1))
      (should (null infra-fail)))
    ;; Rendered Repos strip carries interactive `forge-cp-repo-filter' properties.
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render (list t1 t2) (list :project-title "Board") nil)
      (let ((txt (buffer-string)))
        (should (string-match-p "Repos: " txt))
        (should (string-match-p "ha-collector ⚠1" txt))
        (should (string-match-p "homelab-infra ✓1" txt)))
      ;; Toggle repo filter on, then clear all via `forge-cp-ui-toggle-kpi-slice 'all'.
      (forge-cp-ui-toggle-repo-filter "roaur/homelab-infra")
      (should (equal forge-cp-ui--repo-filter "roaur/homelab-infra"))
      (should (string-match-p "Filter: homelab-infra" (buffer-string)))
      (forge-cp-ui-toggle-kpi-slice 'all)
      (should (null forge-cp-ui--repo-filter))
      (should (null forge-cp-ui--active-filter)))))

(ert-deftest forge-cp-test-story-card-and-repo-grouping-toggle ()
  (let* ((cr-ha (forge-cp-cr-create :forge 'github :ticket-id "roaur/ha-collector#1"
                                    :repo "roaur/ha-collector" :number 10
                                    :title "Fix default URL" :status 'open
                                    :branch "gh-1/fix" :ci-status 'fail))
         (cr-infra (forge-cp-cr-create :forge 'github :ticket-id "roaur/ha-collector#1"
                                       :repo "roaur/homelab-infra" :number 20
                                       :title "Provision collector" :status 'merged
                                       :branch "ha-collector-1/podman" :ci-status 'pass))
         (cr-unlinked (forge-cp-cr-create :forge 'github :ticket-id "UNLINKED"
                                          :repo "roaur/wordstream" :number 99
                                          :title "Ad-hoc patch" :status 'open
                                          :branch "hotfix/patch" :ci-status 'pass))
         (t1 (forge-cp-ticket-create :id "roaur/ha-collector#1" :short-id "ha-collector#1"
                                     :repo "roaur/ha-collector" :number 1
                                     :title "Collector default" :board-status "In Progress"
                                     :crs (list cr-ha cr-infra)))
         (t2 (forge-cp-ticket-create :id "roaur/wordstream#2" :short-id "wordstream#2"
                                     :repo "roaur/wordstream" :number 2
                                     :title "Planned story" :board-status "Todo"
                                     :crs nil))
         (t-unlinked (forge-cp-ticket-create :id "UNLINKED" :short-id "UNLINKED"
                                             :repo nil :number nil
                                             :title "Unlinked Pull Requests & Branches"
                                             :board-status "Active"
                                             :crs (list cr-unlinked)))
         (meta (list :project-title "Board" :last-sync "10:00:00")))
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render (list t1 t2 t-unlinked) meta nil)
      ;; Keybindings: `s' is set-status, `S' is toggle-grouping, `R' is filter-repo.
      (should (eq (lookup-key forge-control-plane-mode-map (kbd "s"))
                  #'forge-cp-ui-set-status))
      (should (eq (lookup-key forge-control-plane-mode-map (kbd "S"))
                  #'forge-cp-ui-toggle-grouping))
      (should (eq (lookup-key forge-control-plane-mode-map (kbd "R"))
                  #'forge-cp-ui-filter-repo))
      ;; Default view is 3-level By Repo (Issue Home Repo -> Issue -> Worktrees/PRs).
      (should (eq (forge-cp-ui--current-grouping) 'repo))
      (let* ((txt (buffer-string))
             (repo-secs (oref magit-root-section children))
             (first-repo (nth 0 repo-secs))
             (second-repo (nth 1 repo-secs))
             (accent-face (get-text-property (oref first-repo start) 'font-lock-face))
             (nl-face (get-text-property (1- (oref first-repo content)) 'font-lock-face)))
        (should (string-match-p "Group: Repo" txt))
        ;; Only 2 top-level repos (`ha-collector` and `wordstream`); `homelab-infra`
        ;; companion CR stays nested under `ha-collector#1` without duplicating the issue!
        (should (= (length repo-secs) 2))
        (should (object-of-class-p first-repo 'forge-cp-repo-section))
        (should (equal (plist-get (oref first-repo value) :repo) "roaur/ha-collector"))
        (should (equal (plist-get (oref second-repo value) :repo) "roaur/wordstream"))
        ;; Repo header banner composes repo face + `forge-cp-story-header' without shadowing `face'.
        (should (null (get-text-property (oref first-repo start) 'face)))
        (should (equal accent-face (list (forge-cp-ui-repo-face "roaur/ha-collector")
                                         'forge-cp-story-header)))
        (should (eq nl-face 'forge-cp-story-header))
        ;; Pressing `o' on repo header resolves GitHub repo URL.
        (goto-char (oref first-repo start))
        (should (equal (forge-cp-ui--url-at-point) "https://github.com/roaur/ha-collector"))
        ;; Level 2 inside `ha-collector' is `forge-cp-ticket-section' (#1),
        ;; Level 3 inside #1 are BOTH CRs (`ha-collector' + `homelab-infra').
        (let* ((tkt-sec (car (oref first-repo children)))
               (cr-secs (oref tkt-sec children))
               (cr1-sec (nth 0 cr-secs))
               (cr2-sec (nth 1 cr-secs)))
          (should (object-of-class-p tkt-sec 'forge-cp-ticket-section))
          (should (= (length cr-secs) 2))
          (should (object-of-class-p cr1-sec 'forge-cp-cr-section))
          (should (equal (forge-cp-cr-repo (oref cr2-sec value)) "roaur/homelab-infra"))
          ;; Point on a CR inside 3-level Repo view resolves its parent Story!
          (goto-char (oref cr1-sec start))
          (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point))
                         "roaur/ha-collector#1"))
          ;; Unlinked CR in `wordstream' buckets under `wordstream' -> [Unlinked] after real issues.
          (let ((ws-tkts (oref second-repo children)))
            (should (= (length ws-tkts) 2))
            (should (equal (forge-cp-ticket-id (oref (nth 0 ws-tkts) value))
                           "roaur/wordstream#2"))
            (should (string-prefix-p "UNLINKED:" (forge-cp-ticket-id (oref (nth 1 ws-tkts) value)))))
          ;; Fold BOTH repo and issue, then verify `!' unfolds full ancestor chain to CR!
          (magit-section-hide tkt-sec)
          (magit-section-hide first-repo)
          (should (oref first-repo hidden))
          (should (oref tkt-sec hidden))
          (goto-char (point-min))
          (forge-cp-ui-next-attention)
          (should-not (oref first-repo hidden))
          (should-not (oref tkt-sec hidden))
          (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/fix")))
        ;; 3-level fold state & cursor identity survive re-render.
        (magit-section-hide second-repo)
        (goto-char (oref first-repo start))
        (let ((ident-before (magit-section-ident (magit-current-section))))
          (forge-cp-ui-render (list t1 t2 t-unlinked) meta nil)
          (should (equal (magit-section-ident (magit-current-section)) ident-before))
          (should (oref (nth 1 (oref magit-root-section children)) hidden))))
      ;; Toggle (`S') to flat Story grouping and verify concise non-zero Pipeline + Repos sub-line.
      (forge-cp-ui-toggle-grouping)
      (should (eq (forge-cp-ui--current-grouping) 'story))
      (let ((txt (buffer-string)))
        (should (string-match-p "Group: Story" txt))
        (should (string-match-p "Repos: ha-collector, homelab-infra" txt))
        (should (string-match-p "Pipeline: 1 Open → 1 Merged" txt))
        (should-not (string-match-p "0 Draft" txt))
        (should (string-match-p "✗ FIX CI" txt))
        (should (string-match-p "✓ MERGED" txt))
        (should (object-of-class-p (car (oref magit-root-section children))
                                   'forge-cp-ticket-section)))
      ;; Toggle (`S') back to default Repo grouping.
      (forge-cp-ui-toggle-grouping)
      (should (eq (forge-cp-ui--current-grouping) 'repo))
      (should (object-of-class-p (car (oref magit-root-section children))
                                 'forge-cp-repo-section)))))

(ert-deftest forge-cp-test-evil-navigation-polish ()
  "Navigation commands `gj'/`gk', `]'/`[', `K', and `gd' work cleanly."
  (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
         (wt-dir (make-temp-file "forge-cp-nav-wt-" t))
         (dired-target nil))
    (unwind-protect
        (let* ((wt (forge-cp-worktree-create
                    :repo "roaur/app" :repo-root "/tmp/app"
                    :branch "gh-1/one" :path wt-dir))
               (cr1 (forge-cp-cr-create
                     :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app"
                     :number 1 :title "Fail 1" :status 'open
                     :branch "gh-1/one" :ci-status 'fail :worktree wt))
               (cr2 (forge-cp-cr-create
                     :forge 'github :ticket-id "roaur/app#2" :repo "roaur/app"
                     :number 2 :title "Clean 2" :status 'open
                     :branch "gh-2/two" :ci-status 'pass))
               (cr3 (forge-cp-cr-create
                     :forge 'github :ticket-id "roaur/app#3" :repo "roaur/app"
                     :number 3 :title "Conflict 3" :status 'open
                     :branch "gh-3/three" :mergeable 'conflicting))
               (t1 (forge-cp-ticket-create
                    :id "roaur/app#1" :short-id "app#1" :repo "roaur/app"
                    :number 1 :title "Story One" :board-status "In Progress" :crs (list cr1)))
               (t2 (forge-cp-ticket-create
                    :id "roaur/app#2" :short-id "app#2" :repo "roaur/app"
                    :number 2 :title "Story Two" :board-status "In Progress" :crs (list cr2)))
               (t3 (forge-cp-ticket-create
                    :id "roaur/app#3" :short-id "app#3" :repo "roaur/app"
                    :number 3 :title "Story Three" :board-status "In Progress" :crs (list cr3))))
          (with-current-buffer cp-buf
            (forge-control-plane-mode)
            (setq forge-cp-ui--group-by 'story)
            (forge-cp-ui-render (list t1 t2 t3) (list :project-title "P"))
            (goto-char (point-min))
            ;; gj / gk navigate strictly between Stories
            (forge-cp-ui-next-story)
            (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#1"))
            (forge-cp-ui-next-story)
            (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#2"))
            (forge-cp-ui-next-story)
            (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#3"))
            (forge-cp-ui-prev-story)
            (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#2"))
            (forge-cp-ui-prev-story)
            (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#1"))
            ;; ]! / [! cycle forward/backward through attention CRs with wrap-around
            (goto-char (point-min))
            (forge-cp-ui-next-attention-item)
            (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/one"))
            (forge-cp-ui-next-attention-item)
            (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-3/three"))
            (forge-cp-ui-next-attention-item)
            (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/one"))
            (forge-cp-ui-prev-attention-item)
            (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-3/three"))
            (forge-cp-ui-prev-attention-item)
            (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/one"))
            ;; gd on CR with worktree opens worktree directory in right pane
            (cl-letf (((symbol-function 'dired-noselect)
                       (lambda (dir)
                         (setq dired-target dir)
                         (get-buffer-create "*forge-cp-test-dired*")))
                      ((symbol-function 'forge-cp--display-in-right-pane)
                       (lambda (_buf) (selected-window))))
              (forge-cp-ui-goto-definition)
              (should (equal (directory-file-name dired-target)
                             (directory-file-name (expand-file-name wt-dir)))))
            ;; Keymap bindings for K, ]!, [!, *, u, U, W (preserving ]/[ prefix maps)
            (should (eq (lookup-key forge-control-plane-mode-map (kbd "K")) #'forge-cp-ui-inspect))
            (should (keymapp (lookup-key forge-control-plane-mode-map (kbd "]"))))
            (should (keymapp (lookup-key forge-control-plane-mode-map (kbd "["))))
            (should (eq (lookup-key forge-control-plane-mode-map (kbd "]!")) #'forge-cp-ui-next-attention-item))
            (should (eq (lookup-key forge-control-plane-mode-map (kbd "[!")) #'forge-cp-ui-prev-attention-item))
            (should (eq (lookup-key forge-control-plane-mode-map (kbd "W")) #'forge-cp-ui-open-worktree-workspace))))
      (when (get-buffer "*forge-cp-test-dired*")
        (kill-buffer "*forge-cp-test-dired*"))
      (delete-directory wt-dir t)
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

(ert-deftest forge-cp-test-compact-header-and-hidden-keys ()
  "Headers hide `Keys:` clutter and zero-count pills while surfacing `[?] help'."
  (let* ((cr-plain (forge-cp-cr-create
                    :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app" :number 10
                    :title "Plain open PR" :status 'open :branch "gh-1/plain"
                    :ci-status 'pass))
         (tkt (forge-cp-ticket-create
               :id "roaur/app#1" :short-id "app#1" :repo "roaur/app" :number 1
               :title "Clean header test" :board-status "In Progress"
               :body "- [ ] Check item"
               :crs (list cr-plain))))
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render (list tkt) (list :project-title "Board" :last-sync "12:00:00") nil)
      (let ((txt (buffer-string)))
        ;; No Keys: clutter, no zero-count attn/CI/ready/active/todo pills, no Filter: All
        (should-not (string-match-p "^ Keys:" txt))
        (should-not (string-match-p "\\[⚠ 0 attn\\]" txt))
        (should-not (string-match-p "\\[✗ 0 CI\\]" txt))
        (should-not (string-match-p "\\[✓ 0 ready\\]" txt))
        (should-not (string-match-p "\\[● 0 active\\]" txt))
        (should-not (string-match-p "\\[☐ 0 todo\\]" txt))
        (should-not (string-match-p "Filter: All" txt))
        (should (string-match-p "\\[\\?\\] help" txt)))
      ;; Activating a zero-count slice keeps its pill + Filter: ... [×] visible
      (forge-cp-ui-filter-toggle-ci-fail)
      (let ((txt (buffer-string)))
        (should (string-match-p "\\[✗ 0 CI\\]" txt))
        (should (string-match-p "Filter: CI Fail \\[×\\]" txt))
        (should (string-match-p "Press `0', `\\\\', or `/' to clear" txt))))
    ;; Inspector Ticket & CR views also hide Keys: and expose [?] help
    (let ((insp-buf (get-buffer-create forge-cp-inspect-buffer-name)))
      (unwind-protect
          (progn
            (with-current-buffer insp-buf
              (forge-cp-inspect-mode)
              (let ((inhibit-read-only t))
                (erase-buffer)
                (forge-cp-inspect--render-ticket tkt (list :ok t :body "- [ ] Check item" :comments nil) nil))
              (should-not (string-match-p "^ Keys:" (buffer-string)))
              (should (string-match-p "\\[\\?\\] help" (buffer-string)))
              (let ((inhibit-read-only t))
                (erase-buffer)
                (forge-cp-inspect--render-cr cr-plain tkt (list :ok t :body "PR body" :comments nil) nil))
              (should-not (string-match-p "^ Keys:" (buffer-string)))
              (should (string-match-p "\\[\\?\\] help" (buffer-string)))))
        (when (buffer-live-p insp-buf)
          (kill-buffer insp-buf))))))

(ert-deftest forge-cp-test-composable-filters-and-help-transients ()
  "Composable KPI slices, shortcuts, and `?`/`/` transients work cleanly."
  (let* ((wt-a (forge-cp-worktree-create
                :repo "roaur/app" :repo-root "/tmp/app" :branch "gh-1/oauth-fix"
                :path "/tmp/wt/oauth-fix"))
         (wt-b (forge-cp-worktree-create
                :repo "roaur/app" :repo-root "/tmp/app" :branch "gh-2/metrics"
                :path "/tmp/wt/metrics"))
         (cr-fail-local (forge-cp-cr-create
                         :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app" :number 11
                         :title "OAuth token fix" :status 'open :branch "gh-1/oauth-fix"
                         :ci-status 'fail :worktree wt-a))
         (cr-fail-remote (forge-cp-cr-create
                          :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app" :number 12
                          :title "Remote failing PR" :status 'open :branch "gh-1/remote"
                          :ci-status 'fail))
         (cr-ready-local (forge-cp-cr-create
                          :forge 'github :ticket-id "roaur/other#2" :repo "roaur/other" :number 21
                          :title "Metrics ready" :status 'open :branch "gh-2/metrics"
                          :ci-status 'pass :mergeable 'mergeable :review-state "APPROVED"
                          :worktree wt-b))
         (t1 (forge-cp-ticket-create
              :id "roaur/app#1" :short-id "app#1" :repo "roaur/app" :number 1
              :title "Auth overhaul" :board-status "In Progress"
              :crs (list cr-fail-local cr-fail-remote)))
         (t2 (forge-cp-ticket-create
              :id "roaur/other#2" :short-id "other#2" :repo "roaur/other" :number 2
              :title "Observability" :board-status "In Progress"
              :crs (list cr-ready-local)))
         (t3 (forge-cp-ticket-create
              :id "roaur/app#3" :short-id "app#3" :repo "roaur/app" :number 3
              :title "Backlog cleanup" :board-status "Todo"
              :crs nil))
         (all (list t1 t2 t3)))
    ;; 1. Pure multi-slice composition: ci-fail AND active
    (let ((fail-active (forge-cp-ui-filter-tickets all '(ci-fail active))))
      (should (equal (mapcar #'forge-cp-ticket-id fail-active) '("roaur/app#1")))
      (should (equal (mapcar #'forge-cp-cr-number (forge-cp-ticket-crs (car fail-active)))
                     '(11))))
    ;; 2. Interactive shortcuts & keybindings in `*forge-control-plane*'
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "1"))
                #'forge-cp-ui-filter-toggle-attention))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "2"))
                #'forge-cp-ui-filter-toggle-ci-fail))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "3"))
                #'forge-cp-ui-filter-toggle-ready))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "4"))
                #'forge-cp-ui-filter-toggle-active))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "5"))
                #'forge-cp-ui-filter-toggle-todo))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "0"))
                #'forge-cp-ui-clear-filters))
    (should (eq (lookup-key forge-control-plane-mode-map (kbd "\\"))
                #'forge-cp-ui-clear-filters))
    (with-temp-buffer
      (forge-control-plane-mode)
      (forge-cp-ui-render all (list :project-title "Board") nil)
      (forge-cp-ui-filter-toggle-ci-fail)
      (forge-cp-ui-filter-toggle-active)
      (should (equal (forge-cp-ui--effective-filters) '(ci-fail active)))
      (should (string-match-p "Filter: CI Fail · Active \\[×\\]" (buffer-string)))
      (forge-cp-ui-toggle-repo-filter "roaur/app")
      (should (string-match-p "Filter: CI Fail · Active · app \\[×\\]" (buffer-string)))
      (forge-cp-ui-clear-filters)
      (should (null (forge-cp-ui--effective-filters)))
      (should (null forge-cp-ui--repo-filter))
      (should-not (string-match-p "Filter:" (buffer-string))))
    ;; 3. Inspector `?` binding and Transient layout specs exist cleanly
    (should (eq (lookup-key forge-cp-inspect-mode-map (kbd "?"))
                #'forge-cp-inspect-dispatch))
    (should (get 'forge-cp-dispatch 'transient--layout))
    (should (get 'forge-cp-filter-menu 'transient--layout))
    (should (get 'forge-cp-inspect-dispatch 'transient--layout))))

(ert-deftest forge-cp-test-open-dedicated-workspace ()
  (let ((events nil)
        (persp-mode t)
        (forge-cp-workspace-name "forge-cp"))
    (cl-letf (((symbol-function '+workspace-switch)
               (lambda (name &optional auto-create)
                 (push (list :switch name auto-create) events)))
              ((symbol-function '+workspace/display)
               (lambda () (push (list :display) events)))
              ((symbol-function 'persp-add-buffer)
               (lambda (buf &rest _)
                 (push (list :add-buf (buffer-name buf)) events)))
              ((symbol-function 'forge-cp--ensure-triggers) #'ignore)
              ((symbol-function 'forge-cp-ui-read-antigravity-states) (lambda () nil))
              ((symbol-function 'forge-cp--build-and-render) #'ignore)
              ((symbol-function 'forge-cp-refresh) #'ignore))
      (let ((buf (forge-control-plane)))
        (unwind-protect
            (let ((ordered (nreverse events)))
              (should (equal (nth 0 ordered) '(:switch "forge-cp" t)))
              (should (equal (nth 1 ordered) (list :add-buf forge-cp-buffer-name)))
              (should (equal (nth 2 ordered) '(:display))))
          (when (buffer-live-p buf)
            (kill-buffer buf))))))
  ;; Disabled when forge-cp-workspace-name is nil
  (let ((switched nil)
        (persp-mode t)
        (forge-cp-workspace-name nil))
    (cl-letf (((symbol-function '+workspace-switch)
               (lambda (&rest _) (setq switched t))))
      (should-not (forge-cp--ensure-workspace))
      (should-not switched)))
  ;; Disabled when persp-mode is nil
  (let ((switched nil)
        (persp-mode nil)
        (forge-cp-workspace-name "forge-cp"))
    (cl-letf (((symbol-function '+workspace-switch)
               (lambda (&rest _) (setq switched t))))
      (should-not (forge-cp--ensure-workspace))
      (should-not switched))))

(ert-deftest forge-cp-test-quit-dedicated-workspace ()
  ;; 1. Returns to +workspace--last when it exists
  (let ((switched-to nil)
        (displayed nil)
        (quit-called nil)
        (persp-mode t)
        (forge-cp-workspace-name "forge-cp")
        (+workspace--last "dev")
        (+workspaces-main "main"))
    (cl-letf (((symbol-function '+workspace-current-name) (lambda () "forge-cp"))
              ((symbol-function '+workspace-exists-p) (lambda (n) (equal n "dev")))
              ((symbol-function '+workspace-list-names) (lambda () '("main" "dev" "forge-cp")))
              ((symbol-function '+workspace-switch)
               (lambda (name &optional auto-create)
                 (setq switched-to (list name auto-create))))
              ((symbol-function '+workspace/display) (lambda () (setq displayed t)))
              ((symbol-function 'quit-window) (lambda (&rest _) (setq quit-called t))))
      (forge-cp-ui-quit)
      (should (equal switched-to '("dev" t)))
      (should displayed)
      (should-not quit-called)))
  ;; 2. Falls back to another existing workspace if +workspace--last does not exist
  (let ((switched-to nil)
        (persp-mode t)
        (forge-cp-workspace-name "forge-cp")
        (+workspace--last "gone")
        (+workspaces-main "main"))
    (cl-letf (((symbol-function '+workspace-current-name) (lambda () "forge-cp"))
              ((symbol-function '+workspace-exists-p) (lambda (_) nil))
              ((symbol-function '+workspace-list-names) (lambda () '("forge-cp" "other")))
              ((symbol-function '+workspace-switch)
               (lambda (name &optional auto-create)
                 (setq switched-to (list name auto-create))))
              ((symbol-function '+workspace/display) #'ignore))
      (forge-cp-ui-quit)
      (should (equal switched-to '("other" t)))))
  ;; 3. Creates +workspaces-main (Doom homescreen) if forge-cp is the only workspace
  (let ((switched-to nil)
        (persp-mode t)
        (forge-cp-workspace-name "forge-cp")
        (+workspace--last nil)
        (+workspaces-main "main"))
    (cl-letf (((symbol-function '+workspace-current-name) (lambda () "forge-cp"))
              ((symbol-function '+workspace-exists-p) (lambda (_) nil))
              ((symbol-function '+workspace-list-names) (lambda () '("forge-cp")))
              ((symbol-function '+workspace-switch)
               (lambda (name &optional auto-create)
                 (setq switched-to (list name auto-create))))
              ((symbol-function '+workspace/display) #'ignore))
      (forge-cp-ui-quit)
      (should (equal switched-to '("main" t)))))
  ;; 4. Falls back to quit-window when not in the dedicated workspace
  (let ((quit-called nil)
        (persp-mode t)
        (forge-cp-workspace-name "forge-cp"))
    (cl-letf (((symbol-function '+workspace-current-name) (lambda () "main"))
              ((symbol-function '+workspace-switch)
               (lambda (&rest _) (ert-fail "Should not switch workspace")))
              ((symbol-function 'forge-cp-ui--find-right-pane) (lambda () nil))
              ((symbol-function 'quit-window) (lambda (&rest _) (setq quit-called t))))
      (forge-cp-ui-quit)
      (should quit-called))))

(ert-deftest forge-cp-test-ui-bracket-sibling-navigation ()
  "`[[' and `]]' skip board sections and siblings at the same level."
  (should (eq (lookup-key forge-control-plane-mode-map (kbd "]]")) #'forge-cp-ui-next-section))
  (should (eq (lookup-key forge-control-plane-mode-map (kbd "[[")) #'forge-cp-ui-prev-section))
  (should (eq (lookup-key forge-control-plane-mode-map (kbd "]!")) #'forge-cp-ui-next-attention-item))
  (should (eq (lookup-key forge-control-plane-mode-map (kbd "[!")) #'forge-cp-ui-prev-attention-item))
  (let* ((cr1 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app"
                                  :number 1 :title "PR One" :status 'open :branch "gh-1/one"))
         (cr2 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app"
                                  :number 2 :title "PR Two" :status 'open :branch "gh-1/two"))
         (cr3 (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#2" :repo "roaur/app"
                                  :number 3 :title "PR Three" :status 'open :branch "gh-2/three"))
         (t1 (forge-cp-ticket-create :id "roaur/app#1" :short-id "app#1" :repo "roaur/app"
                                     :number 1 :title "Story One" :board-status "In Progress"
                                     :crs (list cr1 cr2)))
         (t2 (forge-cp-ticket-create :id "roaur/app#2" :short-id "app#2" :repo "roaur/app"
                                     :number 2 :title "Story Two" :board-status "In Progress"
                                     :crs (list cr3)))
         (t3 (forge-cp-ticket-create :id "roaur/web#3" :short-id "web#3" :repo "roaur/web"
                                     :number 3 :title "Story Three" :board-status "In Progress")))
    (with-temp-buffer
      (forge-control-plane-mode)
      (setq forge-cp-ui--group-by 'repo)
      (forge-cp-ui-render (list t1 t2 t3) (list :project-title "P"))
      ;; From header banner at point-min, ]] enters first Repo section
      (goto-char (point-min))
      (forge-cp-ui-next-section)
      (should (object-of-class-p (magit-current-section) 'forge-cp-repo-section))
      (should (equal (forge-cp-ui--repo-at-point) "roaur/app"))
      ;; ]] skips to next Repo without descending into app's children
      (forge-cp-ui-next-section)
      (should (object-of-class-p (magit-current-section) 'forge-cp-repo-section))
      (should (equal (forge-cp-ui--repo-at-point) "roaur/web"))
      ;; At last Repo (even when expanded), ]] does not dive into child Story 3
      (let ((web-pos (point)))
        (forge-cp-ui-next-section)
        (should (= (point) web-pos)))
      ;; [[ returns to app, and stops at app without jumping into header banner
      (forge-cp-ui-prev-section)
      (should (equal (forge-cp-ui--repo-at-point) "roaur/app"))
      (let ((app-pos (point)))
        (forge-cp-ui-prev-section)
        (should (= (point) app-pos)))
      ;; Story level: Story One -> Story Two -> web (never diving into PR Three)
      (goto-char (point-min))
      (search-forward "Story One")
      (beginning-of-line)
      (forge-cp-ui-next-section)
      (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point)) "roaur/app#2"))
      (forge-cp-ui-next-section)
      (should (object-of-class-p (magit-current-section) 'forge-cp-repo-section))
      (should (equal (forge-cp-ui--repo-at-point) "roaur/web"))
      ;; CR level + numeric count
      (goto-char (point-min))
      (search-forward "PR One")
      (beginning-of-line)
      (forge-cp-ui-next-section)
      (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/two"))
      (forge-cp-ui-prev-section)
      (should (equal (forge-cp-cr-branch (forge-cp-ui--cr-at-point)) "gh-1/one"))
      (goto-char (point-min))
      (search-forward "Story One")
      (beginning-of-line)
      (forge-cp-ui-next-section 2)
      (should (equal (forge-cp-ui--repo-at-point) "roaur/web"))
      (forge-cp-ui-prev-section 1)
      (should (equal (forge-cp-ui--repo-at-point) "roaur/app")))))

(provide 'forge-cp-ui-test)
;;; forge-cp-ui-test.el ends here
