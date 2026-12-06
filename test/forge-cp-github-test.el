;;; forge-cp-github-test.el --- ERT tests for forge-cp-github -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for GitHub GraphQL normalization, partial scope errors, backfill
;; cache, Tier-2 PR parsers, open issues, issue creation, and Project v2 payloads.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-github)
(require 'forge-cp-ui)
(require 'forge-cp)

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
    (should (plist-get res :ok))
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
    (should-not (plist-get res :ok))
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
    (should-not (plist-get res :ok))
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
    (should (plist-get ok-res :ok))
    (should (null (plist-get ok-res :notice)))
    (should (null (plist-get missing-res :error)))
    (should-not (plist-get missing-res :ok))
    (should (equal (plist-get missing-res :notice)
                   "GitHub Project v2 #4 not found"))))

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
    (should (plist-get res :ok))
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
                    cache1 (list :ok nil :error "rate limit") nil "10:01:00")))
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

(defconst forge-cp-test--empty-project-json
  "{\"data\":{\"viewer\":{\"login\":\"roaur\",\"projectsV2\":{\"nodes\":[{\"number\":2,\"title\":\"Control Plane\",\"closed\":false,\"url\":\"https://github.com/users/roaur/projects/2\",\"items\":{\"nodes\":[]}}]}},\"recentPRs\":{\"nodes\":[]}}}"
  "Minimal ControlPlaneSync response with a resolved, empty Project v2 board.")

(ert-deftest forge-cp-test-github-parse-response-read-failures ()
  "Empty/malformed, scope, no-project, and parse failures are `:ok' nil."
  ;; Empty response, `data: null', and `data: {}' all carry a useful error.
  (dolist (json (list "{}"
                      "{\"data\": null}"
                      "{\"data\": {}}"))
    (let ((res (forge-cp-github-parse-response json)))
      (should-not (plist-get res :ok))
      (should (stringp (plist-get res :error)))
      (should (string-match-p "no data" (plist-get res :error)))))
  ;; Unparsable JSON hits the parse-error branch.
  (let ((res (forge-cp-github-parse-response "not-json")))
    (should-not (plist-get res :ok))
    (should (string-match-p "Failed to parse" (plist-get res :error))))
  ;; A top-level API error object surfaces its message, not a generic "no data".
  (let ((res (forge-cp-github-parse-response "{\"message\": \"Bad credentials\"}")))
    (should-not (plist-get res :ok))
    (should (string-match-p "GitHub API error: Bad credentials"
                            (plist-get res :error))))
  ;; Scope failure keeps the actionable notice instead of an error.
  (let ((res (forge-cp-github-parse-response
              "{\"errors\":[{\"type\":\"INSUFFICIENT_SCOPES\",\"message\":\"missing read:project\"}]}")))
    (should-not (plist-get res :ok))
    (should (string-match-p "read:project" (plist-get res :notice))))
  ;; Valid data with no project node is a no-project read failure.
  (let ((res (forge-cp-github-parse-response
              "{\"data\":{\"viewer\":{\"login\":\"roaur\",\"projectsV2\":{\"nodes\":[]}},\"recentPRs\":{\"nodes\":[]}}}")))
    (should-not (plist-get res :ok))
    (should (string-match-p "No open personal GitHub Project v2 board found"
                            (plist-get res :notice))))
  ;; A real project node with zero items is a legitimate empty board.
  (let ((res (forge-cp-github-parse-response forge-cp-test--empty-project-json)))
    (should (plist-get res :ok))
    (should (null (plist-get res :error)))
    (should (null (plist-get res :notice)))
    (should (equal (plist-get res :project-title) "Control Plane"))
    (should (null (plist-get res :board-tickets)))))

(ert-deftest forge-cp-test-github-partial-warning-with-valid-project-is-ok ()
  "Non-fatal partial GraphQL errors keep a resolved board as a successful read."
  (let* ((json (concat (substring forge-cp-test--empty-project-json 0 -1)
                       ",\"errors\":[{\"type\":\"FORBIDDEN\",\"message\":\"Resource protected by organization SAML enforcement.\"}]}"))
         (res (forge-cp-github-parse-response json)))
    (should (plist-get res :ok))
    (should (null (plist-get res :error)))
    (should (string-match-p "GitHub partial warning: .*SAML enforcement"
                            (plist-get res :notice)))
    (should (equal (plist-get res :project-title) "Control Plane"))))

(ert-deftest forge-cp-test-github-fetch-async-ok-contract ()
  "Every fetch-async failure branch returns `:ok' nil; success propagates `:ok'."
  (let ((result nil))
    (cl-labels
        ((run (proc-res)
           (setq result nil)
           (cl-letf (((symbol-function 'forge-cp-github--run-graphql-async)
                      (lambda (_query callback) (funcall callback proc-res))))
             (forge-cp-github-fetch-async (lambda (res) (setq result res))))
           result))
      ;; Process-level failure.
      (should-not (plist-get (run (list :exit-code 127 :stdout "" :stderr ""
                                       :error "boom")) :ok))
      ;; Authentication failure.
      (let ((auth (run (list :exit-code 1 :stdout "" :stderr "gh: not logged in"
                             :error nil))))
        (should-not (plist-get auth :ok))
        (should (string-match-p "auth login" (plist-get auth :error))))
      ;; Scope failure (stderr fallback) keeps the actionable notice.
      (let ((scope (run (list :exit-code 1 :stdout "" :stderr "read:project scope missing"
                              :error nil))))
        (should-not (plist-get scope :ok))
        (should (string-match-p "read:project" (plist-get scope :notice))))
      ;; Generic gh failure.
      (should-not (plist-get (run (list :exit-code 1 :stdout "" :stderr "unknown"
                                       :error nil)) :ok))
      ;; A successful parse propagates `:ok' t and clears error/notice.
      (let ((ok-res (run (list :exit-code 0 :stdout forge-cp-test--empty-project-json
                               :stderr "" :error nil))))
        (should (plist-get ok-res :ok))
        (should (null (plist-get ok-res :error)))
        (should (equal (plist-get ok-res :project-title) "Control Plane"))))))

(ert-deftest forge-cp-test-github-fetch-async-enrichment-gated-by-ok ()
  "PR enrichment runs only for `:ok' successful reads, never read failures."
  (let* ((payload
          "{\"data\":{\"viewer\":{\"login\":\"roaur\",\"projectsV2\":{\"nodes\":[{\"number\":2,\"title\":\"Board\",\"closed\":false,\"url\":\"https://github.com/users/roaur/projects/2\",\"items\":{\"nodes\":[{\"isArchived\":false,\"fieldValueByName\":{\"name\":\"In Progress\"},\"content\":{\"__typename\":\"Issue\",\"number\":7,\"title\":\"Story\",\"url\":\"https://github.com/roaur/app/issues/7\",\"state\":\"OPEN\",\"repository\":{\"nameWithOwner\":\"roaur/app\"},\"closedByPullRequestsReferences\":{\"nodes\":[{\"number\":99,\"title\":\"PR\",\"url\":\"https://github.com/roaur/app/pull/99\",\"state\":\"OPEN\",\"repository\":{\"nameWithOwner\":\"roaur/app\"}}]},\"timelineItems\":{\"nodes\":[]}}}]}}]}},\"recentPRs\":{\"nodes\":[]}}}")
         (scope-json
          (concat (substring payload 0 -1)
                  ",\"errors\":[{\"type\":\"INSUFFICIENT_SCOPES\",\"message\":\"missing read:project\"}]}"))
         (enrich-called nil)
         (result nil))
    (cl-labels
        ((run (proc-res)
           (setq result nil enrich-called nil)
           (cl-letf (((symbol-function 'forge-cp-github--run-graphql-async)
                      (lambda (_query callback) (funcall callback proc-res)))
                     ((symbol-function 'forge-cp-github-enrich-prs-async)
                      (lambda (_keys callback)
                        (setq enrich-called t)
                        (funcall callback nil))))
             (forge-cp-github-fetch-async (lambda (res) (setq result res))))
           (list result enrich-called)))
      ;; Successful read with a board stub PR: enrichment is attempted.
      (let* ((ok (run (list :exit-code 0 :stdout payload :stderr "" :error nil)))
             (ok-res (car ok)))
        (should (plist-get ok-res :ok))
        (should (equal (plist-get ok-res :unenriched-pr-keys)
                       '(("roaur/app" . 99))))
        (should (cadr ok)))
      ;; Scope read failure with the same payload: no enrichment, `:ok' nil.
      (let* ((scope (run (list :exit-code 0 :stdout scope-json :stderr "" :error nil)))
             (scope-res (car scope)))
        (should-not (plist-get scope-res :ok))
        (should (string-match-p "read:project" (plist-get scope-res :notice)))
        (should-not (cadr scope))))))

(provide 'forge-cp-github-test)
;;; forge-cp-github-test.el ends here
