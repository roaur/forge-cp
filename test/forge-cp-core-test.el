;;; forge-cp-core-test.el --- ERT tests for forge-cp-core (and sync cache preservation) -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for remote URL parsing, ticket ID extraction, branch formatting,
;; pure ticket/PR/worktree joining, checklists, timestamps, and sync cache state.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-ui)
(require 'forge-cp)

(ert-deftest forge-cp-test-parse-github-remote ()
  (should (equal (forge-cp-parse-github-remote "git@github.com:roaur/intervals-review.git")
                 "roaur/intervals-review"))
  (should (equal (forge-cp-parse-github-remote "git@github.com:roaur/intervals-review")
                 "roaur/intervals-review"))
  (should (equal (forge-cp-parse-github-remote "ssh://git@github.com/roaur/my.repo.git")
                 "roaur/my.repo"))
  (should (equal (forge-cp-parse-github-remote "ssh://git@github.com:22/roaur/my-repo.git")
                 "roaur/my-repo"))
  (should (equal (forge-cp-parse-github-remote "https://github.com/roaur/my-repo.git\n")
                 "roaur/my-repo"))
  (should (equal (forge-cp-parse-github-remote "https://github.com/roaur/my-repo/")
                 "roaur/my-repo"))
  (should (null (forge-cp-parse-github-remote "git@gitlab.com:roaur/my-repo.git")))
  (should (null (forge-cp-parse-github-remote "")))
  (should (null (forge-cp-parse-github-remote nil))))

(ert-deftest forge-cp-test-extract-body-ticket-id ()
  (should (equal (forge-cp-extract-body-ticket-id "Implements feature.\nCloses #42" "roaur/app")
                 "roaur/app#42"))
  (should (equal (forge-cp-extract-body-ticket-id "fixes roaur/tracker#19 in passing" "roaur/app")
                 "roaur/tracker#19"))
  (should (equal (forge-cp-extract-body-ticket-id "Refs #7." "roaur/api")
                 "roaur/api#7"))
  (should (equal (forge-cp-extract-body-ticket-id "Resolves org/core#101" "roaur/api")
                 "org/core#101"))
  (should (null (forge-cp-extract-body-ticket-id "Just a random #42 mention" "roaur/app")))
  (should (null (forge-cp-extract-body-ticket-id nil "roaur/app"))))

(ert-deftest forge-cp-test-extract-branch-ticket-id ()
  (let* ((t1 (forge-cp-ticket-create :id "roaur/web#12" :short-id "web#12"
                                     :repo "roaur/web" :number 12
                                     :title "Power curve" :board-status "In Progress"))
         (t2 (forge-cp-ticket-create :id "otherorg/api#7" :short-id "api#7"
                                     :repo "otherorg/api" :number 7
                                     :title "Rate limit" :board-status "In Progress"))
         (active (list t1 t2)))
    ;; Same-repo gh-N/ and issue-N/
    (let ((forge-cp-tracker-repo nil))
      (should (equal (forge-cp-extract-branch-ticket-id "gh-12/power-curve" "roaur/web" active)
                     "roaur/web#12"))
      ;; Same-repo prefix stays scoped to repo-full-name even if another repo has the same issue number
      (should (equal (forge-cp-extract-branch-ticket-id "issue-7/client-retry" "roaur/web" active)
                     "roaur/web#7"))
      ;; Without repo-full-name, disambiguates unique active ticket number
      (should (equal (forge-cp-extract-branch-ticket-id "issue-7/client-retry" nil active)
                     "otherorg/api#7"))
      ;; Cross-repo explicit prefix matches active ticket repo owner
      (should (equal (forge-cp-extract-branch-ticket-id "api-7/endpoint" "roaur/web" active)
                     "otherorg/api#7"))
      ;; Cross-repo explicit prefix falls back to owner from current repo
      (should (equal (forge-cp-extract-branch-ticket-id "worker-99/job" "roaur/web" active)
                     "roaur/worker#99"))
      ;; Unprefixed branch returns nil
      (should (null (forge-cp-extract-branch-ticket-id "main" "roaur/web" active)))
      (should (null (forge-cp-extract-branch-ticket-id "feat/no-ticket" "roaur/web" active))))
    ;; Tracker repo override
    (let ((forge-cp-tracker-repo "roaur/tracker"))
      (should (equal (forge-cp-extract-branch-ticket-id "gh-55/sync" "roaur/web" active)
                     "roaur/tracker#55")))))

(ert-deftest forge-cp-test-build-tickets-same-number-across-repos ()
  "A `gh-1/' branch in repo B must not attach to repo A's #1 board ticket."
  (let* ((t-ha (forge-cp-ticket-create :id "roaur/ha-collector#1"
                                       :short-id "ha-collector#1"
                                       :repo "roaur/ha-collector"
                                       :number 1
                                       :title "Collector default"
                                       :board-status "Backlog"))
         (wt-ha (forge-cp-worktree-create :repo "roaur/ha-collector"
                                          :repo-root "/tmp/ha-collector"
                                          :branch "gh-1/fix-default"
                                          :path "/tmp/wt/ha-1"))
         (wt-ws (forge-cp-worktree-create :repo "roaur/wordstream"
                                          :repo-root "/tmp/wordstream"
                                          :branch "gh-1/podman"
                                          :path "/tmp/wt/ws-1"))
         (wt-infra-ws (forge-cp-worktree-create :repo "roaur/homelab-infra"
                                                :repo-root "/tmp/homelab-infra"
                                                :branch "wordstream-1/podman"
                                                :path "/tmp/wt/infra-ws-1"))
         (forge-cp-tracker-repo nil)
         ;; Deliberately scan wordstream's gh-1 BEFORE homelab-infra's wordstream-1.
         (tickets (forge-cp-build-tickets
                   (list t-ha) nil (list wt-ha wt-ws wt-infra-ws) nil))
         (ha-tkt (cl-find "roaur/ha-collector#1" tickets
                          :key #'forge-cp-ticket-id :test #'equal))
         (ws-tkt (cl-find "roaur/wordstream#1" tickets
                          :key #'forge-cp-ticket-id :test #'equal)))
    (should ha-tkt)
    (should ws-tkt)
    (should (equal (mapcar #'forge-cp-cr-repo (forge-cp-ticket-crs ha-tkt))
                   '("roaur/ha-collector")))
    (should (equal (mapcar #'forge-cp-cr-repo (forge-cp-ticket-crs ws-tkt))
                   '("roaur/homelab-infra" "roaur/wordstream")))))

(ert-deftest forge-cp-test-slug-and-branch-format ()
  (should (equal (forge-cp-worktree-slug "gh-12/power curve!") "gh-12-power-curve"))
  (let ((tkt (forge-cp-ticket-create :id "roaur/core#12" :short-id "core#12"
                                     :repo "roaur/core" :number 12)))
    (let ((forge-cp-tracker-repo nil))
      (should (equal (forge-cp-format-branch-for-ticket tkt "roaur/core" "add-tests")
                     "gh-12/add-tests"))
      (should (equal (forge-cp-format-branch-for-ticket tkt "roaur/web" "add-tests")
                     "core-12/add-tests")))))

(ert-deftest forge-cp-test-cr-checkout-spec-and-header-browse ()
  ;; Branch-only local 'not-opened CR checks out existing local branch (existing-remote-p = nil)
  (let* ((wt-branch-only (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                                   :branch "gh-12/local-only" :path nil))
         (cr-local (forge-cp-cr-create :forge 'github :repo "roaur/app" :status 'not-opened
                                       :branch "gh-12/local-only" :worktree wt-branch-only))
         (cr-remote (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 55
                                        :status 'open :branch "gh-12/remote" :worktree nil)))
    (should (equal (forge-cp-ui--cr-checkout-spec cr-local)
                   '("gh-12/local-only" . nil)))
    (should (equal (forge-cp-ui--cr-checkout-spec cr-remote)
                   '("gh-12/remote" . t))))
  ;; Pressing `o' on header banner resolves :project-url
  (with-temp-buffer
    (forge-control-plane-mode)
    (forge-cp-ui-render nil (list :project-title "Roadmap"
                                  :project-url "https://github.com/users/roaur/projects/1")
                        nil)
    (goto-char (point-min))
    (should (equal (forge-cp-ui--url-at-point)
                   "https://github.com/users/roaur/projects/1"))))

(ert-deftest forge-cp-test-build-tickets-joiner ()
  (let* ((t-ip (forge-cp-ticket-create :id "roaur/app#12" :short-id "app#12"
                                       :repo "roaur/app" :number 12
                                       :title "Power curve" :board-status "In Progress"))
         (t-todo (forge-cp-ticket-create :id "roaur/app#13" :short-id "app#13"
                                         :repo "roaur/app" :number 13
                                         :title "Backlog item" :board-status "Todo"))
         (t-done (forge-cp-ticket-create :id "roaur/app#14" :short-id "app#14"
                                         :repo "roaur/app" :number 14
                                         :title "Old finished" :board-status "Done"))
         (pr-open (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                      :repo "roaur/app" :number 101 :title "Open PR"
                                      :status 'open :branch "gh-12/open" :ci-status 'pass))
         (pr-merged (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                        :repo "roaur/app" :number 100 :title "Merged PR"
                                        :status 'merged :branch "gh-12/merged" :ci-status 'pass))
         (pr-done-merged (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#14"
                                             :repo "roaur/app" :number 99 :title "Done PR"
                                             :status 'merged :branch "gh-14/old" :ci-status 'pass))
         (pr-unlinked (forge-cp-cr-create :forge 'github :ticket-id nil
                                          :repo "roaur/app" :number 105 :title "Hotfix"
                                          :status 'open :branch "hotfix/null" :ci-status 'none))
         ;; Local worktree on merged branch -> must attach to pr-merged, NOT duplicate as 'not-opened
         (wt-merged (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                              :branch "gh-12/merged" :path "/tmp/wt/merged"
                                              :dirty nil :ahead 0 :behind 0))
         ;; Local worktree on unpushed branch for #12 -> must synthesize 'not-opened CR
         (wt-local (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                             :branch "gh-12/new-local" :path "/tmp/wt/new"
                                             :dirty t :ahead 2 :behind 0))
         ;; Local branch for off-board issue #20 -> must auto-surface "Active" ticket
         (wt-offboard (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                                :branch "gh-20/spike" :path "/tmp/wt/spike"
                                                :dirty nil :ahead 1 :behind 0))
         (tickets-no-todo (forge-cp-build-tickets
                           (list t-ip t-todo t-done)
                           (list pr-open pr-merged pr-done-merged pr-unlinked)
                           (list wt-merged wt-local wt-offboard)
                           nil))
         (tickets-with-todo (forge-cp-build-tickets
                             (list t-ip t-todo t-done)
                             (list pr-open pr-merged pr-done-merged pr-unlinked)
                             (list wt-merged wt-local wt-offboard)
                             t)))
    ;; Without Todo: #12, auto-surfaced #20, UNLINKED (no #13 Todo, no #14 Done)
    (should (equal (mapcar #'forge-cp-ticket-id tickets-no-todo)
                   '("roaur/app#12" "roaur/app#20" "UNLINKED")))
    ;; With Todo: includes #13, still excludes #14 Done
    (should (equal (mapcar #'forge-cp-ticket-id tickets-with-todo)
                   '("roaur/app#12" "roaur/app#20" "roaur/app#13" "UNLINKED")))
    ;; Verify #12 CRs: ordered open -> not-opened -> merged, with worktree attached to merged (no dup!)
    (let* ((t12 (car tickets-no-todo))
           (crs (forge-cp-ticket-crs t12)))
      (should (= (length crs) 3))
      (should (equal (mapcar #'forge-cp-cr-status crs)
                     '(open not-opened merged)))
      (should (equal (forge-cp-worktree-path (forge-cp-cr-worktree (nth 2 crs)))
                     "/tmp/wt/merged"))
      (should (equal (forge-cp-cr-branch (nth 1 crs)) "gh-12/new-local")))))

(ert-deftest forge-cp-test-markdown-checklist-and-timestamps ()
  ;; Markdown checklist counts ignore fenced code blocks.
  (let ((body (concat "Intro\n"
                      "- [x] First task\n"
                      "- [X] Second task\n"
                      "* [ ] Pending task\n"
                      "```markdown\n"
                      "- [ ] Example inside fence\n"
                      "```\n"
                      "+ [ ] Fourth task\n")))
    (should (equal (forge-cp-parse-markdown-checklist body) '(2 . 4))))
  (should (equal (forge-cp-parse-markdown-checklist nil) '(0 . 0)))
  ;; ISO-8601 & numeric timestamp parsing + relative age formatting
  (let* ((base (forge-cp-parse-timestamp "2026-12-02T12:00:00Z")))
    (should (numberp base))
    (should (equal (forge-cp-format-relative-age (- base 20) base) "now"))
    (should (equal (forge-cp-format-relative-age (- base 360) base) "6m"))
    (should (equal (forge-cp-format-relative-age (- base (* 3 3600)) base) "3h"))
    (should (equal (forge-cp-format-relative-age (- base (* 4 86400)) base) "4d"))))

(ert-deftest forge-cp-test-markdown-checklist-toggle-pure ()
  (let ((body (concat "Overview\n"
                      "- [ ] First task\n"
                      "  * [X] Second task\n"
                      "```markdown\n"
                      "- [ ] Fenced example\n"
                      "```\n"
                      "~~~\n"
                      "- [ ] Tilde fenced\n"
                      "~~~\n"
                      "+ [ ] Third task\n"
                      "- [ ]\n")))
    ;; Toggle index 0: unchecked -> checked
    (let ((r0 (forge-cp-toggle-markdown-checklist-item body 0)))
      (should (eq (cdr r0) t))
      (should (string-match-p "- \\[x\\] First task" (car r0)))
      ;; Fenced lines remain untouched
      (should (string-match-p "```markdown\n- \\[ \\] Fenced example" (car r0))))
    ;; Toggle index 1: uppercase [X] -> unchecked, preserving indent & bullet '*'
    (let ((r1 (forge-cp-toggle-markdown-checklist-item body 1)))
      (should (eq (cdr r1) nil))
      (should (string-match-p "  \\* \\[ \\] Second task" (car r1))))
    ;; Toggle index 2 skips both fenced blocks and flips '+ [ ] Third task'
    (let ((r2 (forge-cp-toggle-markdown-checklist-item body 2)))
      (should (eq (cdr r2) t))
      (should (string-match-p "\\+ \\[x\\] Third task" (car r2))))
    ;; Toggle index 3 handles bare '- [ ]' at EOL
    (let ((r3 (forge-cp-toggle-markdown-checklist-item body 3)))
      (should (eq (cdr r3) t))
      (should (string-match-p "\n- \\[x\\]\n" (car r3))))
    ;; Out-of-range returns nil
    (should (null (forge-cp-toggle-markdown-checklist-item body 4)))
    (should (null (forge-cp-toggle-markdown-checklist-item body -1))))
  ;; Preserves CRLF line endings
  (let ((crlf (forge-cp-toggle-markdown-checklist-item "- [ ] One\r\n- [x] Two\r\n" 0)))
    (should (equal (car crlf) "- [x] One\r\n- [x] Two\r\n"))))

(ert-deftest forge-cp-test-started-backlog-surfaces-in-active ()
  "Started Backlog/Todo tickets surface into Active even if not moved on board."
  (let* ((t-bl-idle (forge-cp-ticket-create :id "roaur/app#10" :short-id "app#10"
                                            :repo "roaur/app" :number 10
                                            :title "Unstarted backlog" :board-status "Backlog"))
         (t-bl-wt (forge-cp-ticket-create :id "roaur/app#11" :short-id "app#11"
                                          :repo "roaur/app" :number 11
                                          :title "Started backlog wt" :board-status "Backlog"
                                          :project-item-id "PVTI_11"))
         (t-bl-pr (forge-cp-ticket-create :id "roaur/app#12" :short-id "app#12"
                                          :repo "roaur/app" :number 12
                                          :title "Started backlog PR" :board-status "Backlog"))
         (t-bl-reopened (forge-cp-ticket-create :id "roaur/app#13" :short-id "app#13"
                                                :repo "roaur/app" :number 13
                                                :title "Reopened closed PR" :board-status "Backlog"))
         (t-bl-xorg (forge-cp-ticket-create :id "otherorg/core#14" :short-id "core#14"
                                            :repo "otherorg/core" :number 14
                                            :title "Cross-org backlog" :board-status "Backlog"))
         (t-done (forge-cp-ticket-create :id "roaur/app#15" :short-id "app#15"
                                         :repo "roaur/app" :number 15
                                         :title "Finished item" :board-status "Done"))
         ;; Merged PR appearing before open PR for #12 should be preserved when #12 surfaces.
         (pr-12-merged (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                           :repo "roaur/app" :number 200 :title "Prep PR"
                                           :status 'merged :branch "gh-12/prep"))
         (pr-12-open (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#12"
                                         :repo "roaur/app" :number 201 :title "Main PR"
                                         :status 'open :branch "gh-12/main"))
         ;; Closed PR on #13, but user checked out a local worktree on that branch.
         (pr-13-closed (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#13"
                                           :repo "roaur/app" :number 202 :title "Old PR"
                                           :status 'closed :branch "gh-13/retry"))
         ;; Merged PR on Done #15 with leftover worktree must not resurrect Done ticket.
         (pr-15-merged (forge-cp-cr-create :forge 'github :ticket-id "roaur/app#15"
                                           :repo "roaur/app" :number 203 :title "Done PR"
                                           :status 'merged :branch "gh-15/done"))
         (wt-11 (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                          :branch "gh-11/work" :path "/tmp/wt/gh-11"))
         (wt-13 (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                          :branch "gh-13/retry" :path "/tmp/wt/gh-13"
                                          :dirty t))
         (wt-14 (forge-cp-worktree-create :repo "roaur/web" :repo-root "/tmp/web"
                                          :branch "core-14/integrate" :path "/tmp/wt/core-14"))
         (wt-15 (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                          :branch "gh-15/done" :path "/tmp/wt/gh-15"))
         ;; Leftover no-PR worktree on Done #15 must not resurrect Done ticket either.
         (wt-15-nopr (forge-cp-worktree-create :repo "roaur/app" :repo-root "/tmp/app"
                                               :branch "gh-15/cleanup" :path "/tmp/wt/gh-15-cleanup"))
         (forge-cp-tracker-repo nil)
         (tickets-active (forge-cp-build-tickets
                          (list t-bl-idle t-bl-wt t-bl-pr t-bl-reopened t-bl-xorg t-done)
                          (list pr-12-merged pr-12-open pr-13-closed pr-15-merged)
                          (list wt-11 wt-13 wt-14 wt-15 wt-15-nopr)
                          nil))
         (tickets-with-todo (forge-cp-build-tickets
                             (list t-bl-idle t-bl-wt t-bl-pr t-bl-reopened t-bl-xorg t-done)
                             (list pr-12-merged pr-12-open pr-13-closed pr-15-merged)
                             (list wt-11 wt-13 wt-14 wt-15 wt-15-nopr)
                             t)))
    ;; Default active board: unstarted #10 and Done #15 hidden; all started Backlog items visible.
    (should (equal (mapcar #'forge-cp-ticket-id tickets-active)
                   '("roaur/app#12" "roaur/app#11" "roaur/app#13" "otherorg/core#14")))
    (let ((s11 (cl-find "roaur/app#11" tickets-active :key #'forge-cp-ticket-id :test #'equal))
          (s12 (cl-find "roaur/app#12" tickets-active :key #'forge-cp-ticket-id :test #'equal)))
      (should (equal (forge-cp-ticket-board-status s11) "Active"))
      (should (equal (forge-cp-ticket-project-item-id s11) "PVTI_11"))
      (should (equal (mapcar #'forge-cp-cr-status (forge-cp-ticket-crs s12))
                     '(open merged)))
      ;; KPI 'active filter includes checked-out worktrees on started Backlog tickets
      (let ((only-active (forge-cp-ui-filter-tickets tickets-active 'active)))
        (should (equal (mapcar #'forge-cp-ticket-id only-active)
                       '("roaur/app#11" "roaur/app#13" "otherorg/core#14")))))
    ;; Merged PR with stale worktree and no live session is not active work
    (should-not (forge-cp-ui--cr-active-work-p
                 (forge-cp-cr-create :forge 'github :repo "roaur/app" :number 203
                                     :status 'merged :worktree wt-15)))
    ;; With Todo: ON, unstarted #10 is dimmed todo while started #11 is active (not unstarted-todo)
    (let ((u10 (cl-find "roaur/app#10" tickets-with-todo :key #'forge-cp-ticket-id :test #'equal))
          (u11 (cl-find "roaur/app#11" tickets-with-todo :key #'forge-cp-ticket-id :test #'equal)))
      (should (forge-cp-ui--ticket-unstarted-todo-p u10))
      (should-not (forge-cp-ui--ticket-unstarted-todo-p u11)))))

(ert-deftest forge-cp-test-cache-preserves-github-state-on-error ()
  (let* ((t1 (forge-cp-ticket-create :id "roaur/ha-collector#1"
                                     :short-id "ha-collector#1"
                                     :repo "roaur/ha-collector"
                                     :number 1
                                     :title "Collector doesn't connect by default"
                                     :board-status "In Progress"))
         (pr1 (forge-cp-cr-create :forge 'github
                                  :ticket-id "roaur/ha-collector#1"
                                  :repo "roaur/ha-collector"
                                  :number 10
                                  :title "Fix default URL"
                                  :status 'open
                                  :branch "gh-1/fix"))
         (wt-old (forge-cp-worktree-create :repo "roaur/ha-collector"
                                           :repo-root "/tmp/ha"
                                           :branch "gh-1/fix"
                                           :path "/tmp/wt/ha"
                                           :dirty nil :ahead 0 :behind 0))
         (wt-new (forge-cp-worktree-create :repo "roaur/ha-collector"
                                           :repo-root "/tmp/ha"
                                           :branch "gh-1/fix"
                                           :path "/tmp/wt/ha"
                                           :dirty t :ahead 1 :behind 0))
         (good-cache (list :board-tickets (list t1)
                           :prs (list pr1)
                           :issue-metadata nil
                           :backfill-metadata nil
                           :worktrees (list wt-old)
                           :project-title "@roaur's Personal Backend"
                           :project-url "https://github.com/users/roaur/projects/1"
                           :notice nil
                           :error nil
                           :last-sync "12:28:53"))
         (err-gh-res (list :board-tickets nil :prs nil :issue-metadata nil
                           :project-title nil :project-url nil :notice nil
                           :ok nil :error "API rate limit exceeded for user ID 8894190."))
         (after-err (forge-cp--update-cache-from-sync
                     good-cache err-gh-res (list wt-new) "12:29:53")))
    ;; Cached GitHub stories, titles, PRs, project title, and last good sync time survive!
    (should (equal (plist-get after-err :error)
                   "API rate limit exceeded for user ID 8894190."))
    (should (equal (plist-get after-err :last-sync) "12:28:53"))
    (should (equal (plist-get after-err :project-title) "@roaur's Personal Backend"))
    (should (= (length (plist-get after-err :board-tickets)) 1))
    (should (equal (forge-cp-ticket-title (car (plist-get after-err :board-tickets)))
                   "Collector doesn't connect by default"))
    (should (= (length (plist-get after-err :prs)) 1))
    ;; Local git worktree updates STILL flow through during GitHub errors.
    (should (eq (forge-cp-worktree-dirty (car (plist-get after-err :worktrees))) t))
    ;; Next successful sync clears error and updates timestamp.
    (let ((recovered (forge-cp--update-cache-from-sync
                      after-err
                      (list :board-tickets (list t1) :prs (list pr1)
                            :issue-metadata nil :project-title "@roaur's Personal Backend"
                            :project-url "https://github.com/users/roaur/projects/1"
                            :ok t :notice nil :error nil)
                      (list wt-new)
                      "12:35:00")))
      (should (null (plist-get recovered :error)))
      (should (equal (plist-get recovered :last-sync) "12:35:00")))))

(ert-deftest forge-cp-test-cache-preserves-github-state-on-read-failures ()
  "Scope, empty/malformed, and no-project responses never replace the last good board."
  (let* ((t1 (forge-cp-ticket-create :id "roaur/app#42"
                                     :short-id "app#42"
                                     :repo "roaur/app"
                                     :number 42
                                     :title "Preserve the last good board"
                                     :board-status "In Progress"))
         (pr1 (forge-cp-cr-create :forge 'github
                                  :ticket-id "roaur/app#42"
                                  :repo "roaur/app"
                                  :number 101
                                  :title "Fix cache"
                                  :status 'open))
         (wt-old (forge-cp-worktree-create :repo "roaur/app"
                                           :repo-root "/tmp/app"
                                           :branch "gh-42/fix"
                                           :path "/tmp/wt/app"
                                           :dirty nil :ahead 0 :behind 0))
         (wt-new (forge-cp-worktree-create :repo "roaur/app"
                                           :repo-root "/tmp/app"
                                           :branch "gh-42/fix"
                                           :path "/tmp/wt/app"
                                           :dirty t :ahead 1 :behind 0))
         (status-options '(("Todo" . "opt_todo") ("In progress" . "opt_ip")))
         (good-cache (list :board-tickets (list t1)
                           :prs (list pr1)
                           :issue-metadata (list t1)
                           :backfill-metadata nil
                           :worktrees (list wt-old)
                           :project-id "PVT_1"
                           :project-title "Control Plane"
                           :project-url "https://github.com/users/roaur/projects/2"
                           :status-field-id "PVTSSF_1"
                           :status-options status-options
                           :notice nil
                           :error nil
                           :last-sync "12:28:53"))
         (failures
          (list
           (list :name "missing read:project scope"
                 :ok nil :board-tickets nil :prs nil :issue-metadata nil
                 :project-id nil :project-title nil :error nil
                 :notice "GitHub token missing read:project scope — run: gh auth refresh -s read:project"
                 :expect-notice "read:project")
           (list :name "empty data"
                 :ok nil :board-tickets nil :prs nil :issue-metadata nil
                 :project-id nil :project-title nil :notice nil
                 :error "GitHub returned no data (empty GraphQL response)"
                 :expect-error "no data")
           (list :name "malformed data"
                 :ok nil :board-tickets nil :prs nil :issue-metadata nil
                 :project-id nil :project-title nil :notice nil
                 :error "Failed to parse GitHub GraphQL JSON: unexpected token"
                 :expect-error "Failed to parse")
           (list :name "no-project response"
                 :ok nil :board-tickets nil :prs nil :issue-metadata nil
                 :project-id nil :project-title nil :error nil
                 :notice "No open personal GitHub Project v2 board found"
                 :expect-notice "No open personal GitHub Project v2 board found")
           (list :name "silent failure (no notice/error)"
                 :ok nil :board-tickets nil :prs nil :issue-metadata nil
                 :project-id nil :project-title nil :notice nil :error nil
                 :expect-error "preserving the last good board"))))
    (dolist (res failures)
      (let ((after (forge-cp--update-cache-from-sync
                    good-cache res (list wt-new) "12:29:53")))
        ;; The last good board and all GitHub-sourced state survive.
        (should (equal (plist-get after :board-tickets) (list t1)))
        (should (equal (plist-get after :prs) (list pr1)))
        (should (equal (plist-get after :issue-metadata) (list t1)))
        (should (equal (plist-get after :project-id) "PVT_1"))
        (should (equal (plist-get after :project-title) "Control Plane"))
        (should (equal (plist-get after :project-url)
                       "https://github.com/users/roaur/projects/2"))
        (should (equal (plist-get after :status-field-id) "PVTSSF_1"))
        (should (equal (plist-get after :status-options) status-options))
        (should (equal (plist-get after :last-sync) "12:28:53"))
        ;; Local git worktree updates still flow through on a read failure.
        (should (equal (plist-get after :worktrees) (list wt-new)))
        ;; Every failure is surfaced as a notice or an error with actionable text.
        (should (or (plist-get after :error) (plist-get after :notice)))
        (when-let* ((expect-notice (plist-get res :expect-notice)))
          (should (string-match-p expect-notice
                                  (or (plist-get after :notice) ""))))
        (when-let* ((expect-error (plist-get res :expect-error)))
          (should (string-match-p expect-error
                                  (or (plist-get after :error) ""))))))
    ;; A clearly successful response replaces board data and stamps the sync.
    (let ((emptied (forge-cp--update-cache-from-sync
                    good-cache
                    (list :ok t :board-tickets nil :prs nil :issue-metadata nil
                          :project-id "PVT_1" :project-title "Control Plane"
                          :project-url "https://github.com/users/roaur/projects/2"
                          :status-field-id "PVTSSF_1"
                          :status-options status-options
                          :notice nil :error nil)
                    (list wt-new) "12:35:00")))
      (should (null (plist-get emptied :board-tickets)))
      (should (null (plist-get emptied :prs)))
      (should (null (plist-get emptied :error)))
      (should (equal (plist-get emptied :last-sync) "12:35:00")))))

(ert-deftest forge-cp-test-cache-first-run-read-failure-surfaces-error ()
  "A first-run failure shows an empty board with a useful notice/error."
  (dolist (res (list
                (list :ok nil :board-tickets nil :prs nil :issue-metadata nil
                      :project-id nil :project-title nil :error nil
                      :notice "GitHub token missing read:project scope — run: gh auth refresh -s read:project")
                (list :ok nil :board-tickets nil :prs nil :issue-metadata nil
                      :project-id nil :project-title nil :notice nil
                      :error "GitHub returned no data (empty GraphQL response)")))
    (let ((cache (forge-cp--update-cache-from-sync nil res nil "12:29:53")))
      (should (null (plist-get cache :board-tickets)))
      (should (null (plist-get cache :prs)))
      (should (null (plist-get cache :last-sync)))
      (should (or (string-match-p "read:project" (or (plist-get cache :notice) ""))
                  (string-match-p "no data" (or (plist-get cache :error) "")))))))

(ert-deftest forge-cp-test-cache-failure-supersedes-stale-notice ()
  "A fresh read failure never renders a stale notice alongside its error."
  (let* ((prev (list :board-tickets nil :prs nil :issue-metadata nil
                     :backfill-metadata nil :worktrees nil :project-id nil
                     :project-title nil :project-url nil :status-field-id nil
                     :status-options nil
                     :notice "No open personal GitHub Project v2 board found"
                     :error nil :last-sync "12:28:53"))
         (err-res (list :ok nil :board-tickets nil :prs nil :issue-metadata nil
                        :project-id nil :project-title nil :notice nil
                        :error "API rate limit exceeded"))
         (silent-res (list :ok nil :board-tickets nil :prs nil
                           :issue-metadata nil :project-id nil :project-title nil
                           :notice nil :error nil)))
    (let ((after (forge-cp--update-cache-from-sync prev err-res nil "12:29:53")))
      (should (null (plist-get after :notice)))
      (should (equal (plist-get after :error) "API rate limit exceeded"))
      (should (equal (plist-get after :last-sync) "12:28:53")))
    ;; A silent failure is not masked by the old notice either.
    (let ((after (forge-cp--update-cache-from-sync prev silent-res nil "12:29:53")))
      (should (null (plist-get after :notice)))
      (should (string-match-p "did not return usable board data"
                              (plist-get after :error))))))

(provide 'forge-cp-core-test)
;;; forge-cp-core-test.el ends here
