;;; forge-cp-agy-test.el --- ERT tests for forge-cp-agy -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for Antigravity path/project resolution, prompt assembly,
;; sidecar dispatch pipeline, worktree scoping, auto-transition, and batch fleet.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-agy)
(require 'forge-cp-commands)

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
                (let ((batch-opened nil))
                  (cl-letf (((symbol-function 'forge-cp-agy-open-batch-dispatch-menu)
                             (lambda (tkts) (setq batch-opened (mapcar #'forge-cp-ticket-id tkts)))))
                    (forge-cp-ui-send-to-antigravity nil)
                    (should (equal batch-opened '("roaur/app#2" "roaur/missing#4" "roaur/app#3")))))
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

(provide 'forge-cp-agy-test)
;;; forge-cp-agy-test.el ends here
