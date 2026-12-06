;;; forge-cp-capture-test.el --- ERT tests for forge-cp-capture -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for contextual issue capture (code, region, Magit hunk,
;; compilation buffer), hl-todo annotation, cold-start auto-add, and Todo KPI.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-agy)
(require 'forge-cp-capture)
(require 'forge-cp)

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

(provide 'forge-cp-capture-test)
;;; forge-cp-capture-test.el ends here
