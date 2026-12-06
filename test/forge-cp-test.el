;;; forge-cp-test.el --- ERT test suite manifest for forge-cp -*- lexical-binding: t; -*-

;;; Commentary:
;; Thin manifest loading all per-module ERT test suites under `test/'.
;; Individual suites can also be loaded standalone:
;;   make test TEST_FILE=test/forge-cp-ui-test.el

;;; Code:

(require 'forge-cp-core-test)
(require 'forge-cp-git-test)
(require 'forge-cp-github-test)
(require 'forge-cp-pane-test)
(require 'forge-cp-compose-test)
(require 'forge-cp-agy-state-test)
(require 'forge-cp-triage-test)
(require 'forge-cp-ui-test)
(require 'forge-cp-inspect-test)
(require 'forge-cp-agy-test)
(require 'forge-cp-capture-test)
(require 'forge-cp-doom-test)
(require 'forge-cp-commands-test)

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
