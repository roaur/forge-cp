;;; forge-cp-triage.el --- Project v2 status transitions & in-place issue triage -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Unified GitHub issue triage and Project v2 board mutations for `forge-cp':
;; - Project v2 status transitions, auto-transition on dispatch, and
;;   adding off-board issues to the active Project v2 board.
;; - In-place GitHub Issue editing (body via `*forge-cp-compose*', labels,
;;   close/reopen state, and Markdown task checklist toggling).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-compose)

;;;; Orchestrator Callbacks, Hooks & Test Seams

(defvar forge-cp-ui-project-meta-fn nil
  "Callback `(fn)' returning cached Project v2 metadata plist.")

(defvar forge-cp-ui-store-project-meta-fn nil
  "Callback `(fn meta-plist)' persisting fetched Project v2 metadata into cache.")

(defvar forge-cp-ui-set-notice-fn nil
  "Callback `(fn notice-str)' to surface a non-fatal header notice.")

(defvar forge-cp-ui-update-ticket-fn nil
  "Callback `(fn tid patch &optional fallback)' for optimistic ticket updates.")

(defvar forge-cp-ui-refresh-fn nil
  "Callback `(fn &optional force)' invoked to refresh data from `forge-cp'.")

(defvar forge-cp-ui-read-issue-fn nil
  "Optional `(fn prompt issues &rest opts)' for Marginalia/Embark picking.")

(defvar forge-cp-triage-fallback-meta-fn nil
  "Optional fallback `(fn)' returning UI buffer-local Project v2 metadata.")

(defvar forge-cp-triage-fallback-notice-fn nil
  "Optional fallback `(fn notice)' surfacing a header notice in the UI buffer.")

(defvar forge-cp-triage-cached-detail-fn nil
  "Optional `(fn ticket)' returning cached detail plist for TICKET.")

(defvar forge-cp-triage-after-mutation-hook nil
  "Normal hook run after a GitHub issue triage mutation succeeds.")

;; Testable async overrides for Project v2 & issue mutations
(defvar forge-cp-ui-add-project-item-fn nil
  "Optional override `(fn project-id content-id callback)' for tests.")

(defvar forge-cp-ui-update-project-status-fn nil
  "Optional override `(fn proj-id item-id field-id opt-id cb)' for tests.")

(defvar forge-cp-ui-fetch-issue-node-id-fn nil
  "Optional override `(fn repo number callback)' for tests.")

(defvar forge-cp-ui-fetch-open-issues-fn nil
  "Optional override `(fn repos callback)' for tests.")

(defvaralias 'forge-cp-inspect-fetch-issue-fn 'forge-cp-triage-fetch-issue-fn)
(defvar forge-cp-triage-fetch-issue-fn nil
  "Optional override `(fn repo number callback)' for tests.")

(defvaralias 'forge-cp-inspect-edit-issue-fn 'forge-cp-triage-edit-issue-fn)
(defvar forge-cp-triage-edit-issue-fn nil
  "Optional override `(fn repo number changes callback)' for tests.")

(defvaralias 'forge-cp-inspect-set-issue-state-fn 'forge-cp-triage-set-issue-state-fn)
(defvar forge-cp-triage-set-issue-state-fn nil
  "Optional override `(fn repo number state callback &optional reason)' for tests.")

(defvaralias 'forge-cp-inspect-fetch-labels-fn 'forge-cp-triage-fetch-labels-fn)
(defvar forge-cp-triage-fetch-labels-fn nil
  "Optional override `(fn repo callback)' for tests.")

(defvaralias 'forge-cp-inspect--issue-edit-in-flight 'forge-cp-triage--issue-edit-in-flight)
(defvar forge-cp-triage--issue-edit-in-flight (make-hash-table :test 'equal)
  "Set of ticket IDs currently saving an issue edit to GitHub.")

;;;; Project v2 Status Transitions & Board Triage

(defun forge-cp-triage--project-meta ()
  "Return cached Project v2 metadata plist (`:project-id', `:status-options')."
  (or (and (functionp forge-cp-ui-project-meta-fn)
           (funcall forge-cp-ui-project-meta-fn))
      (and (functionp forge-cp-triage-fallback-meta-fn)
           (funcall forge-cp-triage-fallback-meta-fn))))

(defalias 'forge-cp-ui--project-meta #'forge-cp-triage--project-meta)

(defun forge-cp-triage--find-status-option (status-options target-name)
  "Find `(CANONICAL-NAME . OPTION-ID)' in STATUS-OPTIONS matching TARGET-NAME."
  (when (and (stringp target-name) (not (string-empty-p (string-trim target-name))))
    (let ((needle (forge-cp--normalize-board-status target-name)))
      (cl-find-if (lambda (pair)
                    (string= (forge-cp--normalize-board-status (car pair)) needle))
                  status-options))))

(defalias 'forge-cp-ui--find-status-option #'forge-cp-triage--find-status-option)

(defun forge-cp-triage-resolve-default-new-issue-status (status-options)
  "Resolve the default Status column name for newly created issues.
Checks `forge-cp-default-new-issue-status' first, then \"Backlog\", \"Todo\",
\"Ready\", and finally the first non-\"Done\" entry in STATUS-OPTIONS."
  (when status-options
    (or (when-let* ((pref (and (stringp forge-cp-default-new-issue-status)
                               (forge-cp-triage--find-status-option
                                status-options forge-cp-default-new-issue-status))))
          (car pref))
        (cl-some (lambda (candidate)
                   (car (forge-cp-triage--find-status-option status-options candidate)))
                 '("Backlog" "Todo" "Ready"))
        (car (cl-find-if (lambda (pair)
                           (not (string= (forge-cp--normalize-board-status (car pair)) "done")))
                         status-options))
        (caar status-options))))

(defalias 'forge-cp-ui-resolve-default-new-issue-status #'forge-cp-triage-resolve-default-new-issue-status)

(defun forge-cp-triage-auto-add-ticket-to-project (ticket &optional on-done)
  "Automatically add newly created TICKET to the active Project v2 board.
Respects `forge-cp-auto-add-created-issues' and uses
`forge-cp-triage-resolve-default-new-issue-status' to pick the initial Status
column.  If disabled or Project v2 metadata is unavailable, invokes ON-DONE
with `(nil nil)' without signaling an error."
  (let* ((meta (and forge-cp-auto-add-created-issues
                    (forge-cp-triage--project-meta)))
         (options (plist-get meta :status-options))
         (target-status (forge-cp-triage-resolve-default-new-issue-status options)))
    (if (and ticket
             (plist-get meta :project-id)
             (plist-get meta :status-field-id)
             target-status)
        (forge-cp-triage-transition-ticket-status ticket target-status t on-done)
      (when (functionp on-done)
        (funcall on-done nil nil))
      nil)))

(defalias 'forge-cp-ui-auto-add-ticket-to-project #'forge-cp-triage-auto-add-ticket-to-project)

(defun forge-cp-triage--surface-project-notice (notice)
  "Display non-fatal NOTICE in `*forge-control-plane*' header and echo area."
  (when (and (stringp notice) (not (string-empty-p notice)))
    (cond
     ((functionp forge-cp-ui-set-notice-fn)
      (funcall forge-cp-ui-set-notice-fn notice))
     ((functionp forge-cp-triage-fallback-notice-fn)
      (funcall forge-cp-triage-fallback-notice-fn notice)))
    (message "forge-cp: %s" notice)))

(defalias 'forge-cp-ui--surface-project-notice #'forge-cp-triage--surface-project-notice)

(defun forge-cp-triage--completing-read-ordered (prompt candidates &optional default require-match)
  "Run `completing-read' preserving CANDIDATES display order."
  (let ((table (lambda (string pred action)
                 (if (eq action 'metadata)
                     '(metadata (display-sort-function . identity)
                                (cycle-sort-function . identity))
                   (complete-with-action action candidates string pred)))))
    (completing-read prompt table nil require-match nil nil default)))

(defalias 'forge-cp-ui--completing-read-ordered #'forge-cp-triage--completing-read-ordered)

(defun forge-cp-triage-transition-ticket-status (ticket target-status &optional quiet-p on-done)
  "Transition `forge-cp-ticket' TICKET to TARGET-STATUS on GitHub Project v2.
Automatically adds off-board issues to the active Project v2 board first (and
resolves their GraphQL `node-id' if missing).  When QUIET-P is non-nil,
returns nil silently instead of signaling `user-error' when Project v2 metadata
is unavailable.  Optional ON-DONE is invoked with `(OK-P ERROR-OR-NIL)'."
  (let* ((meta (forge-cp-triage--project-meta))
         (project-id (plist-get meta :project-id))
         (field-id (plist-get meta :status-field-id))
         (options (plist-get meta :status-options))
         (opt (forge-cp-triage--find-status-option options target-status))
         (repo (and ticket (forge-cp-ticket-repo ticket)))
         (num (and ticket (forge-cp-ticket-number ticket)))
         (tid (and ticket (forge-cp-ticket-id ticket))))
    (cond
     ((or (null ticket) (null repo) (not (integerp num)) (equal tid "UNLINKED"))
      (if quiet-p nil (user-error "Select a GitHub Issue Story first")))
     ((or (null project-id) (null field-id) (null options))
      (if quiet-p
          nil
        (user-error "GitHub Project v2 metadata unavailable — sync first (`gr') or check project scope")))
     ((null opt)
      (if quiet-p
          nil
        (user-error "Status %S is not configured on this Project v2 board" target-status)))
     (t
      (let* ((canonical-status (car opt))
             (option-id (cdr opt))
             (prev-status (forge-cp-ticket-board-status ticket))
             (prev-item-id (forge-cp-ticket-project-item-id ticket))
             (short-id (or (forge-cp-ticket-short-id ticket) tid))
             (add-fn (or forge-cp-ui-add-project-item-fn
                         #'forge-cp-github-add-project-item-async))
             (update-fn (or forge-cp-ui-update-project-status-fn
                            #'forge-cp-github-update-project-status-async))
             (node-fn (or forge-cp-ui-fetch-issue-node-id-fn
                          #'forge-cp-github-fetch-issue-node-id-async)))
        (cl-labels
            ((finish-fail (err-msg scope-err-p rollback-p)
               (when (and rollback-p (functionp forge-cp-ui-update-ticket-fn))
                 (funcall forge-cp-ui-update-ticket-fn
                          tid
                          (list :board-status prev-status
                                :project-item-id prev-item-id)))
               (if scope-err-p
                   (forge-cp-triage--surface-project-notice err-msg)
                 (message "forge-cp: failed to move %s → %s: %s"
                          short-id canonical-status (or err-msg "unknown error")))
               (when (functionp on-done)
                 (funcall on-done nil err-msg)))
             (apply-status (item-id)
               (when (functionp forge-cp-ui-update-ticket-fn)
                 (funcall forge-cp-ui-update-ticket-fn
                          tid
                          (list :board-status canonical-status
                                :project-item-id item-id)
                          ticket))
               (funcall
                update-fn project-id item-id field-id option-id
                (lambda (res)
                  (if (plist-get res :ok)
                      (progn
                        (message "forge-cp: moved %s → %s" short-id canonical-status)
                        (when (functionp forge-cp-ui-refresh-fn)
                          (funcall forge-cp-ui-refresh-fn t))
                        (when (functionp on-done)
                          (funcall on-done t nil)))
                    (finish-fail (plist-get res :error)
                                 (plist-get res :scope-error-p)
                                 t)))))
             (add-then-apply (node-id)
               (message "forge-cp: adding %s to Project v2..." short-id)
               (funcall
                add-fn project-id node-id
                (lambda (res)
                  (if (plist-get res :ok)
                      (apply-status (plist-get res :item-id))
                    (finish-fail (plist-get res :error)
                                 (plist-get res :scope-error-p)
                                 nil))))))
          (cond
           ((and (stringp prev-item-id) (not (string-empty-p prev-item-id)))
            (message "forge-cp: moving %s → %s..." short-id canonical-status)
            (apply-status prev-item-id))
           ((and (stringp (forge-cp-ticket-node-id ticket))
                 (not (string-empty-p (forge-cp-ticket-node-id ticket))))
            (add-then-apply (forge-cp-ticket-node-id ticket)))
           (t
            (message "forge-cp: resolving GraphQL node ID for %s..." short-id)
            (funcall
             node-fn repo num
             (lambda (ok node-or-err)
               (if ok
                   (progn
                     (when (functionp forge-cp-ui-update-ticket-fn)
                       (funcall forge-cp-ui-update-ticket-fn tid (list :node-id node-or-err)))
                     (add-then-apply node-or-err))
                 (finish-fail node-or-err nil nil))))))
          t))))))

(defalias 'forge-cp-ui-transition-ticket-status #'forge-cp-triage-transition-ticket-status)

(defun forge-cp-triage--resolve-active-status-name (&optional status-options)
  "Return preferred active status name from STATUS-OPTIONS, or \"In Progress\"."
  (or (cl-some (lambda (candidate)
                 (car (forge-cp-triage--find-status-option status-options candidate)))
               '("In Progress" "Active" "Doing"))
      "In Progress"))

(defalias 'forge-cp-ui--resolve-active-status-name #'forge-cp-triage--resolve-active-status-name)

(defun forge-cp-triage-maybe-auto-transition-ticket (ticket)
  "Auto-transition TICKET from `Backlog'/`Todo'/`Ready' to active if configured.
Returns non-nil if a transition was initiated, nil otherwise."
  (when (and forge-cp-auto-transition-on-dispatch
             ticket
             (forge-cp-ticket-repo ticket)
             (integerp (forge-cp-ticket-number ticket))
             (member (forge-cp--normalize-board-status
                      (forge-cp-ticket-board-status ticket))
                     '("todo" "backlog" "ready")))
    (let* ((options (plist-get (forge-cp-triage--project-meta) :status-options))
           (target (forge-cp-triage--resolve-active-status-name options)))
      (forge-cp-triage-transition-ticket-status ticket target t))))

(defalias 'forge-cp-ui-maybe-auto-transition-ticket #'forge-cp-triage-maybe-auto-transition-ticket)

(defun forge-cp-triage-prompt-status-for-ticket (ticket)
  "Prompt for a Project v2 Status option and transition TICKET."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket))
               (not (equal (forge-cp-ticket-id ticket) "UNLINKED")))
    (user-error "Move point to a GitHub Issue Story first"))
  (let* ((meta (forge-cp-triage--project-meta))
         (options (plist-get meta :status-options)))
    (unless (and (plist-get meta :project-id)
                 (plist-get meta :status-field-id)
                 options)
      (user-error "GitHub Project v2 metadata unavailable — sync first (`gr') or check project scope"))
    (let* ((names (mapcar #'car options))
           (cur (or (forge-cp-ticket-board-status ticket) ""))
           (cur-norm (forge-cp--normalize-board-status cur))
           (active-opt (cl-some (lambda (candidate)
                                  (car (forge-cp-triage--find-status-option options candidate)))
                                '("In Progress" "Active" "Doing")))
           (default-opt
            (cond
             ((member cur-norm '("todo" "backlog" "ready"))
              active-opt)
             ((member cur-norm '("in progress" "active" "doing"))
              (car (forge-cp-triage--find-status-option options "Done")))
             (t
              (or active-opt (car names)))))
           (verb (if (forge-cp-ticket-project-item-id ticket) "Status" "Add to board with Status"))
           (picked (forge-cp-triage--completing-read-ordered
                    (format "%s for %s [%s]: "
                            verb
                            (or (forge-cp-ticket-short-id ticket) (forge-cp-ticket-id ticket))
                            (if (string-empty-p cur) "off-board" cur))
                    names default-opt t)))
      (when (and (stringp picked) (not (string-empty-p picked)))
        (forge-cp-triage-transition-ticket-status ticket picked nil)))))

(defalias 'forge-cp-ui-prompt-status-for-ticket #'forge-cp-triage-prompt-status-for-ticket)

(defun forge-cp-triage--ticket-from-raw-id (raw)
  "Construct an off-board `forge-cp-ticket' from RAW `owner/repo#N' string."
  (let ((tid (string-trim (or raw ""))))
    (when-let* ((parsed (forge-cp-parse-ticket-id tid)))
      (forge-cp-ticket-create
       :id tid
       :short-id (forge-cp-ticket-short-id-from-id tid)
       :repo (car parsed)
       :number (cdr parsed)
       :title tid
       :board-status "Off-board"))))

(defun forge-cp-triage-add-issue-to-project (&optional ticket worktrees)
  "Add an existing GitHub issue to Project v2 and set its initial Status.
When TICKET is an off-board GitHub Issue, prompts for its Status directly;
otherwise fetches open issues across local repositories in WORKTREES (or
accepts `owner/repo#N')."
  (let ((meta (forge-cp-triage--project-meta)))
    (unless (and (plist-get meta :project-id)
                 (plist-get meta :status-field-id)
                 (plist-get meta :status-options))
      (user-error "GitHub Project v2 metadata unavailable — sync first (`gr') or check project scope")))
  (if (and ticket
           (forge-cp-ticket-repo ticket)
           (integerp (forge-cp-ticket-number ticket))
           (not (equal (forge-cp-ticket-id ticket) "UNLINKED"))
           (null (forge-cp-ticket-project-item-id ticket)))
      (forge-cp-triage-prompt-status-for-ticket ticket)
    (let* ((all-repos (forge-cp-git-list-base-repos worktrees))
           (gh-repos (cl-remove-if-not
                      (lambda (pair) (string-match-p "/" (car pair)))
                      all-repos))
           (repo-names (mapcar #'car gh-repos))
           (fetch-fn (or forge-cp-ui-fetch-open-issues-fn
                         #'forge-cp-github-fetch-open-issues-async)))
      (if (null repo-names)
          (let* ((raw (read-string "GitHub issue (owner/repo#N): "))
                 (parsed-tkt (forge-cp-triage--ticket-from-raw-id raw)))
            (unless parsed-tkt
              (user-error "Expected format owner/repo#N, got: %s" (string-trim raw)))
            (forge-cp-triage-prompt-status-for-ticket parsed-tkt))
        (message "forge-cp: fetching open issues across %d repos..." (length repo-names))
        (funcall
         fetch-fn repo-names
         (lambda (res)
           (if (not (plist-get res :ok))
               (message "forge-cp: failed to fetch open issues: %s"
                        (or (plist-get res :error) "unknown error"))
             (let* ((issues (plist-get res :issues))
                    (prompt (format "Add issue to Project v2 (%d open, or owner/repo#N): "
                                    (length issues)))
                    (chosen
                     (if (functionp forge-cp-ui-read-issue-fn)
                         (let ((sel (funcall forge-cp-ui-read-issue-fn
                                             prompt issues :allow-freeform t)))
                           (pcase (car sel)
                             (:ticket (cdr sel))
                             (:raw (forge-cp-triage--ticket-from-raw-id (cdr sel)))))
                       (let ((by-label (make-hash-table :test 'equal))
                             (labels nil))
                         (dolist (item issues)
                           (let ((lbl (format "%-32s  %s"
                                              (or (forge-cp-ticket-id item) "")
                                              (or (forge-cp-ticket-title item) ""))))
                             (puthash lbl item by-label)
                             (push lbl labels)))
                         (let ((picked (forge-cp-triage--completing-read-ordered
                                        prompt (nreverse labels) nil nil)))
                           (or (gethash picked by-label)
                               (forge-cp-triage--ticket-from-raw-id picked)))))))
               (if chosen
                   (forge-cp-triage-prompt-status-for-ticket chosen)
                 (user-error "Select an issue or enter owner/repo#N"))))))))))

;;;; In-Place GitHub Issue Triage (Body, Labels, State, Checklists)

(defun forge-cp-triage--cached-details (ticket)
  "Return cached Inspector detail plist for TICKET, or nil."
  (when (functionp forge-cp-triage-cached-detail-fn)
    (funcall forge-cp-triage-cached-detail-fn ticket)))

(defun forge-cp-triage--after-mutation (ok err success-msg)
  "Handle issue mutation completion: report status, run hooks, and refresh."
  (if (not ok)
      (message "forge-cp: GitHub action failed: %s" (or err "unknown error"))
    (message "forge-cp: %s" success-msg)
    (run-hooks 'forge-cp-triage-after-mutation-hook)
    (when (functionp forge-cp-ui-refresh-fn)
      (funcall forge-cp-ui-refresh-fn t))))

(defun forge-cp-triage-compute-label-diff (current-labels desired-labels)
  "Compute `(:add-labels LIST :remove-labels LIST)' between label lists.
Compares CURRENT-LABELS against DESIRED-LABELS after trimming and deduping."
  (cl-flet ((normalize (lst)
              (let ((seen (make-hash-table :test 'equal))
                    (out nil))
                (dolist (item lst)
                  (when (stringp item)
                    (let ((trimmed (string-trim item)))
                      (when (and (not (string-empty-p trimmed))
                                 (not (gethash trimmed seen)))
                        (puthash trimmed t seen)
                        (push trimmed out)))))
                (nreverse out))))
    (let* ((cur (normalize current-labels))
           (des (normalize desired-labels))
           (add (cl-remove-if (lambda (l) (member l cur)) des))
           (rem (cl-remove-if (lambda (l) (member l des)) cur)))
      (list :add-labels add :remove-labels rem))))

(defalias 'forge-cp-inspect-compute-label-diff #'forge-cp-triage-compute-label-diff)

(defun forge-cp-triage-apply-body-to-ticket (ticket new-body)
  "Return a copy of TICKET updated with NEW-BODY and checklist counts."
  (let ((chk (forge-cp-parse-markdown-checklist new-body))
        (updated (copy-forge-cp-ticket ticket)))
    (setf (forge-cp-ticket-body updated) new-body
          (forge-cp-ticket-checklist-done updated) (car chk)
          (forge-cp-ticket-checklist-total updated) (cdr chk))
    updated))

(defun forge-cp-triage-toggle-checklist-item (ticket idx &optional on-local-update)
  "Toggle Markdown task checkbox at 0-based IDX on TICKET via `gh issue edit'.
Optional ON-LOCAL-UPDATE is called with `(TARGET-TICKET BODY)' for optimistic
UI updates and rollback on error, returning the updated ticket struct."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket)))
    (user-error "Cannot edit checklist: issue repository/number unavailable"))
  (let* ((tid (forge-cp-ticket-id ticket))
         (repo (forge-cp-ticket-repo ticket))
         (num (forge-cp-ticket-number ticket))
         (short-id (or (forge-cp-ticket-short-id ticket) tid)))
    (when (gethash tid forge-cp-triage--issue-edit-in-flight)
      (user-error "An issue update for %s is already in progress" short-id))
    (let* ((cached (forge-cp-triage--cached-details ticket))
           (cur-body (or (and cached (plist-get cached :body))
                         (forge-cp-ticket-body ticket)
                         ""))
           (toggled (forge-cp-toggle-markdown-checklist-item cur-body idx)))
      (unless toggled
        (user-error "Could not locate task item #%d in issue body" (1+ idx)))
      (let* ((new-body (car toggled))
             (checked-p (cdr toggled))
             (edit-fn (or forge-cp-triage-edit-issue-fn
                          #'forge-cp-github-edit-issue-async))
             (updated-tkt (if (functionp on-local-update)
                              (or (funcall on-local-update ticket new-body) ticket)
                            (forge-cp-triage-apply-body-to-ticket ticket new-body))))
        (puthash tid t forge-cp-triage--issue-edit-in-flight)
        (when (functionp forge-cp-ui-update-ticket-fn)
          (funcall forge-cp-ui-update-ticket-fn tid (list :body new-body)))
        (message "forge-cp: %s task #%d on %s..."
                 (if checked-p "checking" "unchecking") (1+ idx) short-id)
        (funcall
         edit-fn repo num (list :body new-body)
         (lambda (ok err)
           (remhash tid forge-cp-triage--issue-edit-in-flight)
           (if ok
               (progn
                 (message "forge-cp: %s task #%d on %s"
                          (if checked-p "checked" "unchecked") (1+ idx) short-id)
                 (when (functionp forge-cp-ui-refresh-fn)
                   (funcall forge-cp-ui-refresh-fn t)))
             (when (functionp on-local-update)
               (funcall on-local-update updated-tkt cur-body))
             (when (functionp forge-cp-ui-update-ticket-fn)
               (funcall forge-cp-ui-update-ticket-fn tid (list :body cur-body)))
             (message "forge-cp: failed to update checklist on %s: %s"
                      short-id (or err "unknown error")))))))))

(defun forge-cp-triage-edit-body (ticket)
  "Edit GitHub Issue body for `forge-cp-ticket' TICKET in `*forge-cp-compose*'."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket))
               (not (equal (forge-cp-ticket-id ticket) "UNLINKED")))
    (user-error "No GitHub Issue associated with this Story"))
  (let* ((tid (forge-cp-ticket-id ticket))
         (repo (forge-cp-ticket-repo ticket))
         (num (forge-cp-ticket-number ticket))
         (short-id (or (forge-cp-ticket-short-id ticket) tid))
         (cached (forge-cp-triage--cached-details ticket))
         (known-body (or (and cached (plist-get cached :ok) (plist-get cached :body))
                         (forge-cp-ticket-body ticket)))
         (edit-fn (or forge-cp-triage-edit-issue-fn
                      #'forge-cp-github-edit-issue-async))
         (open-editor
          (lambda (initial-body)
            (forge-cp-compose-open
             (format "Edit Issue %s#%d body" repo num)
             t
             (lambda (new-body)
               (message "forge-cp: updating %s body..." short-id)
               (funcall
                edit-fn repo num (list :body new-body)
                (lambda (ok err)
                  (when ok
                    (when (functionp forge-cp-ui-update-ticket-fn)
                      (funcall forge-cp-ui-update-ticket-fn tid (list :body new-body))))
                  (forge-cp-triage--after-mutation
                   ok err (format "Updated body for %s" short-id)))))
             (or initial-body "")))))
    (if (stringp known-body)
        (funcall open-editor known-body)
      (message "forge-cp: loading current body for %s..." short-id)
      (let ((fetch-fn (or forge-cp-triage-fetch-issue-fn
                          #'forge-cp-github-fetch-issue-details-async)))
        (funcall fetch-fn repo num
                 (lambda (res)
                   (if (plist-get res :ok)
                       (funcall open-editor (or (plist-get res :body) ""))
                     (message "forge-cp: failed to load %s body: %s"
                              short-id (or (plist-get res :error) "unknown error")))))))))

(defun forge-cp-triage-edit-labels (ticket)
  "Edit GitHub Issue labels for `forge-cp-ticket' TICKET."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket))
               (not (equal (forge-cp-ticket-id ticket) "UNLINKED")))
    (user-error "No GitHub Issue associated with this Story"))
  (let* ((tid (forge-cp-ticket-id ticket))
         (repo (forge-cp-ticket-repo ticket))
         (num (forge-cp-ticket-number ticket))
         (short-id (or (forge-cp-ticket-short-id ticket) tid))
         (cached (forge-cp-triage--cached-details ticket))
         (cur-labels (if (and cached (plist-member cached :labels))
                         (plist-get cached :labels)
                       (forge-cp-ticket-labels ticket)))
         (fetch-labels-fn (or forge-cp-triage-fetch-labels-fn
                              #'forge-cp-github-fetch-repo-labels-async))
         (edit-fn (or forge-cp-triage-edit-issue-fn
                      #'forge-cp-github-edit-issue-async)))
    (message "forge-cp: loading labels for %s..." repo)
    (funcall
     fetch-labels-fn repo
     (lambda (ok repo-labels-or-err)
       (let* ((all-candidates (cl-remove-duplicates
                               (append (when ok repo-labels-or-err) cur-labels)
                               :test #'equal))
              (initial (string-join (or cur-labels nil) ","))
              (picked (completing-read-multiple
                       (format "Labels for %s (comma-separated): " short-id)
                       all-candidates nil nil initial))
              (diff (forge-cp-triage-compute-label-diff cur-labels picked))
              (add (plist-get diff :add-labels))
              (rem (plist-get diff :remove-labels)))
         (if (and (null add) (null rem))
             (message "forge-cp: labels unchanged for %s" short-id)
           (let ((final-labels
                  (cl-remove-duplicates
                   (append (cl-remove-if (lambda (l) (member l rem)) cur-labels) add)
                   :test #'equal)))
             (message "forge-cp: updating labels on %s..." short-id)
             (funcall
              edit-fn repo num (list :add-labels add :remove-labels rem)
              (lambda (edit-ok edit-err)
                (when edit-ok
                  (when (functionp forge-cp-ui-update-ticket-fn)
                    (funcall forge-cp-ui-update-ticket-fn tid (list :labels final-labels))))
                (forge-cp-triage--after-mutation
                 edit-ok edit-err (format "Updated labels on %s" short-id)))))))))))

(defun forge-cp-triage-toggle-issue-state (ticket)
  "Close or reopen the GitHub Issue for `forge-cp-ticket' TICKET."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket))
               (not (equal (forge-cp-ticket-id ticket) "UNLINKED")))
    (user-error "No GitHub Issue associated with this Story"))
  (let* ((tid (forge-cp-ticket-id ticket))
         (repo (forge-cp-ticket-repo ticket))
         (num (forge-cp-ticket-number ticket))
         (short-id (or (forge-cp-ticket-short-id ticket) tid))
         (cached (forge-cp-triage--cached-details ticket))
         (cur-state (or (and cached (plist-get cached :state))
                        (forge-cp-ticket-state ticket)
                        "OPEN"))
         (is-closed (string= (upcase cur-state) "CLOSED"))
         (target-state (if is-closed 'open 'closed))
         (target-state-str (if is-closed "OPEN" "CLOSED"))
         (verb (if is-closed "Reopen" "Close"))
         (gerund (if is-closed "reopening" "closing"))
         (past (if is-closed "Reopened" "Closed"))
         (state-fn (or forge-cp-triage-set-issue-state-fn
                       #'forge-cp-github-set-issue-state-async)))
    (when (y-or-n-p (format "%s GitHub issue %s? " verb short-id))
      (message "forge-cp: %s %s..." gerund short-id)
      (funcall
       state-fn repo num target-state
       (lambda (ok err)
         (when ok
           (when (functionp forge-cp-ui-update-ticket-fn)
             (funcall forge-cp-ui-update-ticket-fn tid (list :state target-state-str))))
         (forge-cp-triage--after-mutation
          ok err (format "%s %s" past short-id)))))))

(provide 'forge-cp-triage)
;;; forge-cp-triage.el ends here
