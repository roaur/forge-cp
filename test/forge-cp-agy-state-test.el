;;; forge-cp-agy-state-test.el --- ERT tests for forge-cp-agy-state -*- lexical-binding: t; -*-

;;; Commentary:
;; Standalone unit tests for Antigravity Desktop hook state reading,
;; `/mnt/' case normalization, alert acknowledgement, change hook, and polling
;; (no dependency on `forge-cp-ui' or `forge-cp-agy').

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-agy-state)

(ert-deftest forge-cp-test-antigravity-hook-states-and-ack ()
  (let* ((tmp-dir (make-temp-file "forge-cp-agy-state-test-" t))
         (now (float (truncate (float-time))))
         (forge-cp-agy-state--acked (make-hash-table :test 'equal))
         (forge-cp-agy-state--states nil))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "conv-1.json" tmp-dir)
            (insert (format "{\"conversationId\":\"conv-1\",\"workspaces\":[\"/mnt/c/users/roman/git/worktrees/ha-collector/gh-1-fix\"],\"status\":\"running\",\"updatedAt\":%.2f}" now)))
          (with-temp-file (expand-file-name "conv-2.json" tmp-dir)
            (insert (format "{\"conversationId\":\"conv-2\",\"workspaces\":[\"/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix\"],\"status\":\"waiting\",\"updatedAt\":%.2f}" now)))
          (let ((states (forge-cp-agy-state-read tmp-dir now)))
            (setq forge-cp-agy-state--states states)
            ;; Case-insensitive matching under /mnt/c/
            (let ((s1 (forge-cp-agy-state-status-for-path
                       "/mnt/c/Users/roman/git/worktrees/ha-collector/gh-1-fix"))
                  (s2 (forge-cp-agy-state-status-for-path
                       "/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix")))
              (should (eq (plist-get s1 :status) 'running))
              (should (eq (plist-get s2 :status) 'waiting))
              ;; Acking clears waiting until a newer updatedAt arrives
              (puthash "conv-2" now forge-cp-agy-state--acked)
              (should (null (forge-cp-agy-state-status-for-path
                             "/mnt/c/Users/roman/git/worktrees/homelab-infra/ha-collector-1-fix"))))))
      (delete-directory tmp-dir t))))

(ert-deftest forge-cp-test-agy-state-poll-and-ack-hook ()
  "Polling and CR acknowledgement fire `forge-cp-agy-state-change-hook' only on changes."
  (let* ((tmp-dir (make-temp-file "forge-cp-agy-poll-" t))
         (wt-dir (make-temp-file "forge-cp-agy-wt-" t))
         (now (float (truncate (float-time))))
         (forge-cp-antigravity-state-dir tmp-dir)
         (forge-cp-agy-state--acked (make-hash-table :test 'equal))
         (forge-cp-agy-state--states nil)
         (hook-count 0)
         (forge-cp-agy-state-change-hook (list (lambda () (cl-incf hook-count)))))
    (unwind-protect
        (progn
          (with-temp-file (expand-file-name "conv-poll.json" tmp-dir)
            (insert (format "{\"conversationId\":\"conv-poll\",\"workspaces\":[%S],\"status\":\"waiting\",\"updatedAt\":%.2f}"
                            (directory-file-name wt-dir) now)))
          ;; First poll detects state change and fires hook
          (should (forge-cp-agy-state-poll))
          (should (= hook-count 1))
          ;; Second poll with identical state is a no-op
          (should-not (forge-cp-agy-state-poll))
          (should (= hook-count 1))
          ;; Acking CR clears waiting alert and fires hook
          (let* ((wt (forge-cp-worktree-create
                      :repo "roaur/app" :repo-root "/tmp/app"
                      :branch "gh-1/agy" :path wt-dir))
                 (cr (forge-cp-cr-create
                      :forge 'github :ticket-id "roaur/app#1"
                      :repo "roaur/app" :number 1
                      :title "PR" :status 'open :branch "gh-1/agy"
                      :worktree wt)))
            (should (forge-cp-agy-state-ack-for-cr cr))
            (should (= hook-count 2))
            (should (null (forge-cp-agy-state-status-for-path wt-dir)))
            ;; Re-acking when already cleared is a no-op
            (should-not (forge-cp-agy-state-ack-for-cr cr))
            (should (= hook-count 2))))
      (delete-directory wt-dir t)
      (delete-directory tmp-dir t))))

(provide 'forge-cp-agy-state-test)
;;; forge-cp-agy-state-test.el ends here
