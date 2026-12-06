;;; forge-cp-git-test.el --- ERT tests for forge-cp-git -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for git worktree, status, diffstat, and commit porcelain parsers.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-git)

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

(provide 'forge-cp-git-test)
;;; forge-cp-git-test.el ends here
