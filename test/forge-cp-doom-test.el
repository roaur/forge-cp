;;; forge-cp-doom-test.el --- ERT tests for forge-cp-doom -*- lexical-binding: t; -*-

;;; Commentary:
;; Unit tests for Doom modeline attention radar, dashboard widget,
;; Marginalia/Embark issue picker integration, and Story workspace jump.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-agy)
(require 'forge-cp-doom)
(require 'forge-cp)

(defvar persp-mode)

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
                            ((symbol-function 'forge-cp-triage-prompt-status-for-ticket)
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

(provide 'forge-cp-doom-test)
;;; forge-cp-doom-test.el ends here
