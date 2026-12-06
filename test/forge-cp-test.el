;;; forge-cp-test.el --- ERT test suite for forge-cp -*- lexical-binding: t; -*-

;;; Commentary:
;; Automated unit tests covering remote URL parsing, ticket ID extraction
;; precedence, GitHub GraphQL JSON normalization, local git porcelain parsing,
;; pure ticket/PR/worktree joining, and magit-section fold/cursor preservation.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-capture)
(require 'forge-cp)

;;;; Remote URL Parsing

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

;;;; Ticket ID Extraction & Branch Formatting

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

;;;; Git Porcelain Parsers

(ert-deftest forge-cp-test-git-porcelain-parsers ()
  (let* ((wt-out (concat
                  "worktree /home/roman/git/app\n"
                  "HEAD abcdef1\n"
                  "branch refs/heads/main\n\n"
                  "worktree /home/roman/git/worktrees/app/gh-12-curve\n"
                  "HEAD 1234567\n"
                  "branch refs/heads/gh-12/curve\n"))
         (wts (forge-cp-git-parse-worktree-porcelain wt-out)))
    (should (= (length wts) 2))
    (should (equal (plist-get (nth 0 wts) :branch) "main"))
    (should (equal (plist-get (nth 1 wts) :path) "/home/roman/git/worktrees/app/gh-12-curve"))
    (should (equal (plist-get (nth 1 wts) :branch) "gh-12/curve")))
  ;; Status with upstream + dirty
  (let ((st1 (forge-cp-git-parse-status-v2
              "# branch.oid abc\n# branch.head gh-12/curve\n# branch.ab +3 -1\n1 .M N... 100644 100644 100644 a b foo.el\n")))
    (should (eq (plist-get st1 :dirty) t))
    (should (= (plist-get st1 :ahead) 3))
    (should (= (plist-get st1 :behind) 1)))
  ;; Status without upstream + clean
  (let ((st2 (forge-cp-git-parse-status-v2
              "# branch.oid abc\n# branch.head main\n")))
    (should (null (plist-get st2 :dirty)))
    (should (= (plist-get st2 :ahead) 0))
    (should (= (plist-get st2 :behind) 0))))

;;;; GitHub GraphQL JSON Normalization

(ert-deftest forge-cp-test-github-parse-response ()
  (let* ((json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectsV2\": {
                  \"nodes\": [
                    {
                      \"number\": 1,
                      \"title\": \"Roadmap\",
                      \"closed\": false,
                      \"url\": \"https://github.com/users/roaur/projects/1\",
                      \"items\": {
                        \"nodes\": [
                          {
                            \"isArchived\": false,
                            \"fieldValueByName\": { \"name\": \"In Progress\" },
                            \"content\": {
                              \"__typename\": \"Issue\",
                              \"number\": 12,
                              \"title\": \"Power curve\",
                              \"url\": \"https://github.com/roaur/app/issues/12\",
                              \"state\": \"OPEN\",
                              \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                              \"closedByPullRequestsReferences\": {
                                \"nodes\": [
                                  {
                                    \"number\": 101,
                                    \"title\": \"Implement curve\",
                                    \"url\": \"https://github.com/roaur/app/pull/101\",
                                    \"body\": \"Closes #12\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"CONFLICTING\",
                                    \"reviewDecision\": \"CHANGES_REQUESTED\",
                                    \"headRefName\": \"gh-12/curve\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                                    \"commits\": {
                                      \"nodes\": [{
                                        \"commit\": {
                                          \"statusCheckRollup\": {
                                            \"state\": \"FAILURE\",
                                            \"contexts\": {
                                              \"nodes\": [
                                                { \"__typename\": \"CheckRun\", \"name\": \"cargo-test\", \"status\": \"COMPLETED\", \"conclusion\": \"FAILURE\", \"detailsUrl\": \"https://ci/1\" },
                                                { \"__typename\": \"StatusContext\", \"context\": \"lint\", \"state\": \"SUCCESS\", \"targetUrl\": \"https://ci/2\" }
                                              ]
                                            }
                                          }
                                        }
                                      }]
                                    }
                                  }
                                ]
                              },
                              \"timelineItems\": {
                                \"nodes\": [
                                  {
                                    \"source\": {
                                      \"__typename\": \"PullRequest\",
                                      \"number\": 102,
                                      \"title\": \"WIP UI\",
                                      \"url\": \"https://github.com/roaur/app/pull/102\",
                                      \"body\": \"\",
                                      \"state\": \"OPEN\",
                                      \"isDraft\": true,
                                      \"mergeable\": \"MERGEABLE\",
                                      \"reviewDecision\": \"REVIEW_REQUIRED\",
                                      \"headRefName\": \"gh-12/ui\",
                                      \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                                      \"commits\": {
                                        \"nodes\": [{
                                          \"commit\": {
                                            \"statusCheckRollup\": {
                                              \"state\": \"PENDING\",
                                              \"contexts\": {
                                                \"nodes\": [
                                                  { \"__typename\": \"CheckRun\", \"name\": \"build\", \"status\": \"IN_PROGRESS\", \"conclusion\": null, \"detailsUrl\": \"https://ci/3\" }
                                                ]
                                              }
                                            }
                                          }
                                        }]
                                      }
                                    }
                                  }
                                ]
                              }
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              },
              \"recentPRs\": {
                \"nodes\": [
                  {
                    \"number\": 103,
                    \"title\": \"Old merged PR\",
                    \"url\": \"https://github.com/roaur/app/pull/103\",
                    \"body\": \"Refs #12\",
                    \"state\": \"MERGED\",
                    \"isDraft\": false,
                    \"mergeable\": \"UNKNOWN\",
                    \"reviewDecision\": \"APPROVED\",
                    \"headRefName\": \"gh-12/prep\",
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                    \"commits\": { \"nodes\": [] },
                    \"closingIssuesReferences\": { \"nodes\": [] }
                  },
                  {
                    \"number\": 104,
                    \"title\": \"Closed attempt\",
                    \"url\": \"https://github.com/roaur/app/pull/104\",
                    \"body\": \"Refs #12\",
                    \"state\": \"CLOSED\",
                    \"isDraft\": false,
                    \"mergeable\": \"UNKNOWN\",
                    \"reviewDecision\": null,
                    \"headRefName\": \"gh-12/abandoned\",
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                    \"commits\": { \"nodes\": [] },
                    \"closingIssuesReferences\": { \"nodes\": [] }
                  }
                ]
              }
            }
          }")
         (res (forge-cp-github-parse-response json))
         (prs (plist-get res :prs)))
    (should (null (plist-get res :error)))
    (should (null (plist-get res :notice)))
    (should (equal (plist-get res :project-title) "Roadmap"))
    (should (= (length (plist-get res :board-tickets)) 1))
    (should (= (length prs) 4))
    (let ((pr101 (cl-find 101 prs :key #'forge-cp-cr-number))
          (pr102 (cl-find 102 prs :key #'forge-cp-cr-number))
          (pr103 (cl-find 103 prs :key #'forge-cp-cr-number))
          (pr104 (cl-find 104 prs :key #'forge-cp-cr-number)))
      (should (eq (forge-cp-cr-status pr101) 'open))
      (should (eq (forge-cp-cr-ci-status pr101) 'fail))
      (should (eq (forge-cp-cr-mergeable pr101) 'conflicting))
      (should (equal (forge-cp-cr-review-state pr101) "CHANGES_REQUESTED"))
      (should (= (length (forge-cp-cr-checks pr101)) 2))
      (should (eq (forge-cp-cr-status pr102) 'draft))
      (should (eq (forge-cp-cr-ci-status pr102) 'running))
      (should (eq (forge-cp-cr-status pr103) 'merged))
      (should (eq (forge-cp-cr-status pr104) 'closed)))))

(ert-deftest forge-cp-test-github-partial-scope-error ()
  (let* ((json
          "{
            \"data\": {
              \"viewer\": { \"login\": \"roaur\", \"projectsV2\": null },
              \"recentPRs\": {
                \"nodes\": [
                  {
                    \"number\": 5,
                    \"title\": \"Standalone PR\",
                    \"url\": \"https://github.com/roaur/app/pull/5\",
                    \"body\": \"\",
                    \"state\": \"OPEN\",
                    \"isDraft\": false,
                    \"mergeable\": \"MERGEABLE\",
                    \"reviewDecision\": null,
                    \"headRefName\": \"fix/typo\",
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                    \"commits\": { \"nodes\": [] },
                    \"closingIssuesReferences\": { \"nodes\": [] }
                  }
                ]
              }
            },
            \"errors\": [
              { \"type\": \"INSUFFICIENT_SCOPES\", \"message\": \"Your token has not been granted the required scopes (read:project).\" }
            ]
          }")
         (res (forge-cp-github-parse-response json)))
    (should (null (plist-get res :error)))
    (should (string-match-p "read:project" (plist-get res :notice)))
    (should (= (length (plist-get res :prs)) 1))))

(ert-deftest forge-cp-test-github-partial-non-scope-error ()
  (let* ((json
          "{
            \"data\": {
              \"viewer\": { \"login\": \"roaur\", \"projectsV2\": { \"nodes\": [] } },
              \"recentPRs\": { \"nodes\": [] }
            },
            \"errors\": [
              { \"type\": \"FORBIDDEN\", \"message\": \"Resource protected by organization SAML enforcement.\" }
            ]
          }")
         (res (forge-cp-github-parse-response json)))
    (should (null (plist-get res :error)))
    (should (string-match-p "SAML enforcement" (plist-get res :notice)))))

(ert-deftest forge-cp-test-backfill-negative-cache ()
  (let ((forge-cp--backfill-attempted (make-hash-table :test 'equal))
        (tkt (forge-cp-ticket-create :id "roaur/app#99999" :short-id "app#99999"
                                     :repo "roaur/app" :number 99999
                                     :title "app#99999" :board-status "Active")))
    (should (equal (forge-cp--collect-placeholder-issue-ids (list tkt))
                   '("roaur/app#99999")))
    (puthash "roaur/app#99999" t forge-cp--backfill-attempted)
    (should (null (forge-cp--collect-placeholder-issue-ids (list tkt))))))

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

;;;; Pure Joiner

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

;;;; UI Rendering & Fold / Cursor Preservation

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

(ert-deftest forge-cp-test-agent-separation-and-status ()
  ;; Deterministic names keep shell and agent buffers completely separate.
  (should (equal (forge-cp-ui--ghostel-buffer-name "/tmp/wt/gh-1" "roaur/ha-collector" 'shell)
                 "*ghostel:ha-collector:gh-1*"))
  (should (equal (forge-cp-ui--ghostel-buffer-name "/tmp/wt/gh-1" "roaur/ha-collector" 'agent)
                 "*ghostel-agent:ha-collector:gh-1*"))
  ;; Role isolation + status state machine
  (with-temp-buffer
    (setq-local forge-cp-ghostel-role 'agent)
    (should (forge-cp-ui--ghostel-role-matches-p (current-buffer) 'agent))
    (should-not (forge-cp-ui--ghostel-role-matches-p (current-buffer) 'shell))
    (setq-local forge-cp-agent-state 'waiting)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'waiting))
    (setq-local forge-cp-agent-state 'idle)
    (setq-local forge-cp-agent-last-activity (float-time))
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'running))
    (setq-local forge-cp-agent-last-activity 0.0)
    (setq-local ghostel--command-running t)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'active))
    (setq-local ghostel--command-running nil)
    (should (eq (forge-cp-ui-agent-status (current-buffer)) 'idle))))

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

(ert-deftest forge-cp-test-github-stub-merge-and-unenriched-detection ()
  ;; Board uses lightweight PRStubFields: PR #201 is also in recentPRs (enriched),
  ;; PR #202 is only on an active board story (flagged for enrichment), and
  ;; PR #203 is on a Done story (ignored for enrichment).
  (let* ((json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectsV2\": {
                  \"nodes\": [
                    {
                      \"number\": 1,
                      \"title\": \"Backend\",
                      \"closed\": false,
                      \"url\": \"https://github.com/users/roaur/projects/1\",
                      \"items\": {
                        \"nodes\": [
                          {
                            \"isArchived\": false,
                            \"fieldValueByName\": { \"name\": \"In Progress\" },
                            \"content\": {
                              \"__typename\": \"Issue\",
                              \"number\": 1,
                              \"title\": \"Collector connect\",
                              \"url\": \"https://github.com/roaur/app/issues/1\",
                              \"state\": \"OPEN\",
                              \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                              \"closedByPullRequestsReferences\": {
                                \"nodes\": [
                                  {
                                    \"number\": 201,
                                    \"title\": \"My PR\",
                                    \"url\": \"https://github.com/roaur/app/pull/201\",
                                    \"body\": \"Closes #1\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"MERGEABLE\",
                                    \"reviewDecision\": \"APPROVED\",
                                    \"headRefName\": \"gh-1/fix\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                                  }
                                ]
                              },
                              \"timelineItems\": {
                                \"nodes\": [
                                  {
                                    \"source\": {
                                      \"__typename\": \"PullRequest\",
                                      \"number\": 202,
                                      \"title\": \"Bot PR\",
                                      \"url\": \"https://github.com/roaur/app/pull/202\",
                                      \"body\": \"Refs #1\",
                                      \"state\": \"OPEN\",
                                      \"isDraft\": false,
                                      \"mergeable\": \"MERGEABLE\",
                                      \"reviewDecision\": \"REVIEW_REQUIRED\",
                                      \"headRefName\": \"bot/patch\",
                                      \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                                    }
                                  }
                                ]
                              }
                            }
                          },
                          {
                            \"isArchived\": false,
                            \"fieldValueByName\": { \"name\": \"Done\" },
                            \"content\": {
                              \"__typename\": \"Issue\",
                              \"number\": 2,
                              \"title\": \"Finished item\",
                              \"url\": \"https://github.com/roaur/app/issues/2\",
                              \"state\": \"CLOSED\",
                              \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                              \"closedByPullRequestsReferences\": {
                                \"nodes\": [
                                  {
                                    \"number\": 203,
                                    \"title\": \"Old PR\",
                                    \"url\": \"https://github.com/roaur/app/pull/203\",
                                    \"body\": \"Closes #2\",
                                    \"state\": \"MERGED\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"UNKNOWN\",
                                    \"reviewDecision\": \"APPROVED\",
                                    \"headRefName\": \"gh-2/done\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                                  }
                                ]
                              },
                              \"timelineItems\": { \"nodes\": [] }
                            }
                          }
                        ]
                      }
                    }
                  ]
                }
              },
              \"recentPRs\": {
                \"nodes\": [
                  {
                    \"number\": 201,
                    \"title\": \"My PR\",
                    \"url\": \"https://github.com/roaur/app/pull/201\",
                    \"body\": \"Closes #1\",
                    \"state\": \"OPEN\",
                    \"isDraft\": false,
                    \"mergeable\": \"MERGEABLE\",
                    \"reviewDecision\": \"APPROVED\",
                    \"headRefName\": \"gh-1/fix\",
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                    \"reviewThreads\": { \"nodes\": [{ \"isResolved\": false }] },
                    \"commits\": {
                      \"nodes\": [{
                        \"commit\": {
                          \"statusCheckRollup\": {
                            \"state\": \"SUCCESS\",
                            \"contexts\": { \"nodes\": [] }
                          }
                        }
                      }]
                    },
                    \"closingIssuesReferences\": { \"nodes\": [] }
                  }
                ]
              }
            }
          }")
         (res (forge-cp-github-parse-response json)))
    ;; Only #202 needs enrichment (#201 is in recentPRs, #203 is on Done story).
    (should (equal (plist-get res :unenriched-pr-keys)
                   '(("roaur/app" . 202))))
    ;; Simulate enriching #202 and building joined tickets.
    (let* ((enriched-202 (forge-cp-cr-create :forge 'github
                                             :repo "roaur/app"
                                             :number 202
                                             :title "Bot PR"
                                             :status 'open
                                             :branch "bot/patch"
                                             :ci-status 'fail
                                             :checks (list (forge-cp-check-create
                                                            :name "lint" :status 'fail))
                                             :unresolved-comments 3))
           (merged-prs (forge-cp-github--merge-enriched-prs
                        (plist-get res :prs) (list enriched-202)))
           (tickets (forge-cp-build-tickets (plist-get res :board-tickets)
                                            merged-prs nil nil))
           (crs (forge-cp-ticket-crs (car tickets)))
           (cr201 (cl-find 201 crs :key #'forge-cp-cr-number))
           (cr202 (cl-find 202 crs :key #'forge-cp-cr-number)))
      ;; #201 picked up rollup SUCCESS ('pass) even with empty check contexts, plus 1 comment.
      (should (eq (forge-cp-cr-ci-status cr201) 'pass))
      (should (= (forge-cp-cr-unresolved-comments cr201) 1))
      ;; #202 retained its board ticket-id while gaining enriched CI & comment fields.
      (should (equal (forge-cp-cr-ticket-id cr202) "roaur/app#1"))
      (should (eq (forge-cp-cr-ci-status cr202) 'fail))
      (should (= (length (forge-cp-cr-checks cr202)) 1))
      (should (= (forge-cp-cr-unresolved-comments cr202) 3)))))

(ert-deftest forge-cp-test-github-pinned-project-query-and-404 ()
  (should (string-match-p "projectV2(number: 4)"
                          (forge-cp-github--build-graphql-query 4)))
  (should (string-match-p "projectsV2(first: 3"
                          (forge-cp-github--build-graphql-query nil)))
  ;; Direct viewer.projectV2 parsing
  (let* ((forge-cp-github-project-number 4)
         (ok-json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectV2\": {
                  \"number\": 4,
                  \"title\": \"Pinned Board\",
                  \"closed\": false,
                  \"url\": \"https://github.com/users/roaur/projects/4\",
                  \"items\": { \"nodes\": [] }
                }
              },
              \"recentPRs\": { \"nodes\": [] }
            }
          }")
         (missing-json
          "{
            \"data\": {
              \"viewer\": { \"login\": \"roaur\", \"projectV2\": null },
              \"recentPRs\": { \"nodes\": [] }
            },
            \"errors\": [
              {
                \"type\": \"NOT_FOUND\",
                \"path\": [\"viewer\", \"projectV2\"],
                \"message\": \"Could not resolve to a ProjectV2 with the number 4.\"
              }
            ]
          }")
         (ok-res (forge-cp-github-parse-response ok-json))
         (missing-res (forge-cp-github-parse-response missing-json)))
    (should (equal (plist-get ok-res :project-title) "Pinned Board"))
    (should (null (plist-get ok-res :notice)))
    (should (null (plist-get missing-res :error)))
    (should (equal (plist-get missing-res :notice)
                   "GitHub Project v2 #4 not found"))))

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
                           :error "API rate limit exceeded for user ID 8894190."))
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
                            :notice nil :error nil)
                      (list wt-new)
                      "12:35:00")))
      (should (null (plist-get recovered :error)))
      (should (equal (plist-get recovered :last-sync) "12:35:00")))))

;;;; Phase 1: Checklists, Timestamps, Diffstat, Rollups & KPI Filters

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

(ert-deftest forge-cp-test-github-tier1-diffstat-and-checklist ()
  (let* ((json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectsV2\": {
                  \"nodes\": [{
                    \"number\": 1,
                    \"title\": \"Board\",
                    \"closed\": false,
                    \"url\": \"https://github.com/users/roaur/projects/1\",
                    \"items\": {
                      \"nodes\": [{
                        \"isArchived\": false,
                        \"fieldValueByName\": { \"name\": \"In Progress\" },
                        \"content\": {
                          \"__typename\": \"Issue\",
                          \"number\": 15,
                          \"title\": \"Auth\",
                          \"body\": \"- [x] Step 1\\n- [ ] Step 2\",
                          \"url\": \"https://github.com/roaur/app/issues/15\",
                          \"state\": \"OPEN\",
                          \"labels\": { \"nodes\": [{ \"name\": \"backend\" }] },
                          \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                          \"closedByPullRequestsReferences\": {
                            \"nodes\": [{
                              \"number\": 55,
                              \"title\": \"Add auth\",
                              \"url\": \"https://github.com/roaur/app/pull/55\",
                              \"body\": \"Closes #15\",
                              \"state\": \"OPEN\",
                              \"isDraft\": false,
                              \"mergeable\": \"MERGEABLE\",
                              \"reviewDecision\": \"APPROVED\",
                              \"baseRefName\": \"main\",
                              \"headRefName\": \"gh-15/auth\",
                              \"additions\": 210,
                              \"deletions\": 35,
                              \"changedFiles\": 6,
                              \"updatedAt\": \"2026-12-02T12:00:00Z\",
                              \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                            }]
                          },
                          \"timelineItems\": { \"nodes\": [] }
                        }
                      }]
                    }
                  }]
                }
              },
              \"recentPRs\": { \"nodes\": [] }
            }
          }")
         (res (forge-cp-github-parse-response json))
         (tkt (car (plist-get res :board-tickets)))
         (cr (car (plist-get res :prs))))
    (should (= (forge-cp-ticket-checklist-done tkt) 1))
    (should (= (forge-cp-ticket-checklist-total tkt) 2))
    (should (equal (forge-cp-ticket-labels tkt) '("backend")))
    (should (= (forge-cp-cr-additions cr) 210))
    (should (= (forge-cp-cr-deletions cr) 35))
    (should (= (forge-cp-cr-changed-files cr) 6))
    (should (equal (forge-cp-cr-base-branch cr) "main"))
    (should (equal (forge-cp-cr-updated-at cr) "2026-12-02T12:00:00Z"))))

;;;; Phase 2: Git & GitHub Tier-2 Parsers, Lazy Cache & Expandable Sections

(ert-deftest forge-cp-test-git-diff-and-commit-parsers ()
  (should (equal (forge-cp-git-parse-shortstat
                  " 4 files changed, 190 insertions(+), 24 deletions(-)\n")
                 '(:changed-files 4 :additions 190 :deletions 24)))
  (should (equal (forge-cp-git-parse-shortstat " 1 file changed, 12 deletions(-)\n")
                 '(:changed-files 1 :additions 0 :deletions 12)))
  (let* ((dirty-info (forge-cp-git-parse-porcelain-v1-dirty
                      " M src/a.rs\n?? src/new.rs\n"))
         (dirty-map (plist-get dirty-info :dirty-paths))
         (files (forge-cp-git-parse-numstat-and-status
                 "120\t18\tsrc/a.rs\n10\t2\tsrc/{old => renamed}.rs\n-\t-\timg/logo.png\n"
                 "M\tsrc/a.rs\nR100\tsrc/old.rs\tsrc/renamed.rs\nA\timg/logo.png\n"
                 dirty-map))
         (commits (forge-cp-git-parse-commit-log
                   (concat "abcdef123456" "\x1f" "abcdef1" "\x1f" "1796230000" "\x1f" "Roman" "\x1f" "Fix auth retry\n"))))
    (should (equal (plist-get dirty-info :untracked-paths) '("src/new.rs")))
    (should (= (length files) 3))
    (should (eq (forge-cp-file-change-dirty (nth 0 files)) t))
    (should (= (forge-cp-file-change-additions (nth 0 files)) 120))
    (should (eq (forge-cp-file-change-status (nth 1 files)) 'renamed))
    (should (equal (forge-cp-file-change-path (nth 1 files)) "src/renamed.rs"))
    (should (equal (forge-cp-file-change-old-path (nth 1 files)) "src/old.rs"))
    (should (eq (forge-cp-file-change-status (nth 2 files)) 'added))
    (should (= (length commits) 1))
    (should (equal (forge-cp-commit-short-sha (car commits)) "abcdef1"))
    (should (equal (forge-cp-commit-subject (car commits)) "Fix auth retry"))))

(ert-deftest forge-cp-test-github-pr-files-and-details-parsers ()
  (let ((files (forge-cp-github-parse-pr-files-json
                "[{\"filename\":\"src/app.rs\",\"status\":\"modified\",\"additions\":12,\"deletions\":3,\"patch\":\"@@ -1,2 +1,4 @@\\n+ok\"}]")))
    (should (= (length files) 1))
    (should (equal (forge-cp-file-change-path (car files)) "src/app.rs"))
    (should (eq (forge-cp-file-change-status (car files)) 'modified))
    (should (string-match-p "\\+ok" (forge-cp-file-change-patch (car files)))))
  (let* ((pr-json
          "{
            \"data\": {
              \"repository\": {
                \"pullRequest\": {
                  \"title\": \"PR Title\",
                  \"body\": \"Body text\",
                  \"baseRefName\": \"main\",
                  \"headRefName\": \"gh-1/fix\",
                  \"updatedAt\": \"2026-12-02T12:00:00Z\",
                  \"author\": { \"login\": \"roaur\" },
                  \"labels\": { \"nodes\": [{ \"name\": \"bug\" }] },
                  \"reviewRequests\": { \"nodes\": [{ \"requestedReviewer\": { \"login\": \"alice\" } }] },
                  \"comments\": { \"nodes\": [{ \"id\": \"IC_1\", \"author\": { \"login\": \"bob\" }, \"body\": \"LGTM\", \"createdAt\": \"2026-12-02T11:00:00Z\", \"url\": \"https://gh/c1\" }] },
                  \"reviewThreads\": {
                    \"nodes\": [{
                      \"id\": \"PRRT_1\",
                      \"isResolved\": false,
                      \"isOutdated\": false,
                      \"path\": \"src/app.rs\",
                      \"line\": 42,
                      \"originalLine\": 42,
                      \"diffHunk\": \"@@ -40,3 +40,4 @@\\n+let x = 1;\",
                      \"comments\": { \"nodes\": [{ \"id\": \"PRRC_1\", \"author\": { \"login\": \"alice\" }, \"body\": \"Rename x\", \"createdAt\": \"2026-12-02T11:30:00Z\", \"url\": \"https://gh/t1\" }] }
                    }]
                  },
                  \"commits\": {
                    \"nodes\": [{
                      \"commit\": {
                        \"oid\": \"1234567890\",
                        \"abbreviatedOid\": \"1234567\",
                        \"committedDate\": \"2026-12-02T10:00:00Z\",
                        \"messageHeadline\": \"Initial fix\",
                        \"url\": \"https://gh/commit/1234567\",
                        \"author\": { \"name\": \"Roman\", \"user\": { \"login\": \"roaur\" } }
                      }
                    }]
                  }
                }
              }
            }
          }")
         (res (forge-cp-github-parse-pr-details-response pr-json)))
    (should (plist-get res :ok))
    (should (equal (plist-get res :reviewers) '("alice")))
    (should (= (length (plist-get res :threads)) 1))
    (should (equal (forge-cp-review-thread-id (car (plist-get res :threads))) "PRRT_1"))
    (should (= (forge-cp-review-thread-line (car (plist-get res :threads))) 42))
    (should (= (length (plist-get res :commits)) 1))
    (should (equal (forge-cp-commit-subject (car (plist-get res :commits))) "Initial fix"))))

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

;;;; Phase 3: Right-Pane Inspector, Follow-Mode Guard & Compose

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

;;;; Phase 4: Cross-Repo Open Issues, Quick-Create & Antigravity Dispatch

(ert-deftest forge-cp-test-github-open-issues-query-and-parser ()
  (let ((q (forge-cp-github-build-open-issues-query
            '("roaur/app" "roaur/infra" "roaur/app" "invalid-no-slash") 20)))
    (should (stringp q))
    (should (string-match-p "r0: repository(owner: \"roaur\", name: \"app\")" q))
    (should (string-match-p "r1: repository(owner: \"roaur\", name: \"infra\")" q))
    (should-not (string-match-p "r2:" q))
    (should (string-match-p "first: 20" q)))
  (let* ((json
          "{
            \"data\": {
              \"r0\": {
                \"issues\": {
                  \"nodes\": [{
                    \"number\": 10,
                    \"title\": \"Older issue\",
                    \"body\": \"Body A\",
                    \"url\": \"https://github.com/roaur/app/issues/10\",
                    \"updatedAt\": \"2026-12-01T10:00:00Z\",
                    \"labels\": { \"nodes\": [{ \"name\": \"bug\" }] },
                    \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                  }]
                }
              },
              \"r1\": {
                \"issues\": {
                  \"nodes\": [{
                    \"number\": 42,
                    \"title\": \"Newer issue\",
                    \"body\": \"Body B\",
                    \"url\": \"https://github.com/roaur/infra/issues/42\",
                    \"updatedAt\": \"2026-12-02T15:00:00Z\",
                    \"labels\": { \"nodes\": [{ \"name\": \"ops\" }] },
                    \"repository\": { \"nameWithOwner\": \"roaur/infra\" }
                  }]
                }
              }
            }
          }")
         (res (forge-cp-github-parse-open-issues-response json))
         (issues (plist-get res :issues)))
    (should (plist-get res :ok))
    (should (= (length issues) 2))
    (should (equal (forge-cp-ticket-id (nth 0 issues)) "roaur/infra#42"))
    (should (equal (forge-cp-ticket-id (nth 1 issues)) "roaur/app#10"))
    (should (equal (forge-cp-ticket-labels (nth 0 issues)) '("ops"))))
  (let ((created (forge-cp-github-parse-created-issue-url
                  "https://github.com/roaur/app/issues/99\n"
                  "roaur/app" "Add caching" "- [ ] Step 1")))
    (should created)
    (should (equal (forge-cp-ticket-id created) "roaur/app#99"))
    (should (= (forge-cp-ticket-number created) 99))
    (should (= (forge-cp-ticket-checklist-total created) 1))))

(ert-deftest forge-cp-test-agy-path-and-project-resolution ()
  (should (equal (forge-cp-agy-wsl-to-windows-path "/mnt/c/Users/roman/git/worktrees/app/gh-12-fix")
                 "C:\\Users\\roman\\git\\worktrees\\app\\gh-12-fix"))
  (let ((process-environment (cons "WSL_DISTRO_NAME=Ubuntu-26.04" process-environment)))
    (should (equal (forge-cp-agy-wsl-to-windows-path "/home/roman/.config/doom")
                   "\\\\wsl.localhost\\Ubuntu-26.04\\home\\roman\\.config\\doom")))
  (should (equal (forge-cp-agy-folder-uri-to-wsl-path
                  "file:///c%3A/Users/roman/git/ant-ha-bridge")
                 "/mnt/c/users/roman/git/ant-ha-bridge"))
  (should (equal (forge-cp-agy-folder-uri-to-wsl-path
                  "file://wsl.localhost/Ubuntu-26.04/home/roman/.config/doom")
                 "/home/roman/.config/doom"))
  (let ((projects (list (list :id "proj-app" :name "ant-ha-bridge"
                              :paths '("/mnt/c/users/roman/git/ant-ha-bridge"))
                        (list :id "proj-git" :name "git"
                              :paths '("/mnt/c/users/roman/git")))))
    ;; Exact match
    (let ((exact (forge-cp-agy-resolve-project "/mnt/c/Users/roman/git/ant-ha-bridge" projects)))
      (should (equal (plist-get exact :project-id) "proj-app"))
      (should-not (plist-get exact :fallback-p)))
    ;; Umbrella fallback for unregistered repo under C:\Users\roman\git
    (let ((umbrella (forge-cp-agy-resolve-project "/mnt/c/Users/roman/git/deepseek-harness" projects)))
      (should (equal (plist-get umbrella :project-id) "proj-git"))
      (should (plist-get umbrella :fallback-p))
      (should (string-match-p "umbrella project" (plist-get umbrella :note))))
    ;; Project-less fallback for ~/git repo
    (let ((none (forge-cp-agy-resolve-project "/home/roman/git/intervals-coach" projects)))
      (should (null (plist-get none :project-id)))
      (should (plist-get none :fallback-p)))))

(ert-deftest forge-cp-test-agy-prompt-builder-and-models ()
  (should (equal (forge-cp-agy-model-id-for-label "Neon (High)") "gemini-4-neon-high"))
  (should (equal (forge-cp-agy-model-id-for-label "Neon (Extra)") "gemini-4-neon-xhigh"))
  (should (equal (forge-cp-agy-model-id-for-label "Carbon (High)") "gemini-4-carbon-high"))
  (let* ((tkt (forge-cp-ticket-create
               :id "roaur/app#7" :short-id "app#7" :repo "roaur/app" :number 7
               :title "Add retry jitter" :url "https://github.com/roaur/app/issues/7"
               :body "Please add jitter." :labels '("reliability")))
         (cm (forge-cp-comment-create :author "alice" :body "Cap delay at 30s"))
         (prompt-plan (forge-cp-agy-build-prompt
                       tkt
                       :mode 'plan
                       :worktree-path "/mnt/c/Users/roman/git/worktrees/app/gh-7-jitter"
                       :base-repo-path "/mnt/c/Users/roman/git/app"
                       :branch "gh-7/jitter"
                       :comments (list cm)))
         (prompt-grill (forge-cp-agy-build-prompt
                        tkt
                        :mode 'grill
                        :worktree-path nil
                        :base-repo-path "/mnt/c/Users/roman/git/app")))
    (should (string-prefix-p "/plan Work on GitHub issue roaur/app#7" prompt-plan))
    (should (string-match-p "C:\\\\Users\\\\roman\\\\git\\\\worktrees\\\\app\\\\gh-7-jitter" prompt-plan))
    (should (string-match-p "gh-7/jitter" prompt-plan))
    (should (string-match-p "Cap delay at 30s" prompt-plan))
    (should (string-match-p "do \\*\\*not\\*\\* push" prompt-plan))
    (should (string-prefix-p "/grill-me Interview me" prompt-grill))
    (should (string-match-p "No dedicated worktree was created yet" prompt-grill))))

(ert-deftest forge-cp-test-agy-dispatch-pipeline-and-serialization ()
  (let* ((dispatched-payload nil)
         (dispatch-count 0)
         (wt-created-args nil)
         (tkt (forge-cp-ticket-create
               :id "roaur/app#15" :short-id "app#15" :repo "roaur/app" :number 15
               :title "Fix metrics" :url "https://github.com/roaur/app/issues/15"
               :body "Initial body"))
         (session (list :ticket tkt
                        :repo "roaur/app"
                        :base-repo-path "/mnt/c/Users/roman/git/app"
                        :existing-worktree-path nil
                        :existing-branch nil
                        :use-worktree t
                        :branch-slug "fix-metrics"
                        :mode 'plan
                        :model-label "Neon (High)"
                        :include-comments t
                        :project-info (list :project-id "proj-app"
                                            :project-name "app"
                                            :fallback-p nil
                                            :note nil)))
         (forge-cp-agy-create-worktree-fn
          (lambda (base branch remote-p cb)
            (setq wt-created-args (list base branch remote-p))
            (funcall cb t "/mnt/c/Users/roman/git/worktrees/app/gh-15-fix-metrics")))
         (forge-cp-agy-fetch-issue-details-fn
          (lambda (_repo _num cb)
            (funcall cb (list :ok t
                              :body "Full issue body"
                              :labels '("metrics")
                              :comments (list (forge-cp-comment-create
                                               :author "bob" :body "Check prod logs"))))))
         (forge-cp-agy-dispatch-fn
          (lambda (payload cb)
            (setq dispatch-count (1+ dispatch-count)
                  dispatched-payload payload)
            (funcall cb t (list :conversation-id "conv-12345678")))))
    (forge-cp-agy--execute-dispatch session nil)
    (should (= dispatch-count 1))
    (should (equal wt-created-args
                   '("/mnt/c/Users/roman/git/app" "gh-15/fix-metrics" nil)))
    (should dispatched-payload)
    (should (equal (plist-get dispatched-payload :project-id) "proj-app"))
    (should (equal (plist-get dispatched-payload :model) "gemini-4-neon-high"))
    (should (equal (plist-get dispatched-payload :worktree-path)
                   "/mnt/c/Users/roman/git/worktrees/app/gh-15-fix-metrics"))
    (should (string-match-p "Check prod logs" (plist-get dispatched-payload :prompt)))
    (let* ((json-str (forge-cp-agy-serialize-request
                      (plist-put (copy-sequence dispatched-payload) :request-id "req-1")))
           (parsed (json-parse-string json-str :object-type 'alist :array-type 'list)))
      (should (equal (alist-get 'requestId parsed) "req-1"))
      (should (equal (alist-get 'projectId parsed) "proj-app"))
      (should (equal (alist-get 'model parsed) "gemini-4-neon-high"))
      (should (equal (alist-get 'worktreePath parsed)
                     "/mnt/c/Users/roman/git/worktrees/app/gh-15-fix-metrics"))
      (should (equal (alist-get 'tags parsed) '("forge-cp"))))))

(ert-deftest forge-cp-test-agy-worktree-repo-and-branch-scoping ()
  "Antigravity dispatch must scope worktree lookup to target repo and CR branch."
  (let* ((tmp-root (make-temp-file "forge-cp-agy-wt-test-" t))
         (dir-ha (expand-file-name "ha-collector-gh-1" tmp-root))
         (dir-infra (expand-file-name "homelab-infra-ws-1" tmp-root))
         (dir-repoless (expand-file-name "repoless-gh-1" tmp-root))
         (dir-app-p1 (expand-file-name "app-gh-12-part-1" tmp-root))
         (dir-forge-cp (expand-file-name "forge-cp-gh-9" tmp-root))
         (forge-cp-tracker-repo nil))
    (unwind-protect
        (progn
          (dolist (d (list dir-ha dir-infra dir-repoless dir-app-p1 dir-forge-cp))
            (make-directory d t))
          (let* ((wt-ha (forge-cp-worktree-create
                         :repo "roaur/ha-collector" :repo-root "/tmp/ha-collector"
                         :branch "gh-1/collector-fix" :path dir-ha))
                 (wt-repoless (forge-cp-worktree-create
                               :repo nil :repo-root "/tmp/local-only"
                               :branch "gh-1/local-experiment" :path dir-repoless))
                 (wt-infra (forge-cp-worktree-create
                            :repo "roaur/homelab-infra" :repo-root "/tmp/homelab-infra"
                            :branch "wordstream-1/podman" :path dir-infra))
                 (wt-app-p1 (forge-cp-worktree-create
                             :repo "roaur/app" :repo-root "/tmp/app"
                             :branch "gh-12/part-1" :path dir-app-p1))
                 (wt-forge-cp (forge-cp-worktree-create
                               :repo "roaur/forge-cp" :repo-root "/tmp/forge-cp"
                               :branch "gh-9/agy-worktree-repo-match" :path dir-forge-cp))
                 (cached (list wt-ha wt-repoless wt-infra wt-app-p1 wt-forge-cp))
                 ;; 1. Same issue #1 in another repo + repo-less gh-1 worktree
                 (tkt-fcp-1 (forge-cp-ticket-create
                             :id "roaur/forge-cp#1" :short-id "forge-cp#1"
                             :repo "roaur/forge-cp" :number 1
                             :title "Project v2 mutations"))
                 ;; 2. Multi-repo Story with cross-repo CR in homelab-infra
                 (cr-infra (forge-cp-cr-create
                            :forge 'github :ticket-id "roaur/wordstream#1"
                            :repo "roaur/homelab-infra" :number 5
                            :title "Podman unit" :status 'open
                            :branch "wordstream-1/podman" :worktree wt-infra))
                 (tkt-ws-1 (forge-cp-ticket-create
                            :id "roaur/wordstream#1" :short-id "wordstream#1"
                            :repo "roaur/wordstream" :number 1
                            :title "Containerize wordstream"
                            :crs (list cr-infra)))
                 ;; 3. Sibling CRs in the same repo (one checked out, one remote-only)
                 (cr-app-p1 (forge-cp-cr-create
                             :forge 'github :ticket-id "roaur/app#12"
                             :repo "roaur/app" :number 101
                             :title "Part 1" :status 'open
                             :branch "gh-12/part-1" :worktree wt-app-p1))
                 (cr-app-p2 (forge-cp-cr-create
                             :forge 'github :ticket-id "roaur/app#12"
                             :repo "roaur/app" :number 102
                             :title "Part 2" :status 'open
                             :branch "gh-12/part-2" :worktree nil))
                 (tkt-app-12 (forge-cp-ticket-create
                              :id "roaur/app#12" :short-id "app#12"
                              :repo "roaur/app" :number 12
                              :title "Two-part feature"
                              :crs (list cr-app-p1 cr-app-p2)))
                 ;; 4. Valid same-repo match via cached worktrees
                 (tkt-fcp-9 (forge-cp-ticket-create
                             :id "roaur/forge-cp#9" :short-id "forge-cp#9"
                             :repo "roaur/forge-cp" :number 9
                             :title "Scope worktree lookup")))
            ;; 1. Must NOT attach ha-collector or repo-less gh-1 worktree to roaur/forge-cp#1
            (should (null (forge-cp-agy--find-existing-worktree
                           tkt-fcp-1 nil "roaur/forge-cp" cached)))
            ;; 2a. Multi-repo Story row (target roaur/wordstream) must NOT attach homelab-infra's worktree
            (should (null (forge-cp-agy--find-existing-worktree
                           tkt-ws-1 nil "roaur/wordstream" cached)))
            ;; 2b. Dispatching directly from homelab-infra CR row DOES reuse homelab-infra's worktree
            (should (equal (forge-cp-agy--find-existing-worktree
                            tkt-ws-1 cr-infra "roaur/homelab-infra" cached)
                           (cons dir-infra "wordstream-1/podman")))
            ;; 3a. Sibling CR #102 (unchecked-out branch gh-12/part-2) must NOT hijack #101's worktree
            (should (null (forge-cp-agy--find-existing-worktree
                           tkt-app-12 cr-app-p2 "roaur/app" cached)))
            ;; 3b. CR #101 and Story row (cr=nil) DO reuse gh-12/part-1
            (should (equal (forge-cp-agy--find-existing-worktree
                            tkt-app-12 cr-app-p1 "roaur/app" cached)
                           (cons dir-app-p1 "gh-12/part-1")))
            (should (equal (forge-cp-agy--find-existing-worktree
                            tkt-app-12 nil "roaur/app" cached)
                           (cons dir-app-p1 "gh-12/part-1")))
            ;; 4. Valid same-repo cached worktree for roaur/forge-cp#9 IS reused
            (should (equal (forge-cp-agy--find-existing-worktree
                            tkt-fcp-9 nil "roaur/forge-cp" cached)
                           (cons dir-forge-cp "gh-9/agy-worktree-repo-match")))
            ;; 5. build-session & execute-dispatch for unchecked-out CR #102 check out PR branch remotely,
            ;;    and cross-repo CR dispatch fetches comments from the Issue's repo (not CR's repo).
            (cl-letf (((symbol-function 'forge-cp-agy--cached-worktrees) (lambda () cached))
                      ((symbol-function 'forge-cp-git-list-base-repos)
                       (lambda (&optional _)
                         '(("roaur/app" . "/tmp/app")
                           ("roaur/wordstream" . "/tmp/wordstream")
                           ("roaur/homelab-infra" . "/tmp/homelab-infra"))))
                      ((symbol-function 'forge-cp-agy-resolve-project)
                       (lambda (p &optional _)
                         (list :project-id (concat "proj:" (file-name-nondirectory (or p "")))
                               :project-name (file-name-nondirectory (or p ""))
                               :fallback-p nil :note nil))))
              (let* ((sess-ws (forge-cp-agy--build-session tkt-ws-1 nil))
                     (sess-infra (forge-cp-agy--build-session tkt-ws-1 cr-infra))
                     (sess-p2 (forge-cp-agy--build-session tkt-app-12 cr-app-p2))
                     (wt-args nil)
                     (details-repo nil)
                     (forge-cp-agy-create-worktree-fn
                      (lambda (base br remote-p cb)
                        (setq wt-args (list base br remote-p))
                        (funcall cb t "/tmp/wt/app/gh-12-part-2")))
                     (forge-cp-agy-fetch-issue-details-fn
                      (lambda (r _num cb)
                        (setq details-repo r)
                        (funcall cb (list :ok t :body "body" :labels nil :comments nil))))
                     (forge-cp-agy-dispatch-fn
                      (lambda (_payload cb)
                        (funcall cb t (list :conversation-id "conv-ok")))))
                ;; Multi-repo Story session uses wordstream base repo with no mismatched worktree
                (should (equal (plist-get sess-ws :repo) "roaur/wordstream"))
                (should (null (plist-get sess-ws :existing-worktree-path)))
                ;; Cross-repo CR session uses homelab-infra worktree AND fetches comments from wordstream
                (should (equal (plist-get sess-infra :repo) "roaur/homelab-infra"))
                (should (equal (plist-get sess-infra :existing-worktree-path) dir-infra))
                (forge-cp-agy--execute-dispatch sess-infra nil)
                (should (equal details-repo "roaur/wordstream"))
                ;; Unchecked-out PR #102 session checks out remote branch gh-12/part-2
                (should (null (plist-get sess-p2 :existing-worktree-path)))
                (should (equal (plist-get sess-p2 :checkout-branch) "gh-12/part-2"))
                (should (eq (plist-get sess-p2 :existing-remote-p) t))
                (should (equal (forge-cp-agy--session-target-branch sess-p2) "gh-12/part-2"))
                (forge-cp-agy--execute-dispatch sess-p2 nil)
                (should (equal wt-args '("/tmp/app" "gh-12/part-2" t)))))))
      (delete-directory tmp-root t))))

;;;; Dedicated Doom Workspace Integration

(defvar persp-mode)
(defvar +workspace--last)
(defvar +workspaces-main)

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

;;;; Phase 1a: Project v2 Write Mutations, Scope Handling & In-Place Issue Triage

(ert-deftest forge-cp-test-project-v2-metadata-query-and-parsing ()
  ;; Query requests Project v2 id, Status field options, item id, and Issue id.
  (let ((q (forge-cp-github--build-graphql-query 2)))
    (should (string-match-p "field(name: \"Status\")" q))
    (should (string-match-p "ProjectV2SingleSelectField" q))
    (should (string-match-p "options" q))
    (should (string-match-p "optionId" q)))
  (let* ((json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectsV2\": {
                  \"nodes\": [{
                    \"id\": \"PVT_kwHO123\",
                    \"number\": 1,
                    \"title\": \"Roadmap\",
                    \"closed\": false,
                    \"url\": \"https://github.com/users/roaur/projects/1\",
                    \"field\": {
                      \"id\": \"PVTSSF_status\",
                      \"name\": \"Status\",
                      \"options\": [
                        { \"id\": \"opt_todo\", \"name\": \"Todo\" },
                        { \"id\": \"opt_ip\",   \"name\": \"In Progress\" },
                        { \"id\": \"opt_done\", \"name\": \"Done\" }
                      ]
                    },
                    \"items\": {
                      \"nodes\": [{
                        \"id\": \"PVTI_item1\",
                        \"isArchived\": false,
                        \"fieldValueByName\": { \"name\": \"Todo\", \"optionId\": \"opt_todo\" },
                        \"content\": {
                          \"__typename\": \"Issue\",
                          \"id\": \"I_kwDOissue1\",
                          \"number\": 1,
                          \"title\": \"Phase 1a\",
                          \"body\": \"- [ ] Task A\",
                          \"url\": \"https://github.com/roaur/forge-cp/issues/1\",
                          \"state\": \"OPEN\",
                          \"labels\": { \"nodes\": [{ \"name\": \"enhancement\" }] },
                          \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" },
                          \"closedByPullRequestsReferences\": { \"nodes\": [] },
                          \"timelineItems\": { \"nodes\": [] }
                        }
                      }]
                    }
                  }]
                }
              },
              \"recentPRs\": {
                \"nodes\": [{
                  \"number\": 9,
                  \"title\": \"Offboard PR\",
                  \"url\": \"https://github.com/roaur/app/pull/9\",
                  \"body\": \"Closes #5\",
                  \"state\": \"OPEN\",
                  \"isDraft\": false,
                  \"mergeable\": \"MERGEABLE\",
                  \"reviewDecision\": null,
                  \"headRefName\": \"gh-5/work\",
                  \"repository\": { \"nameWithOwner\": \"roaur/app\" },
                  \"commits\": { \"nodes\": [] },
                  \"closingIssuesReferences\": {
                    \"nodes\": [{
                      \"id\": \"I_kwDOoff5\",
                      \"number\": 5,
                      \"title\": \"Offboard issue\",
                      \"body\": \"\",
                      \"url\": \"https://github.com/roaur/app/issues/5\",
                      \"state\": \"OPEN\",
                      \"labels\": { \"nodes\": [] },
                      \"repository\": { \"nameWithOwner\": \"roaur/app\" }
                    }]
                  }
                }]
              }
            }
          }")
         (res (forge-cp-github-parse-response json))
         (tkt (car (plist-get res :board-tickets)))
         (off-tkt (car (plist-get res :issue-metadata))))
    (should (null (plist-get res :error)))
    (should (equal (plist-get res :project-id) "PVT_kwHO123"))
    (should (equal (plist-get res :status-field-id) "PVTSSF_status"))
    (should (equal (plist-get res :status-options)
                   '(("Todo" . "opt_todo")
                     ("In Progress" . "opt_ip")
                     ("Done" . "opt_done"))))
    (should (equal (forge-cp-ticket-project-item-id tkt) "PVTI_item1"))
    (should (equal (forge-cp-ticket-node-id tkt) "I_kwDOissue1"))
    (should (equal (forge-cp-ticket-state tkt) "OPEN"))
    (should (equal (forge-cp-ticket-node-id off-tkt) "I_kwDOoff5"))
    ;; Cache update preserves project metadata across transient GitHub errors.
    (let* ((cache1 (forge-cp--update-cache-from-sync nil res nil "10:00:00"))
           (cache2 (forge-cp--update-cache-from-sync
                    cache1 (list :error "rate limit") nil "10:01:00")))
      (should (equal (plist-get cache1 :project-id) "PVT_kwHO123"))
      (should (equal (plist-get cache2 :project-id) "PVT_kwHO123"))
      (should (equal (plist-get cache2 :status-field-id) "PVTSSF_status"))
      (should (equal (plist-get cache2 :status-options)
                     (plist-get res :status-options))))))

(ert-deftest forge-cp-test-project-v2-mutation-payloads-and-cli-args ()
  ;; addProjectV2ItemById JSON payload
  (let* ((raw (forge-cp-github-build-add-project-item-payload "PVT_1" "I_99"))
         (parsed (json-parse-string raw :object-type 'alist :array-type 'list))
         (vars (alist-get 'variables parsed)))
    (should (string-match-p "addProjectV2ItemById" (alist-get 'query parsed)))
    (should (equal (alist-get 'projectId vars) "PVT_1"))
    (should (equal (alist-get 'contentId vars) "I_99")))
  ;; updateProjectV2ItemFieldValue JSON payload
  (let* ((raw (forge-cp-github-build-update-status-payload
               "PVT_1" "PVTI_2" "PVTSSF_3" "opt_ip"))
         (parsed (json-parse-string raw :object-type 'alist :array-type 'list))
         (vars (alist-get 'variables parsed)))
    (should (string-match-p "updateProjectV2ItemFieldValue" (alist-get 'query parsed)))
    (should (string-match-p "singleSelectOptionId" (alist-get 'query parsed)))
    (should (equal (alist-get 'projectId vars) "PVT_1"))
    (should (equal (alist-get 'itemId vars) "PVTI_2"))
    (should (equal (alist-get 'fieldId vars) "PVTSSF_3"))
    (should (equal (alist-get 'optionId vars) "opt_ip")))
  ;; gh issue edit args
  (should (equal (forge-cp-github-build-issue-edit-args
                  "roaur/forge-cp" 1
                  :title "Updated title"
                  :body-stdin-p t
                  :add-labels '("enhancement" "p1")
                  :remove-labels '("wontfix"))
                 '("issue" "edit" "1" "--repo" "roaur/forge-cp"
                   "--title" "Updated title"
                   "--body-file" "-"
                   "--add-label" "enhancement" "--add-label" "p1"
                   "--remove-label" "wontfix")))
  ;; gh issue close / reopen args
  (should (equal (forge-cp-github-build-issue-state-args "roaur/forge-cp" 1 'closed "completed")
                 '("issue" "close" "1" "--repo" "roaur/forge-cp" "--reason" "completed")))
  (should (equal (forge-cp-github-build-issue-state-args "roaur/forge-cp" 1 'open)
                 '("issue" "reopen" "1" "--repo" "roaur/forge-cp"))))

(ert-deftest forge-cp-test-project-scope-error-detection-and-notice ()
  ;; GraphQL INSUFFICIENT_SCOPES error -> actionable gh auth refresh notice
  (let* ((out "{\"errors\":[{\"type\":\"INSUFFICIENT_SCOPES\",\"message\":\"Your token has not been granted the required scopes (project).\"}]}")
         (res (forge-cp-github-parse-mutation-response 1 out "")))
    (should-not (plist-get res :ok))
    (should (plist-get res :scope-error-p))
    (should (string-match-p "gh auth refresh -s project" (plist-get res :error))))
  ;; Stderr scope error fallback
  (let ((res (forge-cp-github-parse-mutation-response
              1 "" "gh: INSUFFICIENT_SCOPES: run gh auth refresh -s project")))
    (should-not (plist-get res :ok))
    (should (plist-get res :scope-error-p))
    (should (string-match-p "gh auth refresh -s project" (plist-get res :error))))
  ;; Non-scope GraphQL error
  (let ((res (forge-cp-github-parse-mutation-response
              1 "{\"errors\":[{\"type\":\"NOT_FOUND\",\"message\":\"Item not found\"}]}" "")))
    (should-not (plist-get res :ok))
    (should-not (plist-get res :scope-error-p))
    (should (equal (plist-get res :error) "Item not found")))
  ;; Transition reverts optimistic status and surfaces non-fatal notice on scope failure.
  (let* ((notice-shown nil)
         (patches nil)
         (tkt (forge-cp-ticket-create :id "roaur/forge-cp#1" :short-id "forge-cp#1"
                                      :repo "roaur/forge-cp" :number 1 :title "Phase 1a"
                                      :board-status "Todo" :project-item-id "PVTI_1"
                                      :node-id "I_1"))
         (forge-cp-ui-project-meta-fn
          (lambda () (list :project-id "PVT_1"
                           :status-field-id "PVTSSF_1"
                           :status-options '(("Todo" . "opt_todo")
                                             ("In Progress" . "opt_ip")
                                             ("Done" . "opt_done")))))
         (forge-cp-ui-set-notice-fn (lambda (n) (setq notice-shown n)))
         (forge-cp-ui-update-ticket-fn
          (lambda (_tid patch &optional _fb) (push patch patches)))
         (forge-cp-ui-refresh-fn nil)
         (forge-cp-ui-update-project-status-fn
          (lambda (_p _i _f _o cb)
            (funcall cb (list :ok nil
                              :error forge-cp-github--project-scope-notice
                              :scope-error-p t)))))
    (forge-cp-ui-transition-ticket-status tkt "In Progress")
    (should (string-match-p "gh auth refresh -s project" notice-shown))
    ;; First patch optimistic -> "In Progress", second patch rollback -> "Todo"
    (should (= (length patches) 2))
    (should (equal (plist-get (nth 1 patches) :board-status) "In Progress"))
    (should (equal (plist-get (nth 0 patches) :board-status) "Todo"))))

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

(ert-deftest forge-cp-test-auto-transition-on-dispatch ()
  (let* ((transitions nil)
         (tkt-todo (forge-cp-ticket-create :id "roaur/app#7" :short-id "app#7"
                                           :repo "roaur/app" :number 7 :title "Todo item"
                                           :board-status "Todo" :project-item-id "PVTI_7"))
         (tkt-ip (forge-cp-ticket-create :id "roaur/app#8" :short-id "app#8"
                                         :repo "roaur/app" :number 8 :title "IP item"
                                         :board-status "In Progress" :project-item-id "PVTI_8"))
         (forge-cp-ui-project-meta-fn
          (lambda () (list :project-id "PVT_1"
                           :status-field-id "PVTSSF_1"
                           :status-options '(("Todo" . "opt_todo")
                                             ("In Progress" . "opt_ip")))))
         (forge-cp-ui-update-ticket-fn nil)
         (forge-cp-ui-refresh-fn nil)
         (forge-cp-ui-update-project-status-fn
          (lambda (_p iid _f oid cb)
            (push (cons iid oid) transitions)
            (funcall cb (list :ok t)))))
    ;; Enabled: Todo transitions, In Progress does not.
    (let ((forge-cp-auto-transition-on-dispatch t))
      (should (forge-cp-ui-maybe-auto-transition-ticket tkt-todo))
      (should-not (forge-cp-ui-maybe-auto-transition-ticket tkt-ip))
      (should (equal transitions '(("PVTI_7" . "opt_ip")))))
    ;; Disabled: does not transition.
    (setq transitions nil)
    (let ((forge-cp-auto-transition-on-dispatch nil))
      (should-not (forge-cp-ui-maybe-auto-transition-ticket tkt-todo))
      (should (null transitions)))
    ;; End-to-end: Antigravity dispatch triggers Todo -> In Progress auto-transition.
    (setq transitions nil)
    (let* ((forge-cp-auto-transition-on-dispatch t)
           (session (list :ticket tkt-todo
                          :repo "roaur/app"
                          :base-repo-path nil
                          :existing-worktree-path nil
                          :existing-branch nil
                          :use-worktree nil
                          :branch-slug "todo-item"
                          :mode 'plan
                          :model-label "Neon (High)"
                          :include-comments nil
                          :project-info nil))
           (forge-cp-agy-dispatch-fn
            (lambda (_payload cb)
              (funcall cb t (list :conversation-id "conv-auto-1")))))
      (forge-cp-agy--execute-dispatch session nil)
      (should (equal transitions '(("PVTI_7" . "opt_ip")))))
    ;; Backlog & Ready also auto-transition, and fall back to "Active" column.
    (let ((tkt-backlog (forge-cp-ticket-create :id "roaur/app#9" :short-id "app#9"
                                               :repo "roaur/app" :number 9 :title "Backlog item"
                                               :board-status "Backlog" :project-item-id "PVTI_9"))
          (tkt-ready (forge-cp-ticket-create :id "roaur/app#10" :short-id "app#10"
                                             :repo "roaur/app" :number 10 :title "Ready item"
                                             :board-status "Ready" :project-item-id "PVTI_10"))
          (forge-cp-auto-transition-on-dispatch t)
          (forge-cp-ui-project-meta-fn
           (lambda () (list :project-id "PVT_1"
                            :status-field-id "PVTSSF_1"
                            :status-options '(("Backlog" . "opt_bl")
                                              ("Ready" . "opt_rd")
                                              ("Active" . "opt_act")
                                              ("Done" . "opt_done"))))))
      (setq transitions nil)
      (should (forge-cp-ui-maybe-auto-transition-ticket tkt-backlog))
      (should (forge-cp-ui-maybe-auto-transition-ticket tkt-ready))
      (should (equal (nreverse transitions)
                     '(("PVTI_9" . "opt_act")
                       ("PVTI_10" . "opt_act")))))))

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

;;;; Legibility, Repo Color Coding, Action Pills & Repo Grouping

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

(ert-deftest forge-cp-test-quick-create-issue-auto-adds ()
  "`forge-cp-agy--quick-create-issue' auto-adds the created ticket before dispatch."
  (let* ((created (forge-cp-ticket-create
                   :id "roaur/forge-cp#101"
                   :short-id "#101"
                   :repo "roaur/forge-cp"
                   :number 101
                   :title "Capture test"))
         (auto-added nil)
         (dispatched nil)
         (forge-cp-agy-create-issue-fn
          (lambda (_repo _title _body cb)
            (funcall cb t created)))
         (forge-cp-agy-auto-add-issue-fn
          (lambda (tkt)
            (setq auto-added tkt))))
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "roaur/forge-cp"))
              ((symbol-function 'read-string) (lambda (&rest _) "Capture test"))
              ((symbol-function 'forge-cp-inspect--open-compose)
               (lambda (_hdr _allow-empty on-submit)
                 (funcall on-submit "body text")))
              ((symbol-function 'forge-cp-agy--open-dispatch-menu)
               (lambda (tkt _cr)
                 (setq dispatched tkt))))
      (forge-cp-agy--quick-create-issue '(("roaur/forge-cp" . "/tmp/forge-cp")) "roaur/forge-cp")
      (should (eq auto-added created))
      (should (eq dispatched created)))))

;;;; Phase 1b: Global Contextual Issue Capture & Todo KPI Slice

(ert-deftest forge-cp-test-capture-context-code-region-and-hl-todo ()
  "Extract `file:line', git ref/SHA, and snippet from code, region, and `hl-todo'."
  (let* ((git-info '(:repo "roaur/forge-cp"
                     :repo-root "/tmp/work/forge-cp"
                     :branch "gh-2/capture"
                     :sha "abc1234"))
         (forge-cp-capture-context-lines 1))
    ;; 1. Plain code buffer
    (with-temp-buffer
      (emacs-lisp-mode)
      (setq buffer-file-name "/tmp/work/forge-cp/src/foo.el")
      (insert "(defun alpha ()\n  1)\n(defun beta ()\n  (+ 1 2))\n(defun gamma ()\n  3)\n")
      (goto-char (point-min))
      (forward-line 2)
      (let* ((ctx (forge-cp-capture-extract-context git-info nil))
             (md (forge-cp-capture-format-context ctx)))
        (should (eq (plist-get ctx :kind) 'code))
        (should (equal (plist-get ctx :file) "src/foo.el"))
        (should (= (plist-get ctx :line) 3))
        (should (equal (plist-get ctx :lang) "elisp"))
        (should (string-match-p "src/foo\\.el:3" md))
        (should (string-match-p "`gh-2/capture` @ `abc1234`" md))
        (should (string-match-p "```elisp" md))
        (should (string-match-p "(defun beta ()" md))))
    ;; 2. Active region
    (with-temp-buffer
      (emacs-lisp-mode)
      (setq buffer-file-name "/tmp/work/forge-cp/src/foo.el")
      (insert "line1\nline2\nline3\nline4\n")
      (let ((transient-mark-mode t))
        (goto-char (point-min))
        (forward-line 1)
        (set-mark (point))
        (forward-line 2)
        (activate-mark)
        (let* ((ctx (forge-cp-capture-extract-context git-info nil))
               (md (forge-cp-capture-format-context ctx)))
          (should (eq (plist-get ctx :kind) 'region))
          (should (= (plist-get ctx :line) 2))
          (should (= (plist-get ctx :end-line) 3))
          (should (equal (plist-get ctx :snippet) "line2\nline3"))
          (should (string-match-p "src/foo\\.el:2-3" md)))))
    ;; 3. `hl-todo' comment + fence escalation when snippet contains backticks
    (with-temp-buffer
      (emacs-lisp-mode)
      (setq buffer-file-name "/tmp/work/forge-cp/src/bar.el")
      (insert ";; normal line\n;; TODO: handle ```fence``` edge case\n(defvar x 1)\n")
      (goto-char (point-min))
      (forward-line 1)
      (let* ((ctx (forge-cp-capture-extract-context git-info nil))
             (md (forge-cp-capture-format-context ctx)))
        (should (eq (plist-get ctx :kind) 'hl-todo))
        (should (equal (plist-get ctx :suggested-title) "handle ```fence``` edge case"))
        (should (plist-get ctx :hl-todo-info))
        (should (string-match-p "````elisp" md))))
    ;; 4. Inside `*forge-control-plane*' -> empty context, repo inferred from ticket
    (with-temp-buffer
      (forge-control-plane-mode)
      (let ((tkt (forge-cp-ticket-create :id "roaur/forge-cp#2" :short-id "forge-cp#2"
                                         :repo "roaur/forge-cp" :number 2
                                         :title "Capture" :board-status "Todo")))
        (forge-cp-ui-render (list tkt) (list :project-title "Test") nil)
        (let ((sec (cl-find-if (lambda (s) (object-of-class-p s 'forge-cp-ticket-section))
                               (oref magit-root-section children))))
          (when sec (goto-char (oref sec start))))
        (let ((ctx (forge-cp-capture-extract-context nil nil)))
          (should (eq (plist-get ctx :kind) 'none))
          (should (equal (forge-cp-capture-format-context ctx) "")))))))

(ert-deftest forge-cp-test-capture-context-magit-hunk-and-compilation ()
  "Extract diff hunk context from diff/Magit buffers and error locus from logs."
  (let ((git-info '(:repo "roaur/forge-cp"
                    :repo-root "/tmp/work/forge-cp"
                    :branch "main"
                    :sha "deadbee")))
    ;; 1. `diff-mode' hunk fallback
    (with-temp-buffer
      (insert "diff --git a/forge-cp.el b/forge-cp.el\n"
              "--- a/forge-cp.el\n"
              "+++ b/forge-cp.el\n"
              "@@ -10,3 +12,4 @@\n"
              " (defun old ()\n"
              "+  (message \"new\")\n"
              "   nil)\n")
      (diff-mode)
      (goto-char (point-min))
      (search-forward "(message")
      (let* ((ctx (forge-cp-capture-extract-context git-info nil))
             (md (forge-cp-capture-format-context ctx)))
        (should (eq (plist-get ctx :kind) 'magit-hunk))
        (should (equal (plist-get ctx :file) "forge-cp.el"))
        (should (= (plist-get ctx :line) 12))
        (should (equal (plist-get ctx :lang) "diff"))
        (should (string-match-p "```diff" md))
        (should (string-match-p "forge-cp\\.el:12" md))))
    ;; 2. Magit section-based hunk
    (with-temp-buffer
      (magit-section-mode)
      (let ((inhibit-read-only t))
        (magit-insert-section (root)
          (magit-insert-section (file "src/app.py")
            (magit-insert-heading "modified   src/app.py")
            (magit-insert-section (hunk "@@ -4,2 +8,3 @@")
              (magit-insert-heading "@@ -4,2 +8,3 @@")
              (insert " def run():\n+    return 42\n")))))
      (goto-char (point-min))
      (search-forward "return 42")
      (let ((ctx (forge-cp-capture--extract-magit-hunk git-info)))
        (should ctx)
        (should (eq (plist-get ctx :kind) 'magit-hunk))
        (should (equal (plist-get ctx :file) "src/app.py"))
        (should (= (plist-get ctx :line) 8))
        (should (string-match-p "return 42" (plist-get ctx :snippet)))))
    ;; 3. Compilation / CI log buffer with `forge-cp-ci-repo'
    (let ((buf (get-buffer-create "*forge-cp-ci:forge-cp:test*")))
      (unwind-protect
          (with-current-buffer buf
            (let ((inhibit-read-only t))
              (erase-buffer)
              (insert "Running tests...\n"
                      "FAIL src/parser.rs:88: unexpected EOF\n"
                      "exited with code 1\n"))
            (compilation-mode)
            (setq-local forge-cp-ci-repo "roaur/forge-cp")
            (goto-char (point-min))
            (forward-line 1)
            (should (equal (forge-cp-capture--default-repo nil) "roaur/forge-cp"))
            (let* ((ctx (forge-cp-capture-extract-context git-info nil))
                   (md (forge-cp-capture-format-context ctx)))
              (should (eq (plist-get ctx :kind) 'compilation))
              (should (equal (plist-get ctx :file) "src/parser.rs"))
              (should (= (plist-get ctx :line) 88))
              (should (string-match-p "unexpected EOF" (plist-get ctx :snippet)))
              (should (string-match-p "src/parser\\.rs:88" md))))
        (when (buffer-live-p buf) (kill-buffer buf))))))

(ert-deftest forge-cp-test-capture-hl-todo-annotation ()
  "Pure and live-buffer `hl-todo' annotation rewrites `TODO:' -> `TODO(#N):'."
  (should (equal (forge-cp-capture-annotate-todo-line ";; TODO: fix race condition" 42)
                 ";; TODO(#42): fix race condition"))
  (should (equal (forge-cp-capture-annotate-todo-line "// TODO handle timeout" 7)
                 "// TODO(#7): handle timeout"))
  (should (equal (forge-cp-capture-annotate-todo-line "# FIXME(auth): refresh token" 15)
                 "# FIXME(auth, #15): refresh token"))
  ;; Idempotent when already annotated with #42
  (should (equal (forge-cp-capture-annotate-todo-line ";; TODO(#42): fix race condition" 42)
                 ";; TODO(#42): fix race condition"))
  ;; Live buffer rewrite using marker survives edits above the TODO line
  (with-temp-buffer
    (emacs-lisp-mode)
    (insert "(defun a () 1)\n;; TODO: add validation\n(defun b () 2)\n")
    (goto-char (point-min))
    (forward-line 1)
    (let ((info (forge-cp-capture-detect-hl-todo (point) t)))
      (should info)
      (should (markerp (plist-get info :marker)))
      (goto-char (point-min))
      (insert ";; inserted header line\n")
      (should (forge-cp-capture--apply-hl-todo-annotation info 99))
      (should (string-match-p ";; TODO(#99): add validation" (buffer-string)))
      ;; Marker was cleanly released
      (should (null (marker-buffer (plist-get info :marker)))))))

(ert-deftest forge-cp-test-github-create-issue-labels-and-project-meta ()
  "Issue creation supports `--label', retries on missing label, and parses project meta."
  (should (equal (forge-cp-github-build-issue-create-args
                  "roaur/forge-cp" "Bug title" '(" bug " "problem" "bug" ""))
                 '("issue" "create" "--repo" "roaur/forge-cp"
                   "--title" "Bug title" "--body-file" "-"
                   "--label" "bug" "--label" "problem")))
  (let ((tkt (forge-cp-github-parse-created-issue-url
              "https://github.com/roaur/forge-cp/issues/55\n"
              "roaur/forge-cp" "Bug title" "- [ ] repro" '("bug"))))
    (should tkt)
    (should (= (forge-cp-ticket-number tkt) 55))
    (should (equal (forge-cp-ticket-labels tkt) '("bug")))
    (should (= (forge-cp-ticket-checklist-total tkt) 1)))
  ;; Missing-label fallback retry creates the issue cleanly without `--label'
  (let ((calls nil)
        (result nil))
    (cl-letf (((symbol-function 'forge-cp-github--run-gh-stdin-async)
               (lambda (args _stdin cb)
                 (push args calls)
                 (if (member "--label" args)
                     (funcall cb 1 "" "could not add label: 'problem' not found")
                   (funcall cb 0 "https://github.com/roaur/forge-cp/issues/56\n" "")))))
      (forge-cp-github-create-issue-async
       "roaur/forge-cp" "Title" "Body"
       (lambda (ok val) (setq result (list ok val)))
       '("problem"))
      (should (= (length calls) 2))
      (should (eq (car result) t))
      (should (= (forge-cp-ticket-number (cadr result)) 56))
      (should (null (forge-cp-ticket-labels (cadr result))))))
  ;; Lightweight ProjectMeta response parsing
  (let* ((json "{
           \"data\": {
             \"viewer\": {
               \"projectsV2\": {
                 \"nodes\": [{
                   \"id\": \"PVT_9\",
                   \"number\": 9,
                   \"title\": \"Roadmap\",
                   \"closed\": false,
                   \"url\": \"https://github.com/users/roaur/projects/9\",
                   \"field\": {
                     \"id\": \"PVTSSF_9\",
                     \"name\": \"Status\",
                     \"options\": [
                       {\"id\": \"opt_b\", \"name\": \"Backlog\"},
                       {\"id\": \"opt_d\", \"name\": \"Done\"}
                     ]
                   }
                 }]
               }
             }
           }
         }")
         (res (forge-cp-github-parse-project-meta-response json)))
    (should (plist-get res :ok))
    (should (equal (plist-get res :project-id) "PVT_9"))
    (should (equal (plist-get res :status-field-id) "PVTSSF_9"))
    (should (equal (plist-get res :status-options)
                   '(("Backlog" . "opt_b") ("Done" . "opt_d"))))))

(ert-deftest forge-cp-test-capture-issue-decoupled-submit-and-cold-start ()
  "Global capture creates issue with labels, cold-start adds to Project v2,
annotates `hl-todo', restores buffer/window, and never launches Antigravity."
  (let* ((src-buf (generate-new-buffer " *forge-cp-capture-src*"))
         (created-args nil)
         (dispatched nil)
         (meta-fetched nil)
         (transition-args nil)
         (stored-meta nil)
         (created-ticket
          (forge-cp-ticket-create :id "roaur/forge-cp#77" :short-id "forge-cp#77"
                                  :repo "roaur/forge-cp" :number 77
                                  :title "Fix null check" :labels '("bug")))
         (forge-cp-capture-git-info-fn
          (lambda (_dir)
            '(:repo "roaur/forge-cp"
              :repo-root "/tmp/work/forge-cp"
              :branch "main"
              :sha "1234abc")))
         (forge-cp-capture-create-issue-fn
          (lambda (repo title body cb &optional labels)
            (setq created-args (list repo title body labels))
            (funcall cb t created-ticket)))
         (forge-cp-capture-auto-add-fn nil)
         (forge-cp-capture--project-meta-fallback nil)
         (forge-cp-ui-project-meta-fn (lambda () nil))
         (forge-cp-ui-store-project-meta-fn (lambda (m) (setq stored-meta m)))
         (forge-cp-capture-fetch-project-meta-fn
          (lambda (cb)
            (setq meta-fetched t)
            (funcall cb (list :ok t
                              :project-id "PVT_COLD"
                              :project-title "Roadmap"
                              :project-url "https://github.com/users/roaur/projects/1"
                              :status-field-id "PVTSSF_1"
                              :status-options '(("Todo" . "opt_t")
                                                ("In Progress" . "opt_ip")
                                                ("Done" . "opt_d"))))))
         (forge-cp-auto-add-created-issues t)
         (forge-cp-default-new-issue-status nil)
         (forge-cp-capture-annotate-hl-todo t))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (switch-to-buffer src-buf)
          (emacs-lisp-mode)
          (setq buffer-file-name "/tmp/work/forge-cp/forge-cp-capture.el")
          (insert ";; TODO: Fix null check\n(defun demo () nil)\n")
          (goto-char (point-min))
          (cl-letf (((symbol-function 'forge-cp-git-list-base-repos)
                     (lambda (&optional _) '(("roaur/forge-cp" . "/tmp/work/forge-cp"))))
                    ((symbol-function 'completing-read)
                     (lambda (&rest _) "roaur/forge-cp"))
                    ((symbol-function 'read-string)
                     (lambda (_prompt &optional init &rest _) init))
                    ((symbol-function 'completing-read-multiple)
                     (lambda (&rest _) '("bug")))
                    ((symbol-function 'forge-cp-agy--open-dispatch-menu)
                     (lambda (&rest _) (setq dispatched t)))
                    ((symbol-function 'forge-cp-ui-transition-ticket-status)
                     (lambda (tkt status quiet &optional on-done)
                       (setq transition-args (list tkt status quiet))
                       (when (functionp on-done) (funcall on-done t nil))
                       t)))
            (forge-cp-capture-issue)
            ;; Compose buffer is open in global mode with pre-filled context
            (should (equal (buffer-name (current-buffer)) forge-cp-compose-buffer-name))
            (should (string-match-p "forge-cp-capture\\.el:1" (buffer-string)))
            (should (string-match-p "`main` @ `1234abc`" (buffer-string)))
            ;; Submit via `C-c C-c'
            (goto-char (point-min))
            (insert "Repro notes here.")
            (forge-cp-compose-submit)
            ;; Prior buffer and single-window layout restored
            (should (eq (current-buffer) src-buf))
            (should (one-window-p t))
            ;; Issue created with expected repo, title, body, and label
            (should (equal (nth 0 created-args) "roaur/forge-cp"))
            (should (equal (nth 1 created-args) "Fix null check"))
            (should (string-match-p "Repro notes here\\." (nth 2 created-args)))
            (should (equal (nth 3 created-args) '("bug")))
            ;; Cold-start Project v2 metadata fetched, stored, and ticket added as Todo
            (should meta-fetched)
            (should (equal (plist-get stored-meta :project-id) "PVT_COLD"))
            (should (eq (nth 0 transition-args) created-ticket))
            (should (equal (nth 1 transition-args) "Todo"))
            ;; Antigravity dispatch was NOT launched
            (should-not dispatched)
            ;; Source `hl-todo' comment annotated with #77
            (should (string-match-p ";; TODO(#77): Fix null check"
                                    (with-current-buffer src-buf (buffer-string))))))
      (when (buffer-live-p src-buf) (kill-buffer src-buf))
      (when-let* ((cb (get-buffer forge-cp-compose-buffer-name)))
        (kill-buffer cb)))))

(ert-deftest forge-cp-test-todo-kpi-slice-and-inspector-follow ()
  "Todo/Backlog KPI slice filters 0-CR backlog issues and works with follow-mode."
  (let* ((t-active (forge-cp-ticket-create
                    :id "roaur/app#1" :short-id "app#1"
                    :repo "roaur/app" :number 1
                    :title "Active story" :board-status "In Progress"
                    :crs (list (forge-cp-cr-create
                                :forge 'github :ticket-id "roaur/app#1"
                                :repo "roaur/app" :number 10 :title "PR 10"
                                :status 'open :branch "gh-1/work" :ci-status 'pass))))
         (t-todo (forge-cp-ticket-create
                  :id "roaur/app#2" :short-id "app#2"
                  :repo "roaur/app" :number 2
                  :title "Todo backlog story" :board-status "Todo"
                  :body "Review me in inspector."
                  :crs nil))
         (t-backlog (forge-cp-ticket-create
                     :id "roaur/other#3" :short-id "other#3"
                     :repo "roaur/other" :number 3
                     :title "Other repo backlog" :board-status "Backlog"
                     :body "Second backlog item."
                     :crs nil))
         (t-done (forge-cp-ticket-create
                  :id "roaur/app#4" :short-id "app#4"
                  :repo "roaur/app" :number 4
                  :title "Done item" :board-status "Done"
                  :crs nil))
         (all (list t-active t-todo t-backlog t-done)))
    ;; 1. Pure predicate & KPI computation
    (should-not (forge-cp-ticket-todo-p t-active))
    (should (forge-cp-ticket-todo-p t-todo))
    (should (forge-cp-ticket-todo-p t-backlog))
    (should-not (forge-cp-ticket-todo-p t-done))
    (let ((kpis (forge-cp-ui--compute-kpis all)))
      (should (= (plist-get kpis :todo) 2)))
    ;; 2. Pure filtering for 'todo (keeps 0-CR stories & composes with repo-filter)
    (let ((only-todo (forge-cp-ui-filter-tickets all 'todo))
          (app-todo (forge-cp-ui-filter-tickets all 'todo "roaur/app")))
      (should (equal (mapcar #'forge-cp-ticket-id only-todo)
                     '("roaur/app#2" "roaur/other#3")))
      (should (equal (mapcar #'forge-cp-ticket-id app-todo)
                     '("roaur/app#2"))))
    ;; 3. Live `*forge-control-plane*' rebuilds from cache when toggling 'todo even with Todo: OFF
    (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
           (insp-buf (get-buffer-create forge-cp-inspect-buffer-name))
           (orig-cache forge-cp--cache)
           (orig-follow forge-cp-inspect-follow-mode-enabled)
           (forge-cp-inspect-fetch-issue-fn
            (lambda (_repo _num cb)
              (funcall cb (list :ok t :title "Todo backlog story"
                                :body "Review me in inspector."
                                :state "OPEN" :comments nil)))))
      (unwind-protect
          (save-window-excursion
            (setq forge-cp--cache
                  (list :board-tickets (list t-active t-todo t-backlog)
                        :prs nil
                        :issue-metadata nil
                        :backfill-metadata nil
                        :worktrees nil
                        :project-title "Roadmap"
                        :last-sync "10:00:00"))
            (delete-other-windows)
            (switch-to-buffer cp-buf)
            (forge-control-plane-mode)
            (setq forge-cp-ui--include-todo nil
                  forge-cp-ui--active-filter nil)
            (forge-cp--build-and-render nil)
            ;; Even with Todo: OFF, header KPI pill shows cached todo count (2)
            (should (string-match-p "\\[☐ 2 todo\\]" (buffer-string)))
            ;; And Todo #2 is hidden until toggled
            (should-not (string-match-p "Todo backlog story" (buffer-string)))
            ;; Click/toggle 'todo KPI slice -> pulls Todo & Backlog stories into view
            (forge-cp-ui-toggle-kpi-slice 'todo)
            (should (eq forge-cp-ui--active-filter 'todo))
            (should (string-match-p "Filter: Todo" (buffer-string)))
            (should (string-match-p "Todo backlog story" (buffer-string)))
            (should (string-match-p "Other repo backlog" (buffer-string)))
            (should-not (string-match-p "Active story" (buffer-string)))
            ;; Works smoothly with Inspector follow-mode (`I')
            (let ((todo-sec nil))
              (magit-map-sections
               (lambda (s)
                 (when (and (object-of-class-p s 'forge-cp-ticket-section)
                            (equal (forge-cp-ticket-id (oref s value)) "roaur/app#2"))
                   (setq todo-sec s)))
               magit-root-section)
              (should todo-sec)
              (goto-char (oref todo-sec start))
              ;; Open inspector in right pane on another ticket, then enable follow-mode
              (forge-cp-inspect--show-target 'ticket t-backlog nil t)
              (select-window (get-buffer-window cp-buf))
              (setq forge-cp-inspect-follow-mode-enabled t
                    forge-cp-inspect--last-follow-ident nil)
              (forge-cp-inspect--maybe-follow-cursor)
              ;; Fire debounced follow timer immediately
              (when (timerp forge-cp-inspect--follow-timer)
                (let ((fn (timer--function forge-cp-inspect--follow-timer)))
                  (cancel-timer forge-cp-inspect--follow-timer)
                  (funcall fn)))
              (with-current-buffer insp-buf
                (should (eq forge-cp-inspect--target-kind 'ticket))
                (should (equal (forge-cp-ticket-id forge-cp-inspect--target)
                               "roaur/app#2"))
                (should (string-match-p "Review me in inspector\\." (buffer-string)))))
            ;; Toggling 'todo off restores active board (with Todo #2 hidden again)
            (forge-cp-ui-toggle-kpi-slice 'todo)
            (should (null forge-cp-ui--active-filter))
            (should (string-match-p "Active story" (buffer-string)))
            (should-not (string-match-p "Todo backlog story" (buffer-string)))
            (should-not (string-match-p "Other repo backlog" (buffer-string))))
        (setq forge-cp--cache orig-cache
              forge-cp-inspect-follow-mode-enabled orig-follow)
        (when (timerp forge-cp-inspect--follow-timer)
          (cancel-timer forge-cp-inspect--follow-timer)
          (setq forge-cp-inspect--follow-timer nil))
        (when (buffer-live-p insp-buf) (kill-buffer insp-buf))
        (when (buffer-live-p cp-buf) (kill-buffer cp-buf))))))

;;;; Phase 4: Doom Ergonomics & Batch / Parallel Fleet Kickoff Tests

(ert-deftest forge-cp-test-modeline-attention-radar ()
  "Global modeline indicator tracks attention without polling and toggles cleanly."
  (let ((real-cp (get-buffer forge-cp-buffer-name)))
    (when (buffer-live-p real-cp) (kill-buffer real-cp)))
  (let ((cp-buf (get-buffer-create forge-cp-buffer-name))
        (temp-agy (make-temp-file "forge-cp-agy-ml-" t))
        (orig-state-dir forge-cp-antigravity-state-dir)
        (orig-agy-states forge-cp-ui--agy-states)
        (orig-gms (copy-sequence (and (boundp 'global-mode-string) global-mode-string)))
        (orig-ml-mode (bound-and-true-p forge-cp-modeline-mode))
        (orig-show-clear forge-cp-modeline-show-when-clear)
        (orig-cache forge-cp--cache))
    (unwind-protect
        (let* ((wt-dir (make-temp-file "forge-cp-ml-wt-" t))
               (cr-fail (forge-cp-cr-create
                         :forge 'github :ticket-id "roaur/app#1" :repo "roaur/app"
                         :number 1 :title "Failing PR" :status 'open
                         :branch "gh-1/fail" :ci-status 'fail))
               (cr-agy (forge-cp-cr-create
                        :forge 'github :ticket-id "roaur/app#2" :repo "roaur/app"
                        :number 2 :title "Waiting Agy PR" :status 'draft
                        :branch "gh-2/agy" :ci-status 'pass
                        :worktree (forge-cp-worktree-create
                                   :repo "roaur/app" :repo-root "/tmp/app"
                                   :branch "gh-2/agy" :path wt-dir)))
               (t-active (forge-cp-ticket-create
                          :id "roaur/app#1" :short-id "app#1" :repo "roaur/app"
                          :number 1 :title "Active fail" :board-status "In Progress"
                          :crs (list cr-fail)))
               (t-agy (forge-cp-ticket-create
                       :id "roaur/app#2" :short-id "app#2" :repo "roaur/app"
                       :number 2 :title "Active agy" :board-status "In Progress"
                       :crs (list cr-agy)))
               (t-todo (forge-cp-ticket-create
                        :id "roaur/app#3" :short-id "app#3" :repo "roaur/app"
                        :number 3 :title "Queued todo" :board-status "Todo" :crs nil)))
          (unwind-protect
              (progn
                (with-temp-file (expand-file-name "conv-ml-1.json" temp-agy)
                  (insert (json-serialize
                           `((conversationId . "conv-ml-1")
                             (workspaces . [,(directory-file-name wt-dir)])
                             (status . "waiting")
                             (updatedAt . ,(float-time))))))
                (setq forge-cp-antigravity-state-dir temp-agy
                      forge-cp-modeline-show-when-clear nil)
                (with-current-buffer cp-buf
                  (forge-control-plane-mode)
                  (forge-cp-modeline-mode 1)
                  (should (member forge-cp-doom--global-mode-entry global-mode-string))
                  (forge-cp-ui-render (list t-active t-agy t-todo)
                                      (list :project-title "Board" :todo-count 1))
                  ;; Hook updated cached summary & badge immediately on render
                  (should (= (plist-get forge-cp-doom--attention-summary :total) 2))
                  (should (= (plist-get forge-cp-doom--attention-summary :waiting) 1))
                  (should (= (plist-get forge-cp-doom--attention-summary :ci-fail) 1))
                  (should (= (plist-get forge-cp-doom--attention-summary :todo) 1))
                  (let ((badge (forge-cp-doom-modeline-string)))
                    (should (string-match-p "forge-cp ⚠2: 1w 1✗" badge))
                    (should (get-text-property 0 'help-echo badge))
                    (should (keymapp (get-text-property 0 'local-map badge))))
                  ;; Clear all attention -> badge becomes empty string when show-when-clear is nil
                  (delete-file (expand-file-name "conv-ml-1.json" temp-agy))
                  (setq forge-cp-ui--agy-states nil)
                  (forge-cp-ui-render (list t-todo) (list :project-title "Board" :todo-count 1))
                  (should (= (plist-get forge-cp-doom--attention-summary :total) 0))
                  (should (string= (forge-cp-doom-modeline-string) ""))
                  ;; With show-when-clear t -> renders clear pill
                  (let ((forge-cp-modeline-show-when-clear t))
                    (forge-cp-doom-refresh-indicators nil)
                    (should (string-match-p "forge-cp ✓" (forge-cp-doom-modeline-string))))
                  ;; Disabling mode removes global-mode-string entry and clears cache
                  (forge-cp-modeline-mode -1)
                  (should-not (member forge-cp-doom--global-mode-entry global-mode-string))
                  (should (string= (forge-cp-doom-modeline-string) ""))))
            (delete-directory wt-dir t)))
      (if orig-ml-mode (forge-cp-modeline-mode 1) (forge-cp-modeline-mode -1))
      (setq forge-cp-antigravity-state-dir orig-state-dir
            forge-cp-ui--agy-states orig-agy-states
            forge-cp-modeline-show-when-clear orig-show-clear
            forge-cp--cache orig-cache
            global-mode-string orig-gms)
      (delete-directory temp-agy t)
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

(ert-deftest forge-cp-test-doom-dashboard-setup ()
  "Doom dashboard helper registers button idempotently and formats cached status."
  (dlet ((+dashboard-menu-sections
          '(("Recently opened files" :action recentf-open-files)))
         (+dashboard-functions
          '(+dashboard-widget-banner +dashboard-widget-shortmenu +dashboard-widget-footer))
         (+doom-dashboard-menu-sections
          '(("Recently opened files" :action recentf-open-files)))
         (+doom-dashboard-functions
          '(doom-dashboard-widget-banner +doom-dashboard-widget-shortmenu doom-dashboard-widget-footer)))
    (let ((cp-buf (get-buffer-create forge-cp-buffer-name))
          (orig-agy forge-cp-ui--agy-states))
    (unwind-protect
        (progn
          ;; Register twice to verify idempotency
          (forge-cp-dashboard-setup)
          (forge-cp-dashboard-setup)
          (should (= 1 (cl-count-if (lambda (e) (equal (car e) "Git Control Plane"))
                                    +dashboard-menu-sections)))
          (should (= 1 (cl-count-if (lambda (e) (equal (car e) "Git Control Plane"))
                                    +doom-dashboard-menu-sections)))
          (should (equal (caar +dashboard-menu-sections) "Git Control Plane"))
          (should (= 1 (cl-count #'forge-cp-dashboard-widget-status +dashboard-functions)))
          (should (= 1 (cl-count #'forge-cp-dashboard-widget-status +doom-dashboard-functions)))
          (should (eq (nth 2 +dashboard-functions) #'forge-cp-dashboard-widget-status))
          ;; Live cached status string reflects attention & Todo counts
          (with-current-buffer cp-buf
            (forge-control-plane-mode)
            (let ((t1 (forge-cp-ticket-create
                       :id "roaur/app#5" :short-id "app#5" :repo "roaur/app"
                       :number 5 :title "Failing" :board-status "In Progress"
                       :crs (list (forge-cp-cr-create
                                   :forge 'github :ticket-id "roaur/app#5"
                                   :repo "roaur/app" :number 5
                                   :title "PR" :status 'open :branch "gh-5/x"
                                   :ci-status 'fail)))))
              (forge-cp-ui-render (list t1) (list :project-title "P" :todo-count 4))))
          (let ((status-str (forge-cp-doom-dashboard-status-string)))
            (should status-str)
            (should (string-match-p "⚠ 1 attn" status-str))
            (should (string-match-p "4 Todo" status-str))))
      (setq forge-cp-ui--agy-states orig-agy)
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf))))))

(ert-deftest forge-cp-test-issue-picker-marginalia-and-embark ()
  "Issue picker provides Marginalia annotations, category metadata, and Embark actions."
  (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
         (wt-dir (make-temp-file "forge-cp-embark-wt-" t))
         (orig-cache forge-cp--cache)
         (orig-kill-ring kill-ring))
    (unwind-protect
        (let* ((wt (forge-cp-worktree-create
                    :repo "roaur/app" :repo-root "/tmp/app"
                    :branch "gh-12/embark" :path wt-dir :dirty t))
               (board-tkt (forge-cp-ticket-create
                           :id "roaur/app#12" :short-id "app#12" :repo "roaur/app"
                           :number 12 :title "Add Embark" :board-status "In Progress"
                           :project-item-id "PVTI_12"
                           :labels '("enhancement" "ui")))
               (open-issue (forge-cp-ticket-create
                            :id "roaur/app#12" :short-id "app#12" :repo "roaur/app"
                            :number 12 :title "Add Embark"
                            :url "https://github.com/roaur/app/issues/12"
                            :board-status "Open"
                            :labels '("enhancement" "ui")))
               (captured-table nil))
          (with-current-buffer cp-buf
            (forge-control-plane-mode)
            (setq forge-cp-ui--cached-worktrees (list wt))
            (forge-cp-ui-render (list board-tkt) (list :project-title "P")))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt table &rest _)
                       (setq captured-table table)
                       (let ((all (funcall table "" nil t)))
                         (cadr all)))))
            (let ((res (forge-cp-doom-read-issue "Pick: " (list open-issue) :allow-create t)))
              (should (eq (car res) :ticket))
              (should (equal (forge-cp-ticket-id (cdr res)) "roaur/app#12"))
              (should (equal (forge-cp-ticket-board-status (cdr res)) "In Progress"))
              ;; Verify completion metadata category + sort + annotation-function
              (let* ((md (cdr (funcall captured-table "" nil 'metadata)))
                     (cands (funcall captured-table "" nil t))
                     (issue-cand (cadr cands))
                     (ann (forge-cp-doom-issue-annotation issue-cand))
                     (marg (forge-cp-doom-marginalia-annotate-issue issue-cand)))
                (should (eq (alist-get 'category md) 'forge-cp-issue))
                (should (eq (alist-get 'display-sort-function md) #'identity))
                (should (equal (car cands) forge-cp-agy--create-new-label))
                (should (string-match-p "In Progress" ann))
                (should (string-match-p "\\[wt\\*\\]" ann))
                (should (string-match-p "In Progress" marg))
                (should (string-match-p "enhancement" marg))
                (should (string-match-p "\\[wt\\*\\]" marg))
                ;; Verify Embark map bindings & action execution
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "i"))
                            #'forge-cp-embark-inspect-issue))
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "r"))
                            #'forge-cp-embark-refine-issue))
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "a"))
                            #'forge-cp-embark-dispatch-issue))
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "s"))
                            #'forge-cp-embark-move-status))
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "o"))
                            #'forge-cp-embark-browse-issue))
                (should (eq (lookup-key forge-cp-embark-issue-map (kbd "y"))
                            #'forge-cp-embark-copy-ref))
                ;; Copy #N and owner/repo#N
                (forge-cp-embark-copy-ref issue-cand nil)
                (should (equal (car kill-ring) "#12"))
                (forge-cp-embark-copy-ref issue-cand t)
                (should (equal (car kill-ring) "roaur/app#12"))
                ;; Sentinel rejects Embark action cleanly
                (should-error (forge-cp-embark-copy-ref (car cands) nil)
                              :type 'user-error)
                ;; Browse, Inspect, Refine, Dispatch, Move Status delegate properly
                (let ((browsed nil) (inspected nil) (refined nil) (dispatched nil) (moved nil))
                  (cl-letf (((symbol-function 'browse-url)
                             (lambda (u) (setq browsed u)))
                            ((symbol-function 'forge-cp-inspect--show-target)
                             (lambda (kind tgt _p _s) (setq inspected (cons kind (forge-cp-ticket-id tgt)))))
                            ((symbol-function 'forge-cp-agy-refine-ticket)
                             (lambda (tgt) (setq refined (forge-cp-ticket-id tgt))))
                            ((symbol-function 'forge-cp-agy--open-dispatch-menu)
                             (lambda (tgt _cr) (setq dispatched (forge-cp-ticket-id tgt))))
                            ((symbol-function 'forge-cp-ui-prompt-status-for-ticket)
                             (lambda (tgt) (setq moved (forge-cp-ticket-id tgt)))))
                    (forge-cp-embark-browse-issue issue-cand)
                    (forge-cp-embark-inspect-issue issue-cand)
                    (forge-cp-embark-refine-issue issue-cand)
                    (forge-cp-embark-dispatch-issue issue-cand)
                    (forge-cp-embark-move-status issue-cand)
                    (should (equal browsed "https://github.com/roaur/app/issues/12"))
                    (should (equal inspected '(ticket . "roaur/app#12")))
                    (should (equal refined "roaur/app#12"))
                    (should (equal dispatched "roaur/app#12"))
                    (should (equal moved "roaur/app#12"))))))))
      (setq forge-cp--cache orig-cache
            kill-ring orig-kill-ring)
      (delete-directory wt-dir t)
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

(ert-deftest forge-cp-test-issue-picker-alignment-and-truncation ()
  "Issue picker truncates long titles to window budget and aligns Marginalia."
  (let* ((long-title
          (concat "There needs to be a way to access the services on disco "
                  "without needing ports and using names instead of raw IPs"))
         (tkt-long (forge-cp-ticket-create
                    :id "roaur/homelab-infra#2" :short-id "homelab-infra#2"
                    :repo "roaur/homelab-infra" :number 2
                    :title long-title
                    :board-status "Off-board"))
         (tkt-short (forge-cp-ticket-create
                     :id "roaur/wordstream#1" :short-id "wordstream#1"
                     :repo "roaur/wordstream" :number 1
                     :title "Podman?"
                     :board-status "Active"
                     :labels '("enhancement")))
         (captured-cands nil))
    (cl-letf (((symbol-function 'window-width) (lambda (&rest _) 120))
              ((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (setq captured-cands (funcall table "" nil t))
                 (car captured-cands))))
      (forge-cp-doom-read-issue "Pick: " (list tkt-long tkt-short))
      (let* ((cand-long (car captured-cands))
             (cand-short (cadr captured-cands))
             (ann-long (forge-cp-doom-issue-annotation cand-long))
             (marg-long (forge-cp-doom-marginalia-annotate-issue cand-long))
             (marg-short (forge-cp-doom-marginalia-annotate-issue cand-short)))
        ;; Candidate width is bounded and long title is cleanly ellipsized
        (should (< (string-width cand-long) 95))
        (should (string-suffix-p "…" cand-long))
        ;; Repo color face is applied to repo segment inside ID
        (let ((repo-pos (string-match "homelab-infra" cand-long)))
          (should repo-pos)
          (should (eq (get-text-property repo-pos 'face cand-long)
                      (forge-cp-ui-repo-face "roaur/homelab-infra"))))
        ;; Duplicate repo-short is not repeated in Marginalia annotation
        (should-not (string-match-p "homelab-infra" marg-long))
        (should-not (string-match-p "wordstream" marg-short))
        ;; Marginalia alignment marker is set on leading space
        (should (get-text-property 0 'marginalia--align marg-long))
        (should (get-text-property 0 'marginalia--align marg-short))
        ;; Standard annotation-function uses :align-to display space
        (should (equal (car (get-text-property 0 'display ann-long)) 'space))
        ;; Labels are bracketed cleanly without trailing whitespace
        (should (string-match-p "\\[enhancement\\]" marg-short))
        (should-not (string-suffix-p " " marg-short))))))

(ert-deftest forge-cp-test-worktree-workspace-jump ()
  "Pressing `W' switches to dedicated Doom workspace `<repo>#<N>' at worktree."
  (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
         (wt-dir (make-temp-file "forge-cp-ws-wt-" t))
         (opened-dired-buf nil))
    (unwind-protect
        (let* ((wt (forge-cp-worktree-create
                    :repo "roaur/forge-cp" :repo-root "/tmp/forge-cp"
                    :branch "gh-7/ergonomics" :path wt-dir))
               (cr (forge-cp-cr-create
                    :forge 'github :ticket-id "roaur/forge-cp#7"
                    :repo "roaur/forge-cp" :number 18 :title "Phase 4"
                    :status 'open :branch "gh-7/ergonomics" :worktree wt))
               (tkt (forge-cp-ticket-create
                     :id "roaur/forge-cp#7" :short-id "forge-cp#7"
                     :repo "roaur/forge-cp" :number 7
                     :title "Phase 4" :board-status "In Progress"
                     :crs (list cr)))
               (unlinked-cr (forge-cp-cr-create
                             :forge 'github :ticket-id "UNLINKED"
                             :repo "roaur/forge-cp" :number nil :title "spike"
                             :status 'not-opened :branch "feat/spike" :worktree wt)))
          (should (equal (forge-cp-doom-worktree-workspace-name tkt cr) "forge-cp#7"))
          (should (equal (forge-cp-doom-worktree-workspace-name nil unlinked-cr)
                         "forge-cp:feat-spike"))
          (with-current-buffer cp-buf
            (forge-control-plane-mode)
            (forge-cp-ui-render (list tkt) (list :project-title "P"))
            (let ((cr-sec nil))
              (magit-map-sections
               (lambda (s)
                 (when (object-of-class-p s 'forge-cp-cr-section)
                   (setq cr-sec s)))
               magit-root-section)
              (should cr-sec)
              (goto-char (oref cr-sec start))
              ;; Mock active Doom persp-mode workspaces
              (let ((persp-mode t)
                    (switched nil)
                    (added nil)
                    (displayed nil))
                (cl-letf (((symbol-function '+workspace-exists-p) (lambda (_n) nil))
                          ((symbol-function '+workspace-switch)
                           (lambda (name auto-create) (setq switched (list name auto-create))))
                          ((symbol-function 'persp-add-buffer)
                           (lambda (buf) (setq added buf)))
                          ((symbol-function '+workspace/display)
                           (lambda () (setq displayed t)))
                          ((symbol-function 'dired-noselect)
                           (lambda (dir)
                             (setq opened-dired-buf (get-buffer-create (format "*dired:%s*" dir)))
                             opened-dired-buf))
                          ((symbol-function 'switch-to-buffer) #'ignore))
                  (forge-cp-ui-open-worktree-workspace)
                  (should (equal switched '("forge-cp#7" t)))
                  (should (eq added opened-dired-buf))
                  (should displayed))))))
      (when (buffer-live-p opened-dired-buf) (kill-buffer opened-dired-buf))
      (delete-directory wt-dir t)
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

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

(ert-deftest forge-cp-test-todo-row-marking-and-batch-fleet ()
  "Marking Todo rows (`*'/`u'/`U') feeds parallel batch dispatch with isolated worktrees."
  (let* ((cp-buf (get-buffer-create forge-cp-buffer-name))
         (report-buf-name forge-cp-batch-report-buffer-name)
         (orig-repo-dirs forge-cp-repo-directories)
         (orig-wt-root forge-cp-worktree-root)
         (orig-auto-trans forge-cp-auto-transition-on-dispatch)
         (orig-report-disp forge-cp-batch-report-display)
         (tmp-root (make-temp-file "forge-cp-batch-" t))
         (repos-dir (expand-file-name "repos" tmp-root))
         (repo-app (expand-file-name "app" repos-dir))
         (wt-root (expand-file-name "worktrees" tmp-root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" repo-app) t)
          (setq forge-cp-repo-directories (list repos-dir)
                forge-cp-worktree-root wt-root
                forge-cp-auto-transition-on-dispatch nil
                forge-cp-batch-report-display 'on-failure)
          (let* ((t-active (forge-cp-ticket-create
                            :id "roaur/app#1" :short-id "app#1" :repo "roaur/app"
                            :number 1 :title "Active story" :board-status "In Progress"))
                 (t-todo-1 (forge-cp-ticket-create
                            :id "roaur/app#2" :short-id "app#2" :repo "roaur/app"
                            :number 2 :title "Nightly task" :board-status "Todo"
                            :body "Build feature two."))
                 (t-todo-2 (forge-cp-ticket-create
                            :id "roaur/app#3" :short-id "app#3" :repo "roaur/app"
                            :number 3 :title "Nightly task" :board-status "Backlog"
                            :body "Build feature three."))
                 (t-todo-noclone (forge-cp-ticket-create
                                  :id "roaur/missing#4" :short-id "missing#4"
                                  :repo "roaur/missing" :number 4
                                  :title "Missing repo task" :board-status "Todo")))
            ;; Verify refine and goal prompt generation
            (let ((refine-prompt (forge-cp-agy-build-prompt
                                  t-todo-1 :mode 'refine :base-repo-path repo-app))
                  (goal-prompt (forge-cp-agy-build-prompt
                                t-todo-1 :mode 'goal
                                :worktree-path (expand-file-name "app/gh-2-nightly-task" wt-root)
                                :base-repo-path repo-app
                                :branch "gh-2/nightly-task")))
              (should (string-match-p "read-only refinement pass" refine-prompt))
              (should (string-match-p "gh issue comment" refine-prompt))
              (should (string-match-p "^/goal Autonomously plan, implement, and verify" goal-prompt))
              (should (string-match-p "Autonomous fleet run" goal-prompt)))
            ;; Render in Repo grouping mode and test marking
            (with-current-buffer cp-buf
              (forge-control-plane-mode)
              (setq forge-cp-ui--group-by 'repo
                    forge-cp-ui--include-todo t)
              (forge-cp-ui-render (list t-active t-todo-1 t-todo-2 t-todo-noclone)
                                  (list :project-title "P" :todo-count 3))
              ;; Non-Todo Story cannot be marked
              (let ((s1 nil) (s2 nil) (s3 nil) (s4 nil))
                (magit-map-sections
                 (lambda (s)
                   (when (object-of-class-p s 'forge-cp-ticket-section)
                     (pcase (forge-cp-ticket-id (oref s value))
                       ("roaur/app#1" (setq s1 s))
                       ("roaur/app#2" (setq s2 s))
                       ("roaur/app#3" (setq s3 s))
                       ("roaur/missing#4" (setq s4 s)))))
                 magit-root-section)
                (should (and s1 s2 s3 s4))
                (goto-char (oref s1 start))
                (should-error (forge-cp-ui-toggle-mark) :type 'user-error)
                ;; Mark s2, s3, s4
                (goto-char (oref s2 start))
                (forge-cp-ui-toggle-mark)
                ;; Should advance cursor to next story automatically
                (should (equal (forge-cp-ticket-id (forge-cp-ui--ticket-at-point))
                               "roaur/app#3"))
                (forge-cp-ui-toggle-mark)
                (magit-map-sections
                 (lambda (s)
                   (when (and (object-of-class-p s 'forge-cp-ticket-section)
                              (equal (forge-cp-ticket-id (oref s value)) "roaur/missing#4"))
                     (goto-char (oref s start))))
                 magit-root-section)
                (forge-cp-ui-toggle-mark)
                (should (= (length (forge-cp-ui-marked-tickets)) 3))
                (should (string-match-p "★ 3 marked" (buffer-string)))
                ;; Verify `*' indicator renders in both Repo and Story grouping modes
                (should (string-match-p "\\* \\[Todo\\] #2" (buffer-string)))
                (setq forge-cp-ui--group-by 'story)
                (forge-cp-ui-render (list t-active t-todo-1 t-todo-2 t-todo-noclone)
                                    (list :project-title "P" :todo-count 3))
                (should (string-match-p "\\* \\[Todo\\]  app#2" (buffer-string)))
                ;; Unmark s3 with `u', then re-mark for batch test
                (magit-map-sections
                 (lambda (s)
                   (when (and (object-of-class-p s 'forge-cp-ticket-section)
                              (equal (forge-cp-ticket-id (oref s value)) "roaur/app#3"))
                     (goto-char (oref s start))))
                 magit-root-section)
                (forge-cp-ui-unmark-story)
                (should (= (length (forge-cp-ui-marked-tickets)) 2))
                (magit-map-sections
                 (lambda (s)
                   (when (and (object-of-class-p s 'forge-cp-ticket-section)
                              (equal (forge-cp-ticket-id (oref s value)) "roaur/app#3"))
                     (goto-char (oref s start))))
                 magit-root-section)
                (forge-cp-ui-toggle-mark)
                (should (= (length (forge-cp-ui-marked-tickets)) 3))
                ;; Pressing `A' with marks opens batch dispatch instead of single dispatch
                (let* ((batch-opened nil)
                       (forge-cp-ui-agy-batch-dispatch-fn
                        (lambda (tkts) (setq batch-opened (mapcar #'forge-cp-ticket-id tkts)))))
                  (forge-cp-ui-send-to-antigravity nil)
                  (should (equal batch-opened '("roaur/app#2" "roaur/missing#4" "roaur/app#3"))))
                ;; Fan out parallel /goal fleet; missing#4 fails cleanly without aborting app#2/#3
                (let* ((created-branches nil)
                       (dispatched-payloads nil)
                       (batch-summary nil)
                      (forge-cp-ui-refresh-fn nil)
                      (forge-cp-ui-add-worktree-fn nil)
                      (forge-cp-agy-fetch-issue-details-fn
                       (lambda (_repo _num cb) (funcall cb (list :ok t :body "Body" :comments nil))))
                      (forge-cp-agy-create-worktree-fn
                       (lambda (_base branch _rem cb)
                         (push branch created-branches)
                         (funcall cb t (expand-file-name
                                        (forge-cp-worktree-slug branch)
                                        (expand-file-name "app" wt-root)))))
                      (forge-cp-agy-dispatch-fn
                       (lambda (payload cb)
                         (push payload dispatched-payloads)
                         (funcall cb t (list :conversation-id
                                             (concat "cid-" (plist-get payload :issue-id)))))))
                  (cl-letf (((symbol-function 'forge-cp-git-list-base-repos)
                             (lambda (&optional _wts) (list (cons "roaur/app" repo-app))))
                            ((symbol-function 'forge-cp--display-in-right-pane)
                             (lambda (_b) (selected-window))))
                    (let ((bs (forge-cp-agy--build-batch-session (forge-cp-ui-marked-tickets))))
                      (forge-cp-agy--execute-batch-dispatch
                       bs (lambda (res) (setq batch-summary res)))))
                  (should batch-summary)
                  (should (= (plist-get batch-summary :ok-count) 2))
                  (should (= (plist-get batch-summary :fail-count) 1))
                  (should (= (length created-branches) 2))
                  ;; Branch slugs are distinct even when issue titles are identical
                  (should (= (length (cl-delete-duplicates created-branches :test #'equal)) 2))
                  (should (= (length dispatched-payloads) 2))
                  (dolist (p dispatched-payloads)
                    (should (string-prefix-p "/goal " (string-trim (plist-get p :prompt))))
                    (should (plist-get p :worktree-path)))
                  ;; Succeeded items cleared from marks; failed item remains marked for retry
                  (should (equal (mapcar #'forge-cp-ticket-id (forge-cp-ui-marked-tickets))
                                 '("roaur/missing#4")))
                  ;; Batch report buffer lists both successes and the failure reason
                  (with-current-buffer report-buf-name
                    (should (string-match-p "Succeeded: 2/3" (buffer-string)))
                    (should (string-match-p "✓ OK    roaur/app#2" (buffer-string)))
                    (should (string-match-p "✓ OK    roaur/app#3" (buffer-string)))
                    (should (string-match-p "✗ FAIL  roaur/missing#4" (buffer-string)))
                    (should (string-match-p "No local clone found" (buffer-string)))))
                ;; Also verify batch Refine preset runs worktree-less
                (let* ((refine-payloads nil)
                       (refine-summary nil)
                      (forge-cp-ui-refresh-fn nil)
                      (forge-cp-agy-fetch-issue-details-fn
                       (lambda (_repo _num cb) (funcall cb (list :ok t :body "Notes" :comments nil))))
                      (forge-cp-agy-dispatch-fn
                       (lambda (payload cb)
                         (push payload refine-payloads)
                         (funcall cb t (list :conversation-id "cid-ref")))))
                  (cl-letf (((symbol-function 'forge-cp-git-list-base-repos)
                             (lambda (&optional _wts) (list (cons "roaur/app" repo-app)))))
                    (let ((bs (forge-cp-agy--build-batch-session (list t-todo-1))))
                      (setq forge-cp-agy--batch-session bs)
                      (forge-cp-agy-batch-preset-refine)
                      (forge-cp-agy--execute-batch-dispatch
                       forge-cp-agy--batch-session
                       (lambda (res) (setq refine-summary res)))))
                  (should (= (plist-get refine-summary :ok-count) 1))
                  (should (null (plist-get (car refine-payloads) :worktree-path)))
                  (should (string-match-p "read-only refinement pass"
                                          (plist-get (car refine-payloads) :prompt))))
                ;; `U' clears all remaining marks
                (forge-cp-ui-unmark-all)
                (should (null (forge-cp-ui-marked-tickets)))))))
      (setq forge-cp-repo-directories orig-repo-dirs
            forge-cp-worktree-root orig-wt-root
            forge-cp-auto-transition-on-dispatch orig-auto-trans
            forge-cp-batch-report-display orig-report-disp)
      (delete-directory tmp-root t)
      (when (get-buffer report-buf-name) (kill-buffer report-buf-name))
      (when (buffer-live-p cp-buf) (kill-buffer cp-buf)))))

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

(ert-deftest forge-cp-test-release-please-and-done-crossref-isolation ()
  "Automated release-please PRs and Done/CLOSED cross-refs do not resurrect tickets."
  ;; 1. GraphQL parser skips timelineItems on Done/CLOSED issues and ignores release-please PRs.
  (let* ((json
          "{
            \"data\": {
              \"viewer\": {
                \"login\": \"roaur\",
                \"projectsV2\": {
                  \"nodes\": [{
                    \"number\": 1,
                    \"title\": \"Control Plane\",
                    \"closed\": false,
                    \"url\": \"https://github.com/users/roaur/projects/1\",
                    \"items\": {
                      \"nodes\": [
                        {
                          \"isArchived\": false,
                          \"fieldValueByName\": { \"name\": \"Done\" },
                          \"content\": {
                            \"__typename\": \"Issue\",
                            \"number\": 12,
                            \"title\": \"Organize by Repo first, then by issue\",
                            \"url\": \"https://github.com/roaur/forge-cp/issues/12\",
                            \"state\": \"CLOSED\",
                            \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" },
                            \"closedByPullRequestsReferences\": { \"nodes\": [] },
                            \"timelineItems\": {
                              \"nodes\": [
                                {
                                  \"source\": {
                                    \"__typename\": \"PullRequest\",
                                    \"number\": 32,
                                    \"title\": \"chore(main): release forge-cp 0.1.1\",
                                    \"url\": \"https://github.com/roaur/forge-cp/pull/32\",
                                    \"body\": \"## 0.1.1\\n* Organize by Repo (#12)\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"MERGEABLE\",
                                    \"reviewDecision\": null,
                                    \"headRefName\": \"release-please--branches--main--components--forge-cp\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" }
                                  }
                                },
                                {
                                  \"source\": {
                                    \"__typename\": \"PullRequest\",
                                    \"number\": 33,
                                    \"title\": \"Unrelated mention\",
                                    \"url\": \"https://github.com/roaur/forge-cp/pull/33\",
                                    \"body\": \"Follow-up to #12\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"MERGEABLE\",
                                    \"reviewDecision\": null,
                                    \"headRefName\": \"feat/unrelated\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" }
                                  }
                                }
                              ]
                            }
                          }
                        },
                        {
                          \"isArchived\": false,
                          \"fieldValueByName\": { \"name\": \"In Progress\" },
                          \"content\": {
                            \"__typename\": \"Issue\",
                            \"number\": 13,
                            \"title\": \"Active story\",
                            \"url\": \"https://github.com/roaur/forge-cp/issues/13\",
                            \"state\": \"OPEN\",
                            \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" },
                            \"closedByPullRequestsReferences\": { \"nodes\": [] },
                            \"timelineItems\": {
                              \"nodes\": [
                                {
                                  \"source\": {
                                    \"__typename\": \"PullRequest\",
                                    \"number\": 32,
                                    \"title\": \"chore(main): release forge-cp 0.1.1\",
                                    \"url\": \"https://github.com/roaur/forge-cp/pull/32\",
                                    \"body\": \"Mentions #13\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": false,
                                    \"mergeable\": \"MERGEABLE\",
                                    \"reviewDecision\": null,
                                    \"headRefName\": \"release-please--branches--main--components--forge-cp\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" }
                                  }
                                },
                                {
                                  \"source\": {
                                    \"__typename\": \"PullRequest\",
                                    \"number\": 34,
                                    \"title\": \"WIP story work\",
                                    \"url\": \"https://github.com/roaur/forge-cp/pull/34\",
                                    \"body\": \"\",
                                    \"state\": \"OPEN\",
                                    \"isDraft\": true,
                                    \"mergeable\": \"MERGEABLE\",
                                    \"reviewDecision\": null,
                                    \"headRefName\": \"gh-13/wip\",
                                    \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" }
                                  }
                                }
                              ]
                            }
                          }
                        }
                      ]
                    }
                  }]
                }
              },
              \"recentPRs\": {
                \"nodes\": [
                  {
                    \"number\": 32,
                    \"title\": \"chore(main): release forge-cp 0.1.1\",
                    \"url\": \"https://github.com/roaur/forge-cp/pull/32\",
                    \"body\": \"Closes #12\\nRefs #13\",
                    \"state\": \"OPEN\",
                    \"isDraft\": false,
                    \"mergeable\": \"MERGEABLE\",
                    \"reviewDecision\": null,
                    \"headRefName\": \"release-please--branches--main--components--forge-cp\",
                    \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" },
                    \"commits\": { \"nodes\": [] },
                    \"closingIssuesReferences\": {
                      \"nodes\": [{
                        \"number\": 12,
                        \"title\": \"Organize by Repo first, then by issue\",
                        \"url\": \"https://github.com/roaur/forge-cp/issues/12\",
                        \"state\": \"CLOSED\",
                        \"repository\": { \"nameWithOwner\": \"roaur/forge-cp\" }
                      }]
                    }
                  }
                ]
              }
            }
          }")
         (res (forge-cp-github-parse-response json))
         (prs (plist-get res :prs))
         (pr32 (cl-find 32 prs :key #'forge-cp-cr-number))
         (pr33 (cl-find 33 prs :key #'forge-cp-cr-number))
         (pr34 (cl-find 34 prs :key #'forge-cp-cr-number)))
    (should pr32)
    (should (null pr33))
    (should pr34)
    (should (equal (forge-cp-cr-ticket-id pr32) "UNLINKED"))
    (should (equal (forge-cp-cr-ticket-id pr34) "roaur/forge-cp#13"))
    (should (null (plist-get res :issue-metadata)))
    (should (equal (plist-get res :unenriched-pr-keys) '(("roaur/forge-cp" . 34)))))

  ;; 2. Pure joiner never resurrects Done/CLOSED tickets and keeps release-please UNLINKED.
  (let* ((t-done (forge-cp-ticket-create
                  :id "roaur/forge-cp#12" :short-id "forge-cp#12"
                  :repo "roaur/forge-cp" :number 12
                  :title "Organize by Repo" :board-status "Done" :state "CLOSED"))
         (t-active (forge-cp-ticket-create
                    :id "roaur/forge-cp#13" :short-id "forge-cp#13"
                    :repo "roaur/forge-cp" :number 13
                    :title "Active story" :board-status "In Progress" :state "OPEN"))
         (t-closed-archived (forge-cp-ticket-create
                             :id "roaur/forge-cp#10" :short-id "forge-cp#10"
                             :repo "roaur/forge-cp" :number 10
                             :title "Archived closed" :board-status "Active" :state "CLOSED"))
         (pr-rp (forge-cp-cr-create
                 :forge 'github :ticket-id "roaur/forge-cp#12"
                 :repo "roaur/forge-cp" :number 32
                 :title "chore(main): release forge-cp 0.1.1"
                 :body "Closes #12\nRefs #13"
                 :status 'open :mergeable 'mergeable :ci-status 'none
                 :branch "release-please--branches--main--components--forge-cp"))
         (pr-done-open (forge-cp-cr-create
                        :forge 'github :ticket-id "roaur/forge-cp#12"
                        :repo "roaur/forge-cp" :number 40
                        :title "Stale open PR on Done" :status 'open
                        :branch "gh-12/stale"))
         (pr-closed-offboard (forge-cp-cr-create
                              :forge 'github :ticket-id "roaur/forge-cp#10"
                              :repo "roaur/forge-cp" :number 41
                              :title "Open PR on CLOSED off-board" :status 'open
                              :branch "gh-10/stale"))
         (tickets (forge-cp-build-tickets
                   (list t-done t-active)
                   (list pr-rp pr-done-open pr-closed-offboard)
                   nil nil (list t-closed-archived)))
         (t13 (cl-find "roaur/forge-cp#13" tickets
                       :key #'forge-cp-ticket-id :test #'equal))
         (t-unlinked (cl-find "UNLINKED" tickets
                              :key #'forge-cp-ticket-id :test #'equal)))
    (should (equal (mapcar #'forge-cp-ticket-id tickets)
                   '("roaur/forge-cp#13" "UNLINKED")))
    (should (null (forge-cp-ticket-crs t13)))
    (should (= (length (forge-cp-ticket-crs t-unlinked)) 1))
    (should (= (forge-cp-cr-number (car (forge-cp-ticket-crs t-unlinked))) 32))
    ;; 3. UI ready predicate & next-action never show `✓ MERGE' for release-please PRs.
    (let ((rp-cr (car (forge-cp-ticket-crs t-unlinked))))
      (should-not (forge-cp-ui--cr-ready-p rp-cr))
      (should (equal (plist-get (forge-cp-ui--cr-next-action rp-cr) :label)
                     "● RELEASE"))
      (should (= (plist-get (forge-cp-ui--compute-kpis tickets) :ready) 0)))))

(provide 'forge-cp-test)
;;; forge-cp-test.el ends here
