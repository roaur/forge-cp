;;; forge-cp-triage-test.el --- ERT tests for forge-cp-triage -*- lexical-binding: t; -*-

;;; Commentary:
;; Standalone unit tests for Project v2 status transitions, default-status
;; resolution, auto-add, label diffing, and in-place issue body/labels/state/
;; checklist mutations (no dependency on `forge-cp-ui' or `forge-cp-inspect').

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'forge-cp-core)
(require 'forge-cp-github)
(require 'forge-cp-compose)
(require 'forge-cp-triage)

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
      (forge-cp-triage-transition-ticket-status on-board "In Progress")
      (should (equal (nreverse events)
                     '((:update-status "PVT_1" "PVTI_existing" "PVTSSF_1" "opt_ip")))))
    ;; 2. Off-board ticket without node-id resolves node-id -> adds item -> sets status.
    (setq events nil)
    (let ((off-board (forge-cp-ticket-create :id "roaur/app#2" :short-id "app#2"
                                             :repo "roaur/app" :number 2
                                             :board-status "Active"
                                             :project-item-id nil
                                             :node-id nil)))
      (forge-cp-triage-transition-ticket-status off-board "Done")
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
      (should (equal (forge-cp-triage-resolve-default-new-issue-status kanban) "Backlog"))
      (should (equal (forge-cp-triage-resolve-default-new-issue-status todo-board) "Todo"))
      (should (equal (forge-cp-triage-resolve-default-new-issue-status custom-board) "Triage"))
      (should-not (forge-cp-triage-resolve-default-new-issue-status nil)))
    (let ((forge-cp-default-new-issue-status "Ready"))
      (should (equal (forge-cp-triage-resolve-default-new-issue-status kanban) "Ready")))))

(ert-deftest forge-cp-test-auto-add-ticket-to-project ()
  "Auto-add delegates to `forge-cp-triage-transition-ticket-status' with Backlog."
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
    (cl-letf (((symbol-function 'forge-cp-triage-transition-ticket-status)
               (lambda (ticket status quiet-p &optional on-done)
                 (setq captured (list ticket status quiet-p))
                 (when (functionp on-done) (funcall on-done t nil))
                 t)))
      (should (forge-cp-triage-auto-add-ticket-to-project tkt))
      (should (equal (nth 1 captured) "Backlog"))
      (should (eq (nth 2 captured) t)))
    ;; Disabled via defcustom: graceful no-op and calls on-done with (nil nil).
    (let ((forge-cp-auto-add-created-issues nil)
          (cb-res :unset))
      (should-not (forge-cp-triage-auto-add-ticket-to-project
                   tkt (lambda (ok err) (setq cb-res (list ok err)))))
      (should (equal cb-res '(nil nil))))))

(ert-deftest forge-cp-test-triage-label-diff-and-issue-mutations ()
  "Issue body, labels, state, and checklist triage work standalone without UI/Inspect."
  (should (equal (forge-cp-triage-compute-label-diff
                  '("bug" "backend" "old")
                  '("backend" " enhancement " "bug" "enhancement"))
                 '(:add-labels ("enhancement") :remove-labels ("old"))))
  (let* ((tkt (forge-cp-ticket-create
               :id "roaur/forge-cp#26" :short-id "forge-cp#26"
               :repo "roaur/forge-cp" :number 26
               :title "Unified triage" :board-status "In Progress"
               :state "OPEN" :body "Plan\n- [ ] Step 1"
               :labels '("bug" "old")
               :checklist-done 0 :checklist-total 1))
         (patches nil)
         (edited-calls nil)
         (state-calls nil)
         (refresh-count 0)
         (after-hook-count 0)
         (forge-cp-triage--issue-edit-in-flight (make-hash-table :test 'equal))
         (forge-cp-triage-cached-detail-fn nil)
         (forge-cp-triage-after-mutation-hook (list (lambda () (cl-incf after-hook-count))))
         (forge-cp-ui-refresh-fn (lambda (&optional _force) (cl-incf refresh-count)))
         (forge-cp-ui-update-ticket-fn
          (lambda (tid patch &optional _fb)
            (push (cons tid patch) patches)))
         (forge-cp-triage-edit-issue-fn
          (lambda (repo num changes cb)
            (push (list repo num changes) edited-calls)
            (funcall cb t nil)))
         (forge-cp-triage-fetch-labels-fn
          (lambda (_repo cb)
            (funcall cb t '("bug" "enhancement" "old"))))
         (forge-cp-triage-set-issue-state-fn
          (lambda (repo num state cb &optional _reason)
            (push (list repo num state) state-calls)
            (funcall cb t nil)))
         (comp-buf nil))
    (unwind-protect
        (save-window-excursion
          ;; 1. Edit body via *forge-cp-compose*
          (cl-letf (((symbol-function 'forge-cp--display-in-right-pane)
                     (lambda (b) (switch-to-buffer b) (selected-window))))
            (forge-cp-triage-edit-body tkt)
            (setq comp-buf (get-buffer forge-cp-compose-buffer-name))
            (should (buffer-live-p comp-buf))
            (with-current-buffer comp-buf
              (should (equal (buffer-string) "Plan\n- [ ] Step 1"))
              (erase-buffer)
              (insert "Updated body")
              (forge-cp-compose-submit)))
          (should (equal (car edited-calls)
                         '("roaur/forge-cp" 26 (:body "Updated body"))))
          (should (equal (car patches)
                         '("roaur/forge-cp#26" :body "Updated body")))
          (should (= after-hook-count 1))
          (should (= refresh-count 1))
          ;; 2. Edit labels
          (cl-letf (((symbol-function 'completing-read-multiple)
                     (lambda (&rest _) '("bug" "enhancement"))))
            (forge-cp-triage-edit-labels tkt))
          (should (equal (car edited-calls)
                         '("roaur/forge-cp" 26
                           (:add-labels ("enhancement") :remove-labels ("old")))))
          (should (equal (car patches)
                         '("roaur/forge-cp#26" :labels ("bug" "enhancement"))))
          (should (= after-hook-count 2))
          ;; 3. Toggle issue state (OPEN -> CLOSED)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (forge-cp-triage-toggle-issue-state tkt))
          (should (equal (car state-calls) '("roaur/forge-cp" 26 closed)))
          (should (equal (car patches) '("roaur/forge-cp#26" :state "CLOSED")))
          (should (= after-hook-count 3))
          ;; 4. Checklist item toggle + rollback on failure
          (let ((local-updates nil))
            (forge-cp-triage-toggle-checklist-item
             tkt 0 (lambda (target new-body)
                     (push new-body local-updates)
                     (forge-cp-triage-apply-body-to-ticket target new-body)))
            (should (equal (car local-updates) "Plan\n- [x] Step 1"))
            (let ((forge-cp-triage-edit-issue-fn
                   (lambda (_r _n _c cb) (funcall cb nil "boom"))))
              (forge-cp-triage-toggle-checklist-item
               tkt 0 (lambda (target new-body)
                       (push new-body local-updates)
                       (forge-cp-triage-apply-body-to-ticket target new-body)))
              ;; Rolled back to original unchecked body
              (should (equal (car local-updates) "Plan\n- [ ] Step 1")))))
      (when (buffer-live-p comp-buf) (kill-buffer comp-buf)))))

(provide 'forge-cp-triage-test)
;;; forge-cp-triage-test.el ends here
