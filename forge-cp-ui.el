;;; forge-cp-ui.el --- Magit-section renderer, faces, KPIs & context helpers -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Mission Control board renderer (`*forge-control-plane*') built on
;; `magit-section': faces, section classes, KPI pills & composable filters,
;; Tier-2 lazy CR detail cache, section context helpers, and Todo mark state.
;; Interactive commands, keymaps, Transients, and `forge-control-plane-mode'
;; live in `forge-cp-commands.el'.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'magit-section)
(require 'subr-x)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-pane)
(require 'forge-cp-agy-state)
(require 'forge-cp-triage)

;;;; External Declarations

;; Runtime-loaded `[mouse-1]' pill handlers defined in `forge-cp-commands'.
(declare-function forge-cp-dispatch "forge-cp-commands" ())
(declare-function forge-cp-ui-toggle-kpi-slice "forge-cp-commands" (slice))
(declare-function forge-cp-ui-toggle-repo-filter "forge-cp-commands" (repo))

;;;; Constants & Buffer-Local State

(defvar-local forge-cp-ci-repo nil
  "Repository \"owner/repo\" associated with a `*forge-cp-ci:*' log buffer.")
(put 'forge-cp-ci-repo 'permanent-local t)

(defvar-local forge-cp-ui--tickets nil
  "Currently rendered list of `forge-cp-ticket' structs.")

(defvar-local forge-cp-ui--include-todo nil
  "Non-nil when \"Todo\" board stories are included in the view.")

(defvar-local forge-cp-ui--active-filter nil
  "Primary active KPI filter symbol, or nil for all.
Kept in sync with `forge-cp-ui--active-filters'.")

(defvar-local forge-cp-ui--active-filters nil
  "List of active composable KPI filter symbols:
`'attention', `'ci-fail', `'ready', `'active', `'todo'.")

(defvar-local forge-cp-ui--repo-filter nil
  "Active repository filter (\"owner/repo\" or short name), or nil for all repos.")

(defvar-local forge-cp-ui--group-by nil
  "Active board grouping mode: `'story' or `'repo'.
Defaults to `forge-cp-default-grouping'.")

(defvar-local forge-cp-ui--meta nil
  "Header metadata plist (`:project-title', `:last-sync', `:syncing', etc.).")

(defvar-local forge-cp-ui--cached-worktrees nil
  "Most recent list of scanned `forge-cp-worktree' structs.")

(defvar-local forge-cp-ui--marked-ticket-ids nil
  "Ordered list of marked `Todo' ticket IDs in `*forge-control-plane*'.")

(defvar forge-cp-ui--detail-cache (make-hash-table :test 'equal)
  "Tier-2 cache mapping CR state keys to `(:files LIST :commits LIST)'.")

(defvar forge-cp-ui--detail-in-flight (make-hash-table :test 'equal)
  "Set of CR identity keys currently fetching Tier-2 details.")

(defvar forge-cp-ui-rebuild-fn nil
  "Callback `(fn include-todo-p)' invoked to rebuild tickets from cached data.")

(defvar forge-cp-ui-add-worktree-fn nil
  "Callback `(fn worktree)' to optimistically register a newly created worktree.")

;;;; Faces

(defface forge-cp-header-title
  '((t :inherit bold :height 1.15))
  "Face for the control plane banner title."
  :group 'forge-cp)

(defface forge-cp-header-meta
  '((t :inherit font-lock-comment-face))
  "Face for secondary header metadata."
  :group 'forge-cp)

(defface forge-cp-notice
  '((t :inherit warning :weight semi-bold))
  "Face for actionable notices in the control plane header."
  :group 'forge-cp)

(defface forge-cp-error
  '((t :inherit error :weight bold))
  "Face for errors in the control plane header."
  :group 'forge-cp)

(defface forge-cp-ticket-id
  '((t :inherit magit-section-heading :weight bold))
  "Face for ticket short IDs."
  :group 'forge-cp)

(defface forge-cp-ticket-status-active
  '((t :inherit font-lock-keyword-face :weight semi-bold))
  "Face for active / In Progress ticket status labels."
  :group 'forge-cp)

(defface forge-cp-ticket-status-todo
  '((t :inherit font-lock-comment-face))
  "Face for Todo ticket status labels."
  :group 'forge-cp)

(defface forge-cp-status-not-opened
  '((t :inherit font-lock-string-face :weight bold))
  "Face for NOT OPENED CR state."
  :group 'forge-cp)

(defface forge-cp-status-draft
  '((t :inherit font-lock-comment-face :weight bold))
  "Face for DRAFT CR state."
  :group 'forge-cp)

(defface forge-cp-status-open
  '((t :inherit success :weight bold))
  "Face for OPEN CR state."
  :group 'forge-cp)

(defface forge-cp-status-merged
  '((t :inherit font-lock-constant-face :weight bold))
  "Face for MERGED CR state."
  :group 'forge-cp)

(defface forge-cp-status-closed
  '((t :inherit error :weight bold))
  "Face for CLOSED CR state."
  :group 'forge-cp)

(defface forge-cp-ci-pass
  '((t :inherit success :weight bold))
  "Face for CI PASS badge."
  :group 'forge-cp)

(defface forge-cp-ci-fail
  '((t :inherit error :weight bold))
  "Face for CI FAIL badge."
  :group 'forge-cp)

(defface forge-cp-ci-running
  '((t :inherit warning :weight bold))
  "Face for CI RUN badge."
  :group 'forge-cp)

(defface forge-cp-ci-none
  '((t :inherit font-lock-comment-face))
  "Face for CI neutral/skipped badge."
  :group 'forge-cp)

(defface forge-cp-term-badge
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for the live `[term]' worktree indicator."
  :group 'forge-cp)

(defface forge-cp-agent-run
  '((t :inherit warning :weight bold))
  "Face for an actively streaming `[agent:run]' badge."
  :group 'forge-cp)

(defface forge-cp-agent-wait
  '((t :inherit error :weight bold :inverse-video t))
  "Face for an attention-needing `[agent:wait!]' badge."
  :group 'forge-cp)

(defface forge-cp-agent-active
  '((t :inherit font-lock-builtin-face :weight bold))
  "Face for a live `[agent]' TUI badge."
  :group 'forge-cp)

(defface forge-cp-local-dirty
  '((t :inherit warning :weight bold))
  "Face for dirty local worktree indicator."
  :group 'forge-cp)

(defface forge-cp-branch
  '((t :inherit font-lock-variable-name-face))
  "Face for git branch names."
  :group 'forge-cp)

(defface forge-cp-kpi-active
  '((t :inherit highlight :weight bold :inverse-video t))
  "Face for an active KPI filter pill in the header strip."
  :group 'forge-cp)

(defface forge-cp-stale-warn
  '((t :inherit warning :weight semi-bold))
  "Face for stale active PR/branch age indicators."
  :group 'forge-cp)

(defface forge-cp-mark
  '((t :inherit warning :weight bold))
  "Face for Magit/Dired-style `*` selection marks on Todo Stories."
  :group 'forge-cp)

(defface forge-cp-story-header
  '((((class color) (min-colors 256) (background dark))
     :background "#252932" :overline "#3b4252" :extend t)
    (((class color) (min-colors 256) (background light))
     :background "#eaedf2" :overline "#cbd2dc" :extend t)
    (t :inherit magit-section-heading :extend t))
  "Full-width shaded banner face for active Story and Repo card headers."
  :group 'forge-cp)

(defface forge-cp-story-header-todo
  '((((class color) (min-colors 256) (background dark))
     :background "#1d2028" :overline "#2e3440" :extend t)
    (((class color) (min-colors 256) (background light))
     :background "#f2f4f7" :overline "#d8dee9" :extend t)
    (t :inherit font-lock-comment-face :extend t))
  "Subtle muted banner face for Todo Story card headers."
  :group 'forge-cp)

(defface forge-cp-tree-gutter
  '((((class color) (min-colors 256) (background dark))
     :foreground "#4c566a")
    (((class color) (min-colors 256) (background light))
     :foreground "#aeb7c4")
    (t :inherit shadow))
  "Subtle face for vertical tree connectors inside Story/Repo cards."
  :group 'forge-cp)

(defface forge-cp-dimmed
  '((t :inherit shadow))
  "Dimmed face for completed (MERGED/CLOSED) CR rows."
  :group 'forge-cp)

(defface forge-cp-action-urgent
  '((t :inherit error :weight bold :inverse-video t))
  "Face for urgent agent-waiting/error action pills."
  :group 'forge-cp)

(defface forge-cp-action-error
  '((t :inherit error :weight bold))
  "Face for failing CI, conflict, and changes-requested action pills."
  :group 'forge-cp)

(defface forge-cp-action-warn
  '((t :inherit warning :weight bold))
  "Face for in-flight review, comment, CI-run, and agent-run action pills."
  :group 'forge-cp)

(defface forge-cp-action-ready
  '((t :inherit success :weight bold))
  "Face for merge-ready action pills."
  :group 'forge-cp)

(defface forge-cp-action-info
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for local-actionable (open PR / dirty) action pills."
  :group 'forge-cp)

(defface forge-cp-action-muted
  '((t :inherit font-lock-comment-face))
  "Face for low-priority or terminal action pills."
  :group 'forge-cp)

(defface forge-cp-repo-0
  '((((class color) (background dark))  :foreground "#56b6c2" :weight bold)
    (((class color) (background light)) :foreground "#0b7285" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 0 (cyan/teal)."
  :group 'forge-cp)

(defface forge-cp-repo-1
  '((((class color) (background dark))  :foreground "#e5c07b" :weight bold)
    (((class color) (background light)) :foreground "#b45309" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 1 (amber)."
  :group 'forge-cp)

(defface forge-cp-repo-2
  '((((class color) (background dark))  :foreground "#c678dd" :weight bold)
    (((class color) (background light)) :foreground "#7e22ce" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 2 (violet)."
  :group 'forge-cp)

(defface forge-cp-repo-3
  '((((class color) (background dark))  :foreground "#98c379" :weight bold)
    (((class color) (background light)) :foreground "#15803d" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 3 (green)."
  :group 'forge-cp)

(defface forge-cp-repo-4
  '((((class color) (background dark))  :foreground "#61afef" :weight bold)
    (((class color) (background light)) :foreground "#1d4ed8" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 4 (blue)."
  :group 'forge-cp)

(defface forge-cp-repo-5
  '((((class color) (background dark))  :foreground "#e06c75" :weight bold)
    (((class color) (background light)) :foreground "#be123c" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 5 (rose)."
  :group 'forge-cp)

(defface forge-cp-repo-6
  '((((class color) (background dark))  :foreground "#d19a66" :weight bold)
    (((class color) (background light)) :foreground "#c2410c" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 6 (orange)."
  :group 'forge-cp)

(defface forge-cp-repo-7
  '((((class color) (background dark))  :foreground "#7dcfff" :weight bold)
    (((class color) (background light)) :foreground "#0369a1" :weight bold)
    (t :inherit bold))
  "Deterministic repository accent color 7 (sky)."
  :group 'forge-cp)

(defconst forge-cp-ui--repo-palette
  [forge-cp-repo-0
   forge-cp-repo-1
   forge-cp-repo-2
   forge-cp-repo-3
   forge-cp-repo-4
   forge-cp-repo-5
   forge-cp-repo-6
   forge-cp-repo-7]
  "Vector of theme-aware faces used for deterministic per-repository coloring.")

;;;; Magit Section Classes & Stable Identity Methods

(defclass forge-cp-root-section (magit-section) ())
(defclass forge-cp-repo-section (magit-section) ())
(defclass forge-cp-ticket-section (magit-section) ())
(defclass forge-cp-cr-section (magit-section) ())
(defclass forge-cp-checks-group-section (magit-section) ())
(defclass forge-cp-check-section (magit-section) ())
(defclass forge-cp-files-group-section (magit-section) ())
(defclass forge-cp-file-section (magit-section) ())
(defclass forge-cp-commits-group-section (magit-section) ())
(defclass forge-cp-commit-section (magit-section) ())

(cl-defmethod magit-section-ident-value ((section forge-cp-repo-section))
  "Return stable identity string for a repository group SECTION."
  (or (plist-get (oref section value) :repo) "unknown"))

(cl-defmethod magit-section-ident-value ((section forge-cp-ticket-section))
  "Return stable identity string for a ticket SECTION."
  (forge-cp-ticket-id (oref section value)))

(defun forge-cp-ui-cr-ident (cr)
  "Return stable identity string for CR."
  (format "%s:%s:%s"
          (or (forge-cp-cr-repo cr) "")
          (or (forge-cp-cr-number cr) "local")
          (or (forge-cp-cr-branch cr) "")))

(cl-defmethod magit-section-ident-value ((section forge-cp-cr-section))
  "Return stable identity string for a CR SECTION."
  (forge-cp-ui-cr-ident (oref section value)))

(cl-defmethod magit-section-ident-value ((section forge-cp-checks-group-section))
  "Return stable identity string for a checks group SECTION."
  (oref section value))

(cl-defmethod magit-section-ident-value ((section forge-cp-check-section))
  "Return stable identity string for a CI check SECTION."
  (forge-cp-check-name (oref section value)))

(cl-defmethod magit-section-ident-value ((section forge-cp-files-group-section))
  "Return stable identity string for a files group SECTION."
  (oref section value))

(cl-defmethod magit-section-ident-value ((section forge-cp-file-section))
  "Return stable identity string for a changed-file SECTION."
  (forge-cp-file-change-path (oref section value)))

(cl-defmethod magit-section-ident-value ((section forge-cp-commits-group-section))
  "Return stable identity string for a commits group SECTION."
  (oref section value))

(cl-defmethod magit-section-ident-value ((section forge-cp-commit-section))
  "Return stable identity string for a commit SECTION."
  (forge-cp-commit-sha (oref section value)))

;;;; Antigravity Hook State Subscription

(defun forge-cp-ui--on-agy-state-change ()
  "Re-render `*forge-control-plane*' if visible when Antigravity states change."
  (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
    (when (and (buffer-live-p cp-buf) (get-buffer-window cp-buf t))
      (with-current-buffer cp-buf
        (forge-cp-ui-render forge-cp-ui--tickets
                            forge-cp-ui--meta
                            forge-cp-ui--cached-worktrees)))))

(add-hook 'forge-cp-agy-state-change-hook #'forge-cp-ui--on-agy-state-change)

;;;; Formatting & Section Rendering

(defun forge-cp-ui--format-cr-status (status)
  "Return propertized status pill string for CR STATUS."
  (pcase status
    ('not-opened (propertize "NOT OPENED" 'font-lock-face 'forge-cp-status-not-opened))
    ('draft      (propertize "DRAFT     " 'font-lock-face 'forge-cp-status-draft))
    ('open       (propertize "OPEN      " 'font-lock-face 'forge-cp-status-open))
    ('merged     (propertize "MERGED    " 'font-lock-face 'forge-cp-status-merged))
    ('closed     (propertize "CLOSED    " 'font-lock-face 'forge-cp-status-closed))
    (_           (propertize "UNKNOWN   " 'font-lock-face 'forge-cp-ci-none))))

(defun forge-cp-ui--format-ci (ci-status)
  "Return propertized CI icon + badge string for CI-STATUS."
  (pcase ci-status
    ('pass    (propertize "✓ PASS" 'font-lock-face 'forge-cp-ci-pass))
    ('fail    (propertize "✗ FAIL" 'font-lock-face 'forge-cp-ci-fail))
    ('running (propertize "● RUN " 'font-lock-face 'forge-cp-ci-running))
    (_        (propertize "—     " 'font-lock-face 'forge-cp-ci-none))))

(defun forge-cp-ui--format-check-status (status)
  "Return propertized icon + status label for a single check STATUS."
  (pcase status
    ('pass    (propertize "✓ PASS" 'font-lock-face 'forge-cp-ci-pass))
    ('fail    (propertize "✗ FAIL" 'font-lock-face 'forge-cp-ci-fail))
    ('running (propertize "● RUN " 'font-lock-face 'forge-cp-ci-running))
    ('skipped (propertize "⊘ SKIP" 'font-lock-face 'forge-cp-ci-none))
    (_        (propertize "—     " 'font-lock-face 'forge-cp-ci-none))))

(defun forge-cp-ui--format-agent-badge (buf)
  "Format live agent badge string for agent `ghostel' buffer BUF."
  (let ((label (or (buffer-local-value 'forge-cp-agent-label buf) "agent"))
        (status (forge-cp-ui-agent-status buf)))
    (pcase status
      ('waiting (propertize (format "[%s:wait!]" label) 'font-lock-face 'forge-cp-agent-wait))
      ('running (propertize (format "[%s:run]" label)   'font-lock-face 'forge-cp-agent-run))
      ('active  (propertize (format "[%s]" label)       'font-lock-face 'forge-cp-agent-active))
      (_        (propertize (format "[%s:idle]" label)  'font-lock-face 'forge-cp-header-meta)))))

(defun forge-cp-ui--format-agy-badge (info)
  "Format Antigravity Desktop badge string for status plist INFO."
  (pcase (plist-get info :status)
    ('running (propertize "[agy:run]"   'font-lock-face 'forge-cp-agent-run))
    ('waiting (propertize "[agy:wait!]" 'font-lock-face 'forge-cp-agent-wait))
    ('error   (propertize "[agy:err!]"  'font-lock-face 'forge-cp-agent-wait))
    (_ nil)))

(defun forge-cp-ui--format-worktree-tags (cr)
  "Return local worktree status tags (dirty, ahead/behind, `[term]', agent, agy)."
  (let ((wt (forge-cp-cr-worktree cr))
        (parts nil))
    (when wt
      (let ((wt-path (forge-cp-worktree-path wt))
            (dirty (forge-cp-worktree-dirty wt))
            (ahead (or (forge-cp-worktree-ahead wt) 0))
            (behind (or (forge-cp-worktree-behind wt) 0)))
        (if wt-path
            (progn
              (when dirty
                (push (propertize "*" 'font-lock-face 'forge-cp-local-dirty) parts))
              (when (> ahead 0)
                (push (propertize (format "+%d" ahead) 'font-lock-face 'forge-cp-ci-pass) parts))
              (when (> behind 0)
                (push (propertize (format "-%d" behind) 'font-lock-face 'forge-cp-ci-fail) parts))
              ;; Use the badge helper so a shell/agent whose right pane was
              ;; explicitly toggled off drops its badge even though the buffer
              ;; and process stay alive for the next toggle (a bare rerender
              ;; would keep the badge).
              (when (forge-cp-ui--ghostel-badge-buffer
                     wt-path (forge-cp-cr-repo cr) 'shell)
                (push (propertize "[term]" 'font-lock-face 'forge-cp-term-badge) parts))
              (when-let* ((agent-buf (forge-cp-ui--ghostel-badge-buffer
                                      wt-path (forge-cp-cr-repo cr) 'agent)))
                (push (forge-cp-ui--format-agent-badge agent-buf) parts))
              (when-let* ((agy-info (forge-cp-agy-state-status-for-path wt-path))
                          (badge (forge-cp-ui--format-agy-badge agy-info)))
                (push badge parts)))
          (push (propertize "[branch]" 'font-lock-face 'forge-cp-header-meta) parts))))
    (mapconcat #'identity (nreverse parts) " ")))

(defun forge-cp-ui--format-review-conflict (cr)
  "Return review, merge-conflict, and unresolved-comment tags for CR."
  (let ((parts nil)
        (unresolved (or (forge-cp-cr-unresolved-comments cr) 0)))
    (when (eq (forge-cp-cr-mergeable cr) 'conflicting)
      (push (propertize "CONFLICT" 'font-lock-face 'forge-cp-ci-fail) parts))
    (pcase (forge-cp-cr-review-state cr)
      ("APPROVED"
       (push (propertize "APPROVED" 'font-lock-face 'forge-cp-ci-pass) parts))
      ("CHANGES_REQUESTED"
       (push (propertize "CHANGES" 'font-lock-face 'forge-cp-ci-fail) parts))
      ("REVIEW_REQUIRED"
       (push (propertize "REVIEW" 'font-lock-face 'forge-cp-ci-running) parts)))
    (when (> unresolved 0)
      (push (propertize (format "💬%d" unresolved) 'font-lock-face 'forge-cp-ci-running) parts))
    (mapconcat #'identity (nreverse parts) " ")))

(defun forge-cp-ui--cr-attention-reason (cr)
  "Return attention reason string for CR, or nil if no attention needed."
  (let* ((wt (forge-cp-cr-worktree cr))
         (wt-path (and wt (forge-cp-worktree-path wt)))
         (agent-buf (and wt-path
                         (forge-cp-ui-find-ghostel-buffer
                          wt-path (forge-cp-cr-repo cr) 'agent)))
         (agy-info (and wt-path
                        (forge-cp-agy-state-status-for-path wt-path))))
    (cond
     ((and agent-buf (eq (forge-cp-ui-agent-status agent-buf) 'waiting))
      (format "%s waiting" (or (buffer-local-value 'forge-cp-agent-label agent-buf) "agent")))
     ((and agy-info (eq (plist-get agy-info :status) 'waiting))
      "Antigravity waiting")
     ((and agy-info (eq (plist-get agy-info :status) 'error))
      "Antigravity error")
     ((eq (forge-cp-cr-ci-status cr) 'fail) "CI failed")
     ((eq (forge-cp-cr-mergeable cr) 'conflicting) "merge conflict")
     ((equal (forge-cp-cr-review-state cr) "CHANGES_REQUESTED") "changes requested")
     ((> (or (forge-cp-cr-unresolved-comments cr) 0) 0)
      (format "%d unresolved comments" (forge-cp-cr-unresolved-comments cr)))
     (t nil))))

(defun forge-cp-ui--cr-ready-p (cr)
  "Return non-nil if CR is an open PR ready to merge."
  (and (eq (forge-cp-cr-status cr) 'open)
       (not (forge-cp-cr-automated-release-p cr))
       (not (eq (forge-cp-cr-mergeable cr) 'conflicting))
       (not (memq (forge-cp-cr-ci-status cr) '(fail running)))
       (= (or (forge-cp-cr-unresolved-comments cr) 0) 0)
       (not (equal (forge-cp-cr-review-state cr) "CHANGES_REQUESTED"))
       (not (equal (forge-cp-cr-review-state cr) "REVIEW_REQUIRED"))
       (or (equal (forge-cp-cr-review-state cr) "APPROVED")
           (eq (forge-cp-cr-mergeable cr) 'mergeable))))

(defun forge-cp-ui--cr-active-work-p (cr)
  "Return non-nil if CR has a checked-out local worktree or active session."
  (when-let* ((wt (forge-cp-cr-worktree cr))
              (wt-path (forge-cp-worktree-path wt)))
    (when (and (stringp wt-path) (not (string-empty-p wt-path)))
      (and (or (not (memq (forge-cp-cr-status cr) '(merged closed)))
               (forge-cp-worktree-dirty wt)
               (> (or (forge-cp-worktree-ahead wt) 0) 0)
               (forge-cp-ui-find-ghostel-buffer wt-path (forge-cp-cr-repo cr) 'agent)
               (forge-cp-ui-find-ghostel-buffer wt-path (forge-cp-cr-repo cr) 'shell)
               (forge-cp-agy-state-status-for-path wt-path))
           t))))

(defun forge-cp-ui--ticket-unstarted-todo-p (ticket)
  "Return non-nil if TICKET is a Todo/Backlog Story with no active CRs."
  (and (forge-cp-ticket-todo-p ticket)
       (not (cl-some (lambda (cr)
                       (not (memq (forge-cp-cr-status cr) '(merged closed))))
                     (forge-cp-ticket-crs ticket)))))

(defun forge-cp-ui--cr-matches-filter-p (cr filter)
  "Return non-nil if CR matches KPI FILTER symbol."
  (pcase filter
    ('nil t)
    ('all t)
    ('attention (and (forge-cp-ui--cr-attention-reason cr) t))
    ('ci-fail   (eq (forge-cp-cr-ci-status cr) 'fail))
    ('ready     (forge-cp-ui--cr-ready-p cr))
    ('active    (forge-cp-ui--cr-active-work-p cr))
    (_ t)))

(defun forge-cp-ui--repo-short-name (repo)
  "Return short display name for REPO (\"owner/repo\" -> \"repo\")."
  (if (and (stringp repo) (not (string-empty-p repo)))
      (file-name-nondirectory (directory-file-name repo))
    ""))

(defun forge-cp-ui-repo-face (repo)
  "Return deterministic theme-aware face symbol for REPO.
Checks `forge-cp-repo-face-alist' for full or short name overrides before
hashing into `forge-cp-ui--repo-palette'."
  (let ((short (forge-cp-ui--repo-short-name repo)))
    (cond
     ((or (null repo) (string-empty-p short) (equal repo "UNLINKED"))
      'forge-cp-ticket-id)
     ((cdr (assoc repo forge-cp-repo-face-alist)))
     ((cdr (assoc short forge-cp-repo-face-alist)))
     (t
      (let ((h 5381))
        (dotimes (i (length short))
          (setq h (mod (+ (* h 33) (aref short i)) 1000003)))
        (aref forge-cp-ui--repo-palette
              (mod h (length forge-cp-ui--repo-palette))))))))

(defun forge-cp-ui--repo-matches-p (repo filter)
  "Return non-nil when REPO matches repository FILTER."
  (or (null filter)
      (and (stringp repo)
           (or (equal repo filter)
               (equal (forge-cp-ui--repo-short-name repo)
                      (forge-cp-ui--repo-short-name filter))))))

(defun forge-cp-ui--pad-right (str width)
  "Pad or truncate STR to exact display WIDTH columns using `string-width'."
  (let* ((s (or str ""))
         (w (string-width s)))
    (cond
     ((= w width) s)
     ((< w width) (concat s (make-string (- width w) ?\s)))
     (t (truncate-string-to-width s width nil ?\s "…")))))

(defun forge-cp-ui--apply-banner-face (heading banner-face)
  "Compose BANNER-FACE onto HEADING via `font-lock-face', preserving inner faces.
Includes the trailing newline so `:extend t' spans the full window width."
  (let* ((line (if (string-suffix-p "\n" heading)
                   (copy-sequence heading)
                 (concat heading "\n")))
         (len (length line))
         (pos 0))
    (while (< pos len)
      (let* ((next (or (next-single-property-change pos 'font-lock-face line) len))
             (cur (get-text-property pos 'font-lock-face line))
             (combined (cond
                        ((null cur) banner-face)
                        ((listp cur) (append cur (list banner-face)))
                        (t (list cur banner-face)))))
        (put-text-property pos next 'font-lock-face combined line)
        (setq pos next)))
    line))

(defun forge-cp-ui--current-grouping ()
  "Return active board grouping symbol (`'repo' or `'story')."
  (or forge-cp-ui--group-by forge-cp-default-grouping 'repo))

(defun forge-cp-ui--cr-next-action (cr)
  "Compute deterministic highest-priority next-action plist for CR.
Returns plist `(:label STRING :face FACE :priority INT :terminal BOOL)'."
  (let* ((status (forge-cp-cr-status cr))
         (wt (forge-cp-cr-worktree cr))
         (wt-path (and wt (forge-cp-worktree-path wt)))
         (agent-buf (and wt-path
                         (forge-cp-ui-find-ghostel-buffer
                          wt-path (forge-cp-cr-repo cr) 'agent)))
         (agent-st (and agent-buf (forge-cp-ui-agent-status agent-buf)))
         (agy-info (and wt-path
                        (forge-cp-agy-state-status-for-path wt-path)))
         (agy-st (and agy-info (plist-get agy-info :status)))
         (unresolved (or (forge-cp-cr-unresolved-comments cr) 0))
         (ds (forge-cp-cr-effective-diffstat cr))
         (has-diff (and ds (> (+ (or (plist-get ds :additions) 0)
                                 (or (plist-get ds :deletions) 0))
                              0)))
         (ahead (if wt (or (forge-cp-worktree-ahead wt) 0) 0))
         (dirty (and wt (forge-cp-worktree-dirty wt))))
    (cond
     ((eq agent-st 'waiting)
      (list :label "! AGT WAIT" :face 'forge-cp-action-urgent :priority 0 :terminal nil))
     ((eq agy-st 'waiting)
      (list :label "! AGY WAIT" :face 'forge-cp-action-urgent :priority 1 :terminal nil))
     ((eq agy-st 'error)
      (list :label "! AGY ERR" :face 'forge-cp-action-urgent :priority 2 :terminal nil))
     ((eq status 'merged)
      (list :label "✓ MERGED" :face 'forge-cp-action-muted :priority 17 :terminal t))
     ((eq status 'closed)
      (list :label "✕ CLOSED" :face 'forge-cp-action-muted :priority 18 :terminal t))
     ((eq (forge-cp-cr-ci-status cr) 'fail)
      (list :label "✗ FIX CI" :face 'forge-cp-action-error :priority 3 :terminal nil))
     ((eq (forge-cp-cr-mergeable cr) 'conflicting)
      (list :label "⚠ CONFLICT" :face 'forge-cp-action-error :priority 4 :terminal nil))
     ((equal (forge-cp-cr-review-state cr) "CHANGES_REQUESTED")
      (list :label "✎ CHANGES" :face 'forge-cp-action-error :priority 5 :terminal nil))
     ((> unresolved 0)
      (list :label (if (> unresolved 9) "⚠ 9+ UNRES" (format "⚠ %d UNRES" unresolved))
            :face 'forge-cp-action-warn :priority 6 :terminal nil))
     ((eq agy-st 'running)
      (list :label "● AGY RUN" :face 'forge-cp-action-warn :priority 7 :terminal nil))
     ((eq agent-st 'running)
      (list :label "● AGT RUN" :face 'forge-cp-action-warn :priority 8 :terminal nil))
     ((forge-cp-ui--cr-ready-p cr)
      (list :label "✓ MERGE" :face 'forge-cp-action-ready :priority 9 :terminal nil))
     ((eq (forge-cp-cr-ci-status cr) 'running)
      (list :label "● CI RUN" :face 'forge-cp-action-warn :priority 10 :terminal nil))
     ((equal (forge-cp-cr-review-state cr) "REVIEW_REQUIRED")
      (list :label "◌ REVIEW" :face 'forge-cp-action-warn :priority 11 :terminal nil))
     ((and (eq status 'not-opened) (or (> ahead 0) has-diff))
      (list :label "↑ OPEN PR" :face 'forge-cp-action-info :priority 12 :terminal nil))
     ((and (eq status 'not-opened) dirty)
      (list :label "✎ DIRTY" :face 'forge-cp-action-info :priority 13 :terminal nil))
     ((and (eq status 'open) (forge-cp-cr-automated-release-p cr))
      (list :label "● RELEASE" :face 'forge-cp-action-info :priority 14 :terminal nil))
     ((eq status 'open)
      (list :label "● OPEN" :face 'forge-cp-action-info :priority 14 :terminal nil))
     ((eq status 'draft)
      (list :label "◐ DRAFT" :face 'forge-cp-action-muted :priority 15 :terminal nil))
     (t
      (list :label "○ LOCAL" :face 'forge-cp-action-muted :priority 16 :terminal nil)))))

(defun forge-cp-ui--format-action-pill (cr)
  "Return fixed-width (10-column) propertized action pill string for CR."
  (let* ((act (forge-cp-ui--cr-next-action cr))
         (lbl (forge-cp-ui--pad-right (plist-get act :label) 10)))
    (propertize lbl 'font-lock-face (plist-get act :face))))

(defun forge-cp-ui--format-cr-state-ci (cr &optional dimmed)
  "Return compact 7-column status+CI badge string for CR."
  (let* ((status (forge-cp-cr-status cr))
         (ci (forge-cp-cr-ci-status cr))
         (ci-icon (pcase ci
                    ('pass    (propertize "✓" 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-ci-pass)))
                    ('fail    (propertize "✗" 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-ci-fail)))
                    ('running (propertize "●" 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-ci-running)))
                    (_        " "))))
    (pcase status
      ('open       (concat (propertize "OPEN " 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-status-open)) " " ci-icon))
      ('draft      (concat (propertize "DRAFT" 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-status-draft)) " " ci-icon))
      ('not-opened (propertize "LOCAL  " 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-status-not-opened)))
      ('merged     (propertize "MERGED " 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-status-merged)))
      ('closed     (propertize "CLOSED " 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-status-closed)))
      (_           (propertize "OTHER  " 'font-lock-face 'forge-cp-dimmed)))))

(defun forge-cp-ui--format-diffstat-compact (cr &optional dimmed wide-p)
  "Format compact inline diffstat for CR rows (`+190/-24' or with `(4f)')."
  (if-let* ((ds (forge-cp-cr-effective-diffstat cr)))
      (let ((adds (or (plist-get ds :additions) 0))
            (dels (or (plist-get ds :deletions) 0))
            (files (or (plist-get ds :changed-files) 0)))
        (if (= (+ adds dels files) 0)
            ""
          (concat
           (propertize (format "+%d" adds)
                       'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-ci-pass))
           (propertize "/" 'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-header-meta))
           (propertize (format "-%d" dels)
                       'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-ci-fail))
           (if (and wide-p (> files 0))
               (propertize (format " (%df)" files)
                           'font-lock-face (if dimmed 'forge-cp-dimmed 'forge-cp-header-meta))
             ""))))
    ""))

(defun forge-cp-ui--effective-filters ()
  "Return normalized list of active KPI filter symbols."
  (cond
   (forge-cp-ui--active-filters
    (cl-remove-if-not (lambda (s) (memq s '(attention ci-fail ready active todo)))
                      forge-cp-ui--active-filters))
   ((memq forge-cp-ui--active-filter '(attention ci-fail ready active todo))
    (list forge-cp-ui--active-filter))
   (t nil)))

(defun forge-cp-ui--normalize-filter-list (filter)
  "Normalize FILTER (nil, `'all', symbol, or list) into a list of slice symbols."
  (let ((raw (cond
              ((or (null filter) (eq filter 'all)) nil)
              ((symbolp filter) (list filter))
              ((listp filter) filter)
              (t nil))))
    (cl-remove-if-not (lambda (s) (memq s '(attention ci-fail ready active todo)))
                      raw)))

(defun forge-cp-ui-filter-tickets (tickets filter &optional repo-filter)
  "Return filtered copy of TICKETS matching FILTER and optional REPO-FILTER.
FILTER may be nil, `'all', a single slice symbol, or a list of slice symbols
\(combined with logical AND)."
  (let* ((slices (forge-cp-ui--normalize-filter-list filter))
         (has-todo-slice (memq 'todo slices))
         (cr-slices (remq 'todo slices))
         (repo-active (and (stringp repo-filter) (not (string-empty-p repo-filter)))))
    (if (and (null slices) (not repo-active))
        tickets
      (let ((out nil))
        (dolist (tkt tickets)
          (when (or (not has-todo-slice) (forge-cp-ticket-todo-p tkt))
            (let* ((crs (forge-cp-ticket-crs tkt))
                   (matched-crs
                    (cl-remove-if-not
                     (lambda (cr)
                       (and (cl-every (lambda (s)
                                        (forge-cp-ui--cr-matches-filter-p cr s))
                                      cr-slices)
                            (or (not repo-active)
                                (forge-cp-ui--repo-matches-p
                                 (forge-cp-cr-repo cr) repo-filter))))
                     crs)))
              (cond
               (matched-crs
                (let ((copy (copy-forge-cp-ticket tkt)))
                  (setf (forge-cp-ticket-crs copy) matched-crs)
                  (push copy out)))
               ((and (null cr-slices)
                     (or (null crs) has-todo-slice)
                     (or (not repo-active)
                         (forge-cp-ui--repo-matches-p
                          (forge-cp-ticket-repo tkt) repo-filter)))
                (push (copy-forge-cp-ticket tkt) out))))))
        (nreverse out)))))

(defun forge-cp-ui--compute-repo-summaries (tickets)
  "Compute per-repository summary plists across TICKETS for the header strip.
Sorted by attention count desc, active CR count desc, then short name asc."
  (let ((by-repo (make-hash-table :test 'equal))
        (result nil))
    (cl-flet ((ensure-entry (repo)
                (or (gethash repo by-repo)
                    (let ((e (list :repo repo
                                   :short (forge-cp-ui--repo-short-name repo)
                                   :attn 0
                                   :ready 0
                                   :active 0
                                   :total-crs 0
                                   :stories 0)))
                      (puthash repo e by-repo)
                      e))))
      (dolist (tkt tickets)
        (let ((crs (forge-cp-ticket-crs tkt)))
          (if crs
              (dolist (cr crs)
                (when-let* ((repo (forge-cp-cr-repo cr)))
                  (unless (string-empty-p repo)
                    (let ((e (ensure-entry repo)))
                      (plist-put e :total-crs (1+ (plist-get e :total-crs)))
                      (when (forge-cp-ui--cr-attention-reason cr)
                        (plist-put e :attn (1+ (plist-get e :attn))))
                      (when (forge-cp-ui--cr-ready-p cr)
                        (plist-put e :ready (1+ (plist-get e :ready))))
                      (unless (memq (forge-cp-cr-status cr) '(merged closed))
                        (plist-put e :active (1+ (plist-get e :active))))))))
            (when-let* ((repo (forge-cp-ticket-repo tkt)))
              (unless (string-empty-p repo)
                (let ((e (ensure-entry repo)))
                  (plist-put e :stories (1+ (plist-get e :stories))))))))))
    (maphash (lambda (_k v) (push v result)) by-repo)
    (sort result
          (lambda (a b)
            (let ((aa (plist-get a :attn))
                  (ba (plist-get b :attn))
                  (ac (plist-get a :active))
                  (bc (plist-get b :active)))
              (cond
               ((/= aa ba) (> aa ba))
               ((/= ac bc) (> ac bc))
               (t (string< (plist-get a :short) (plist-get b :short)))))))))

(defun forge-cp-ui--compute-kpis (tickets)
  "Compute Mission Control KPI counts across all CRs and Stories in TICKETS."
  (let ((attn 0)
        (ci-fail 0)
        (ready 0)
        (active 0)
        (todo 0))
    (dolist (tkt tickets)
      (when (forge-cp-ticket-todo-p tkt)
        (setq todo (1+ todo)))
      (dolist (cr (forge-cp-ticket-crs tkt))
        (when (forge-cp-ui--cr-attention-reason cr)
          (setq attn (1+ attn)))
        (when (eq (forge-cp-cr-ci-status cr) 'fail)
          (setq ci-fail (1+ ci-fail)))
        (when (forge-cp-ui--cr-ready-p cr)
          (setq ready (1+ ready)))
        (when (forge-cp-ui--cr-active-work-p cr)
          (setq active (1+ active)))))
    (list :attention attn :ci-fail ci-fail :ready ready :active active :todo todo)))

(defun forge-cp-ui--format-diffbar (additions deletions &optional width)
  "Render a WIDTH-cell Unicode diffbar (`++++-') for ADDITIONS and DELETIONS."
  (let* ((w (max 2 (or width 5)))
         (adds (max 0 (or additions 0)))
         (dels (max 0 (or deletions 0)))
         (total (+ adds dels)))
    (if (= total 0)
        (propertize (make-string w ?·) 'font-lock-face 'forge-cp-header-meta)
      (let* ((raw-plus (round (* (float w) (/ (float adds) (float total)))))
             (plus-n (cond
                      ((= adds 0) 0)
                      ((= dels 0) w)
                      (t (min (1- w) (max 1 raw-plus)))))
             (minus-n (- w plus-n)))
        (concat (propertize (make-string plus-n ?+) 'font-lock-face 'forge-cp-ci-pass)
                (propertize (make-string minus-n ?-) 'font-lock-face 'forge-cp-ci-fail))))))

(defun forge-cp-ui--format-diffstat (cr)
  "Format inline diff footprint (`+190/-24 (4f) ++++-') for CR, or empty string."
  (if-let* ((ds (forge-cp-cr-effective-diffstat cr)))
      (let ((adds (or (plist-get ds :additions) 0))
            (dels (or (plist-get ds :deletions) 0))
            (files (or (plist-get ds :changed-files) 0)))
        (if (= (+ adds dels files) 0)
            ""
          (concat
           (propertize (format "+%d" adds) 'font-lock-face 'forge-cp-ci-pass)
           (propertize "/" 'font-lock-face 'forge-cp-header-meta)
           (propertize (format "-%d" dels) 'font-lock-face 'forge-cp-ci-fail)
           (if (> files 0)
               (propertize (format " (%df)" files) 'font-lock-face 'forge-cp-header-meta)
             "")
           " "
           (forge-cp-ui--format-diffbar adds dels 5))))
    ""))

(defun forge-cp-ui--format-freshness (cr &optional now)
  "Format relative freshness/staleness badge for CR, or empty string."
  (if-let* ((epoch (forge-cp-cr-effective-updated-at cr))
            (age-str (forge-cp-format-relative-age epoch now)))
      (let* ((cur (or now (float-time)))
             (hours (/ (max 0.0 (- cur epoch)) 3600.0))
             (active-p (memq (forge-cp-cr-status cr) '(not-opened draft open)))
             (warn-h (or forge-cp-stale-warn-hours 72))
             (dim-h (or forge-cp-stale-dim-hours 24))
             (face (cond
                    ((and active-p (>= hours warn-h)) 'forge-cp-stale-warn)
                    ((or (not active-p) (>= hours dim-h)) 'forge-cp-header-meta)
                    (t 'forge-cp-ticket-status-active))))
        (propertize age-str 'font-lock-face face))
    ""))

(defun forge-cp-ui--format-story-stage-bar (crs rollup)
  "Format compact color-coded stage strip (`[✓✓●○] 2/4') for story CRS and ROLLUP."
  (let* ((non-closed (cl-remove-if (lambda (c) (eq (forge-cp-cr-status c) 'closed)) crs))
         (items (or non-closed crs)))
    (if (null items)
        ""
      (let* ((glyphs
              (mapconcat
               (lambda (cr)
                 (cond
                  ((eq (forge-cp-cr-status cr) 'merged)
                   (propertize "✓" 'font-lock-face 'forge-cp-status-merged))
                  ((or (eq (forge-cp-cr-ci-status cr) 'fail)
                       (eq (forge-cp-cr-mergeable cr) 'conflicting))
                   (propertize "✗" 'font-lock-face 'forge-cp-ci-fail))
                  ((equal (forge-cp-cr-review-state cr) "APPROVED")
                   (propertize "◉" 'font-lock-face 'forge-cp-ci-pass))
                  ((eq (forge-cp-cr-stage cr) 'review)
                   (propertize "●" 'font-lock-face 'forge-cp-ci-running))
                  ((eq (forge-cp-cr-status cr) 'open)
                   (propertize "●" 'font-lock-face 'forge-cp-status-open))
                  ((eq (forge-cp-cr-status cr) 'draft)
                   (propertize "◐" 'font-lock-face 'forge-cp-status-draft))
                  ((eq (forge-cp-cr-status cr) 'not-opened)
                   (propertize "○" 'font-lock-face 'forge-cp-status-not-opened))
                  (t
                   (propertize "·" 'font-lock-face 'forge-cp-header-meta))))
               items
               ""))
             (merged (plist-get rollup :merged))
             (denom (plist-get rollup :total)))
        (concat (propertize "[" 'font-lock-face 'forge-cp-header-meta)
                glyphs
                (propertize "]" 'font-lock-face 'forge-cp-header-meta)
                " "
                (propertize (format "%d/%d" merged denom)
                            'font-lock-face 'forge-cp-header-meta))))))

(defun forge-cp-ui--format-story-subline (ticket rollup)
  "Format concise sub-line (multi-repo list + non-zero Pipeline) for TICKET.
Uses ROLLUP from `forge-cp-ticket-rollup'."
  (let* ((crs (forge-cp-ticket-crs ticket))
         (home-repo (forge-cp-ticket-repo ticket))
         (cr-repos (delete-dups
                    (delq nil (mapcar #'forge-cp-cr-repo crs))))
         (show-repos-p (or (> (length cr-repos) 1)
                           (and (= (length cr-repos) 1)
                                home-repo
                                (not (equal (car cr-repos) home-repo)))))
         (repos-part
          (when show-repos-p
            (concat
             (propertize "Repos: " 'font-lock-face 'forge-cp-header-meta)
             (mapconcat
              (lambda (r)
                (propertize (forge-cp-ui--repo-short-name r)
                            'font-lock-face (forge-cp-ui-repo-face r)))
              cr-repos
              (propertize ", " 'font-lock-face 'forge-cp-header-meta))
             (propertize "  ·  " 'font-lock-face 'forge-cp-header-meta))))
         (stages (cl-remove-if-not
                  (lambda (pair) (> (cdr pair) 0))
                  (list (cons "Local"  (plist-get rollup :local))
                        (cons "Draft"  (plist-get rollup :draft))
                        (cons "Open"   (plist-get rollup :open))
                        (cons "Review" (plist-get rollup :review))
                        (cons "Merged" (plist-get rollup :merged))
                        (cons "Closed" (plist-get rollup :closed)))))
         (pipe-body
          (if stages
              (mapconcat
               (lambda (pair)
                 (let ((label (car pair))
                       (cnt (cdr pair)))
                   (propertize (format "%d %s" cnt label)
                               'font-lock-face
                               (pcase label
                                 ("Merged" 'forge-cp-status-merged)
                                 ("Closed" 'forge-cp-dimmed)
                                 (_ 'forge-cp-ticket-status-active)))))
               stages
               (propertize " → " 'font-lock-face 'forge-cp-header-meta))
            (propertize "0 Active" 'font-lock-face 'forge-cp-header-meta))))
    (concat
     (propertize "│  " 'font-lock-face 'forge-cp-tree-gutter)
     (or repos-part "")
     (propertize "Pipeline: " 'font-lock-face 'forge-cp-header-meta)
     pipe-body
     "\n")))

(defun forge-cp-ui--make-kpi-pill (label slice face &optional active-p)
  "Create interactive KPI badge string for SLICE with FACE."
  (let ((is-active (if (eq slice 'all)
                       active-p
                     (or active-p
                         (memq slice (forge-cp-ui--effective-filters)))))
        (map (make-sparse-keymap)))
    (define-key map [mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (mouse-set-point ev)
                  (forge-cp-ui-toggle-kpi-slice slice)))
    (propertize label
                'font-lock-face (if is-active 'forge-cp-kpi-active face)
                'forge-cp-kpi-filter slice
                'mouse-face 'highlight
                'help-echo (if (eq slice 'all)
                               "Clear all active filters (RET, 0, \\, or click)"
                             (format "Toggle %s filter (RET or click)" slice))
                'keymap map)))

(defun forge-cp-ui--make-help-pill ()
  "Create interactive `[?] help' pill for the header bar."
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (mouse-set-point ev)
                  (call-interactively #'forge-cp-dispatch)))
    (propertize "[?] help"
                'font-lock-face 'forge-cp-header-meta
                'forge-cp-help-action t
                'mouse-face 'highlight
                'help-echo "Open command help menu (? or click)"
                'keymap map)))

(defun forge-cp-ui--make-repo-pill (summary)
  "Create interactive repository summary pill for SUMMARY plist."
  (let* ((repo (plist-get summary :repo))
         (short (plist-get summary :short))
         (attn (plist-get summary :attn))
         (ready (plist-get summary :ready))
         (active (plist-get summary :active))
         (total (plist-get summary :total-crs))
         (stories (plist-get summary :stories))
         (active-p (and forge-cp-ui--repo-filter
                        (forge-cp-ui--repo-matches-p repo forge-cp-ui--repo-filter)))
         (repo-face (forge-cp-ui-repo-face repo))
         (stat-str
          (cond
           ((> attn 0) (propertize (format " ⚠%d" attn)
                                   'font-lock-face (if active-p 'forge-cp-kpi-active 'forge-cp-ci-fail)))
           ((> ready 0) (propertize (format " ✓%d" ready)
                                    'font-lock-face (if active-p 'forge-cp-kpi-active 'forge-cp-ci-pass)))
           ((> active 0) (propertize (format " %d" active)
                                     'font-lock-face (if active-p 'forge-cp-kpi-active 'forge-cp-header-meta)))
           ((> total 0) (propertize (format " %d" total)
                                    'font-lock-face (if active-p 'forge-cp-kpi-active 'forge-cp-dimmed)))
           (t (propertize (format " %d" stories)
                          'font-lock-face (if active-p 'forge-cp-kpi-active 'forge-cp-header-meta)))))
         (pill-body
          (concat (propertize "[● " 'font-lock-face (if active-p 'forge-cp-kpi-active repo-face))
                  (propertize short 'font-lock-face (if active-p 'forge-cp-kpi-active repo-face))
                  stat-str
                  (propertize "]" 'font-lock-face (if active-p 'forge-cp-kpi-active repo-face))))
         (map (make-sparse-keymap)))
    (define-key map [mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (mouse-set-point ev)
                  (forge-cp-ui-toggle-repo-filter repo)))
    (add-text-properties
     0 (length pill-body)
     (list 'forge-cp-repo-filter repo
           'mouse-face 'highlight
           'help-echo (format "Filter board to %s (RET or click; %d active, %d attn, %d ready)"
                              repo active attn ready)
           'keymap map)
     pill-body)
    pill-body))

(defun forge-cp-ui--format-filter-summary (active-slices repo-filter)
  "Format human-readable active filter summary string, or nil if unfiltered."
  (let* ((slice-names
          (delq nil
                (mapcar (lambda (s)
                          (pcase s
                            ('attention "Attention")
                            ('ci-fail "CI Fail")
                            ('ready "Ready")
                            ('active "Active")
                            ('todo "Todo")
                            (_ nil)))
                        active-slices)))
         (repo-name (when (and (stringp repo-filter)
                               (not (string-empty-p repo-filter)))
                      (forge-cp-ui--repo-short-name repo-filter)))
         (parts (append slice-names (delq nil (list repo-name)))))
    (when parts
      (string-join parts " · "))))

(defun forge-cp-ui--insert-header (meta all-tickets visible-tickets &optional repo-groups)
  "Insert compact status banner, dynamic signal pills, and Repos strip."
  (let* ((project-title (or (plist-get meta :project-title) "Git Control Plane"))
         (syncing (plist-get meta :syncing))
         (last-sync (plist-get meta :last-sync))
         (notice (plist-get meta :notice))
         (err (plist-get meta :error))
         (kpis (forge-cp-ui--compute-kpis all-tickets))
         (repo-summaries (forge-cp-ui--compute-repo-summaries all-tickets))
         (attn-n (plist-get kpis :attention))
         (ci-n (plist-get kpis :ci-fail))
         (ready-n (plist-get kpis :ready))
         (active-n (plist-get kpis :active))
         (todo-n (or (plist-get meta :todo-count)
                     (plist-get kpis :todo)
                     0))
         (marked-n (length (forge-cp-ui-marked-tickets)))
         (group-by (forge-cp-ui--current-grouping))
         (group-str (if (eq group-by 'repo) "Group: Repo" "Group: Story"))
         (active-slices (forge-cp-ui--effective-filters))
         (filter-name (forge-cp-ui--format-filter-summary
                       active-slices forge-cp-ui--repo-filter))
         (any-filter (and filter-name t))
         (sync-str (cond
                    (syncing (propertize "syncing…" 'font-lock-face 'forge-cp-ci-running))
                    (last-sync (propertize (format "synced %s" last-sync)
                                           'font-lock-face 'forge-cp-header-meta))
                    (t (propertize "not synced yet" 'font-lock-face 'forge-cp-header-meta))))
         (todo-str (if forge-cp-ui--include-todo "Todo: ON" "Todo: OFF"))
         (count-str
          (cond
           ((eq group-by 'repo)
            (let* ((n-repos (length repo-groups))
                   (n-vis (length visible-tickets))
                   (n-all (length all-tickets))
                   (repo-lbl (if (= n-repos 1) "repo" "repos"))
                   (issue-lbl (if (= n-all 1) "issue" "issues")))
              (if any-filter
                  (format "%d %s · %d/%d %s" n-repos repo-lbl n-vis n-all issue-lbl)
                (format "%d %s · %d %s" n-repos repo-lbl n-all issue-lbl))))
           (any-filter
            (format "%d/%d stories" (length visible-tickets) (length all-tickets)))
           (t
            (format "%d stories" (length all-tickets)))))
         (signal-pills
          (delq nil
                (list
                 (when (or (> attn-n 0) (memq 'attention active-slices))
                   (forge-cp-ui--make-kpi-pill
                    (format "[⚠ %d attn]" attn-n)
                    'attention
                    (if (> attn-n 0) 'forge-cp-ci-running 'forge-cp-header-meta)))
                 (when (or (> ci-n 0) (memq 'ci-fail active-slices))
                   (forge-cp-ui--make-kpi-pill
                    (format "[✗ %d CI]" ci-n)
                    'ci-fail
                    (if (> ci-n 0) 'forge-cp-ci-fail 'forge-cp-header-meta)))
                 (when (or (> ready-n 0) (memq 'ready active-slices))
                   (forge-cp-ui--make-kpi-pill
                    (format "[✓ %d ready]" ready-n)
                    'ready
                    (if (> ready-n 0) 'forge-cp-ci-pass 'forge-cp-header-meta)))
                 (when (or (> active-n 0) (memq 'active active-slices))
                   (forge-cp-ui--make-kpi-pill
                    (format "[● %d active]" active-n)
                    'active
                    (if (> active-n 0) 'forge-cp-term-badge 'forge-cp-header-meta)))
                 (when (or (> todo-n 0) (memq 'todo active-slices))
                   (forge-cp-ui--make-kpi-pill
                    (format "[☐ %d todo]" todo-n)
                    'todo
                    (if (> todo-n 0) 'forge-cp-ticket-status-active 'forge-cp-header-meta)))))))
    (insert (propertize (format " %s" project-title) 'font-lock-face 'forge-cp-header-title)
            "  "
            (propertize (format "[%s | %s | %s]" count-str todo-str group-str)
                        'font-lock-face 'forge-cp-header-meta)
            "  "
            sync-str
            "  "
            (forge-cp-ui--make-help-pill)
            "\n")
    (when (or signal-pills any-filter (> marked-n 0))
      (insert " "
              (string-join
               (delq nil
                     (list
                      (when signal-pills (string-join signal-pills "  "))
                      (when any-filter
                        (forge-cp-ui--make-kpi-pill
                         (format "Filter: %s [×]" filter-name)
                         'all
                         'forge-cp-notice))
                      (when (> marked-n 0)
                        (propertize (format "[★ %d marked — A: batch · U: clear]" marked-n)
                                    'font-lock-face 'forge-cp-mark))))
               "   ")
              "\n"))
    (when repo-summaries
      (insert (propertize " Repos: " 'font-lock-face 'forge-cp-header-meta)
              (mapconcat #'forge-cp-ui--make-repo-pill repo-summaries "  ")
              "\n"))
    (when err
      (insert (propertize (format " ERROR: %s\n" err) 'font-lock-face 'forge-cp-error)))
    (when notice
      (insert (propertize (format " NOTICE: %s\n" notice) 'font-lock-face 'forge-cp-notice)))
    (insert "\n")))

;;;; Tier-2 Lazy CR Details Cache & Fetcher

(defvar forge-cp-ui-fetch-cr-details-fn nil
  "Optional override `(fn cr callback)' for fetching Tier-2 CR details in tests.")

(defun forge-cp-ui--cr-cache-key (cr)
  "Compute state-sensitive Tier-2 cache key for CR.
Automatically invalidates when PR `updatedAt', unresolved comments, or local
worktree dirty/timestamp/diffstat changes."
  (let ((wt (forge-cp-cr-worktree cr)))
    (format "%s|%s|%s|%s"
            (forge-cp-ui-cr-ident cr)
            (or (forge-cp-cr-updated-at cr) "")
            (or (forge-cp-cr-unresolved-comments cr) 0)
            (if wt
                (format "%s:%s:%s:%s"
                        (forge-cp-worktree-dirty wt)
                        (or (forge-cp-worktree-updated-at wt) "")
                        (or (forge-cp-worktree-additions wt) 0)
                        (or (forge-cp-worktree-deletions wt) 0))
              "nowt"))))

(defun forge-cp-ui-clear-detail-cache ()
  "Clear cached Tier-2 file and commit details."
  (clrhash forge-cp-ui--detail-cache)
  (clrhash forge-cp-ui--detail-in-flight))

(defun forge-cp-ui--get-cached-cr-details (cr)
  "Return cached Tier-2 detail plist for CR, or nil."
  (gethash (forge-cp-ui--cr-cache-key cr) forge-cp-ui--detail-cache))

(defun forge-cp-ui--default-fetch-cr-details (cr callback)
  "Fetch Tier-2 `:files' and `:commits' for CR asynchronously."
  (let* ((wt (forge-cp-cr-worktree cr))
         (wt-path (and wt (forge-cp-worktree-path wt)))
         (repo (forge-cp-cr-repo cr))
         (num (forge-cp-cr-number cr)))
    (cond
     ((and wt-path (file-directory-p wt-path))
      (forge-cp-git-fetch-branch-details-async wt-path callback))
     ((and repo (integerp num))
      (forge-cp-github-fetch-pr-details-async repo num t callback))
     (t
      (funcall callback (list :ok t :files nil :commits nil))))))

(defun forge-cp-ui--ensure-cr-details (cr)
  "Ensure Tier-2 files & commits for CR are cached or being fetched."
  (let ((cache-key (forge-cp-ui--cr-cache-key cr))
        (ident (forge-cp-ui-cr-ident cr)))
    (when (and (null (gethash cache-key forge-cp-ui--detail-cache))
               (not (gethash ident forge-cp-ui--detail-in-flight)))
      (puthash ident t forge-cp-ui--detail-in-flight)
      (forge-cp-ui--schedule-badge-rerender 0.02)
      (let ((fetcher (or forge-cp-ui-fetch-cr-details-fn
                         #'forge-cp-ui--default-fetch-cr-details)))
        (funcall
         fetcher cr
         (lambda (res)
           (remhash ident forge-cp-ui--detail-in-flight)
           (if (plist-get res :ok)
               (puthash cache-key
                        (list :files (plist-get res :files)
                              :commits (plist-get res :commits))
                        forge-cp-ui--detail-cache)
             (when-let* ((err (plist-get res :error)))
               (message "forge-cp: failed to load details for %s: %s" ident err)))
           (forge-cp-ui--schedule-badge-rerender 0.02)))))))

;;;; Section Rendering

(defun forge-cp-ui--format-file-status-char (status)
  "Return propertized single-letter indicator for file change STATUS."
  (pcase status
    ('added   (propertize "A" 'font-lock-face 'forge-cp-ci-pass))
    ('deleted (propertize "D" 'font-lock-face 'forge-cp-ci-fail))
    ('renamed (propertize "R" 'font-lock-face 'forge-cp-ci-running))
    (_        (propertize "M" 'font-lock-face 'forge-cp-ticket-status-active))))

(defun forge-cp-ui--compute-column-widths (tickets group-by)
  "Compute adaptive column widths plist for TICKETS under GROUP-BY mode."
  (let* ((win (get-buffer-window (current-buffer)))
         (win-w (if (window-live-p win) (window-body-width win) 128))
         (max-repo 8))
    (dolist (tkt tickets)
      (dolist (cr (forge-cp-ticket-crs tkt))
        (let ((rs (forge-cp-ui--repo-short-name (forge-cp-cr-repo cr))))
          (setq max-repo (max max-repo (string-width rs))))))
    (let* ((repo-w (min 18 max-repo))
           (ref-w 5)
           (prefix-w (if (eq group-by 'repo) 9 6))
           (fixed-left (+ prefix-w 10 2 repo-w 1 ref-w 2))
           (reserved-right 34)
           (auto-title (max 22 (min 44 (- win-w fixed-left reserved-right))))
           (title-w (if (and (integerp forge-cp-title-max-width)
                             (>= forge-cp-title-max-width 12))
                        forge-cp-title-max-width
                      auto-title)))
      (list :win-w win-w
            :wide-p (>= win-w 130)
            :repo-w repo-w
            :ref-w ref-w
            :title-w title-w))))

(defun forge-cp-ui--insert-file-section (fc &optional indent)
  "Insert a `forge-cp-file-section' row for `forge-cp-file-change' FC."
  (let* ((pad (or indent "      "))
         (st-ch (forge-cp-ui--format-file-status-char (forge-cp-file-change-status fc)))
         (path (or (forge-cp-file-change-path fc) ""))
         (old-path (forge-cp-file-change-old-path fc))
         (adds (or (forge-cp-file-change-additions fc) 0))
         (dels (or (forge-cp-file-change-deletions fc) 0))
         (dirty-p (forge-cp-file-change-dirty fc))
         (disp-path (if (and old-path (not (equal old-path path)))
                        (format "%s → %s" old-path path)
                      path)))
    (magit-insert-section (forge-cp-file-section fc)
      (insert pad
              st-ch
              " "
              (forge-cp-ui--pad-right disp-path 34)
              (if dirty-p
                  (concat " " (propertize "*" 'font-lock-face 'forge-cp-local-dirty) " ")
                "   ")
              (propertize (format "+%-4d" adds) 'font-lock-face 'forge-cp-ci-pass)
              (propertize (format "-%-4d" dels) 'font-lock-face 'forge-cp-ci-fail)
              " "
              (forge-cp-ui--format-diffbar adds dels 5)
              "\n"))))

(defun forge-cp-ui--insert-commit-section (commit &optional indent)
  "Insert a `forge-cp-commit-section' row for `forge-cp-commit' COMMIT."
  (let* ((pad (or indent "      "))
         (short (or (forge-cp-commit-short-sha commit)
                    (truncate-string-to-width (or (forge-cp-commit-sha commit) "") 7)))
         (age (or (forge-cp-format-relative-age (forge-cp-commit-timestamp commit)) ""))
         (subj (or (forge-cp-commit-subject commit) ""))
         (author (forge-cp-commit-author commit)))
    (magit-insert-section (forge-cp-commit-section commit)
      (insert pad
              (propertize (format "%-8s" short) 'font-lock-face 'forge-cp-branch)
              " "
              (propertize (format "%-4s" age) 'font-lock-face 'forge-cp-header-meta)
              " "
              subj
              (if (and author (not (string-empty-p author)))
                  (propertize (format "  (%s)" author) 'font-lock-face 'forge-cp-header-meta)
                "")
              "\n"))))

(defun forge-cp-ui--insert-cr-body-meta (cr body-pad title-truncated-p)
  "Insert compact unfolded metadata bar for CR prefixed by BODY-PAD."
  (let* ((title (or (forge-cp-cr-title cr) ""))
         (branch (forge-cp-cr-branch cr))
         (base (forge-cp-cr-base-branch cr))
         (wt (forge-cp-cr-worktree cr))
         (wt-path (and wt (forge-cp-worktree-path wt)))
         (parts nil))
    (when (and title-truncated-p (not (string-empty-p title)))
      (insert body-pad
              (propertize "Title: " 'font-lock-face 'forge-cp-header-meta)
              title
              "\n"))
    (when (and branch (not (string-empty-p branch)))
      (push (concat (propertize "Branch: " 'font-lock-face 'forge-cp-header-meta)
                    (propertize branch 'font-lock-face 'forge-cp-branch)
                    (if (and base (not (string-empty-p base)))
                        (concat (propertize " → " 'font-lock-face 'forge-cp-header-meta)
                                (propertize base 'font-lock-face 'forge-cp-branch))
                      ""))
            parts))
    (when (and wt-path (not (string-empty-p wt-path)))
      (push (concat (propertize "Worktree: " 'font-lock-face 'forge-cp-header-meta)
                    (propertize (abbreviate-file-name wt-path)
                                'font-lock-face 'forge-cp-header-meta))
            parts))
    (when parts
      (insert body-pad
              (mapconcat #'identity (nreverse parts)
                         (propertize "  ·  " 'font-lock-face 'forge-cp-header-meta))
              "\n"))))

(defun forge-cp-ui--insert-cr-section (cr &optional opts)
  "Insert a `forge-cp-cr-section' for CR, with Checks, Files, and Commits.
Optional OPTS plist supports `:last-p', `:cols', `:prefix', and
`:parent-ticket'."
  (let* ((last-p (plist-get opts :last-p))
         (prefix (or (plist-get opts :prefix) "│  "))
         (cols (or (plist-get opts :cols)
                   (list :wide-p t :repo-w 14 :ref-w 5 :title-w 36)))
         (repo-w (plist-get cols :repo-w))
         (ref-w (plist-get cols :ref-w))
         (title-w (plist-get cols :title-w))
         (wide-p (plist-get cols :wide-p))
         (checks (forge-cp-cr-checks cr))
         (repo (forge-cp-cr-repo cr))
         (repo-short (forge-cp-ui--repo-short-name repo))
         (repo-face (forge-cp-ui-repo-face repo))
         (act (forge-cp-ui--cr-next-action cr))
         (dimmed (plist-get act :terminal))
         (action-pill (forge-cp-ui--format-action-pill cr))
         (ref-raw (if (forge-cp-cr-number cr)
                      (format "#%d" (forge-cp-cr-number cr))
                    ":loc"))
         (ref-padded (forge-cp-ui--pad-right ref-raw ref-w))
         (repo-padded (forge-cp-ui--pad-right repo-short repo-w))
         (id-col
          (concat
           (propertize repo-padded 'font-lock-face (if dimmed 'forge-cp-dimmed repo-face))
           " "
           (propertize ref-padded 'font-lock-face (if dimmed 'forge-cp-dimmed 'bold))))
         (title-raw (or (forge-cp-cr-title cr) ""))
         (title-truncated-p (> (string-width title-raw) title-w))
         (title-cell (propertize (forge-cp-ui--pad-right title-raw title-w)
                                 'font-lock-face (if dimmed 'forge-cp-dimmed 'default)))
         (state-ci (forge-cp-ui--format-cr-state-ci cr dimmed))
         (diff-str (forge-cp-ui--format-diffstat-compact cr dimmed wide-p))
         (age-raw (forge-cp-ui--format-freshness cr))
         (age-str (if (and dimmed (not (string-empty-p age-raw)))
                      (propertize (substring-no-properties age-raw)
                                  'font-lock-face 'forge-cp-dimmed)
                    age-raw))
         (review-str (if dimmed "" (forge-cp-ui--format-review-conflict cr)))
         (wt-str (forge-cp-ui--format-worktree-tags cr))
         (connector (propertize (concat prefix (if last-p "└─ " "├─ "))
                                'font-lock-face 'forge-cp-tree-gutter))
         (body-pad (propertize (concat prefix (if last-p "   " "│  "))
                               'font-lock-face 'forge-cp-tree-gutter))
         (sub-pad (concat body-pad "  "))
         (ident (forge-cp-ui-cr-ident cr))
         (cached-details (forge-cp-ui--get-cached-cr-details cr))
         (loading-p (gethash ident forge-cp-ui--detail-in-flight))
         (tooltip (format "%s %s\nAction: %s\nBranch: %s\nTitle: %s"
                          (or repo "")
                          ref-raw
                          (plist-get act :label)
                          (or (forge-cp-cr-branch cr) "(none)")
                          title-raw))
         (heading
          (propertize
           (concat connector
                   action-pill "  "
                   id-col "  "
                   title-cell "  "
                   state-ci
                   (if (string-empty-p diff-str) "" (concat "  " diff-str))
                   (if (string-empty-p age-str) "" (concat "  " age-str))
                   (if (string-empty-p review-str) "" (concat "  " review-str))
                   (if (string-empty-p wt-str) "" (concat "  " wt-str)))
           'help-echo tooltip)))
    (magit-insert-section (forge-cp-cr-section cr t)
      (magit-insert-heading heading)
      (forge-cp-ui--insert-cr-body-meta cr body-pad title-truncated-p)
      (when checks
        (magit-insert-section (forge-cp-checks-group-section "checks" nil)
          (magit-insert-heading
            (concat body-pad
                    (propertize (format "Checks (%d)" (length checks))
                                'font-lock-face 'forge-cp-header-meta)))
          (dolist (chk checks)
            (magit-insert-section (forge-cp-check-section chk)
              (insert sub-pad
                      (forge-cp-ui--format-check-status (forge-cp-check-status chk))
                      "  "
                      (or (forge-cp-check-name chk) "check")
                      "\n")))))
      (cond
       (cached-details
        (let ((files (plist-get cached-details :files))
              (commits (plist-get cached-details :commits)))
          (magit-insert-section (forge-cp-files-group-section "files" nil)
            (magit-insert-heading
              (concat body-pad
                      (propertize (format "Files (%d)" (length files))
                                  'font-lock-face 'forge-cp-header-meta)))
            (if files
                (dolist (fc files)
                  (forge-cp-ui--insert-file-section fc sub-pad))
              (insert sub-pad
                      (propertize "(no changed files)\n"
                                  'font-lock-face 'forge-cp-header-meta))))
          (magit-insert-section (forge-cp-commits-group-section "commits" nil)
            (magit-insert-heading
              (concat body-pad
                      (propertize (format "Commits (%d)" (length commits))
                                  'font-lock-face 'forge-cp-header-meta)))
            (if commits
                (dolist (cm commits)
                  (forge-cp-ui--insert-commit-section cm sub-pad))
              (insert sub-pad
                      (propertize "(no commits ahead of merge-base)\n"
                                  'font-lock-face 'forge-cp-header-meta))))))
       (loading-p
        (insert body-pad
                (propertize "Loading changed files & commits…\n"
                            'font-lock-face 'forge-cp-ci-running)))
       (t
        (insert body-pad
                (propertize "Press TAB to load changed files & commits…\n"
                            'font-lock-face 'forge-cp-header-meta)))))))

(defun forge-cp-ui--insert-ticket-section (ticket &optional cols)
  "Insert a `forge-cp-ticket-section' card for TICKET and its CRs."
  (let* ((status (or (forge-cp-ticket-board-status ticket) "Active"))
         (is-todo (forge-cp-ui--ticket-unstarted-todo-p ticket))
         (status-face (if is-todo
                          'forge-cp-ticket-status-todo
                        'forge-cp-ticket-status-active))
         (banner-face (if is-todo
                          'forge-cp-story-header-todo
                        'forge-cp-story-header))
         (repo (forge-cp-ticket-repo ticket))
         (repo-face (if is-todo 'forge-cp-ticket-status-todo (forge-cp-ui-repo-face repo)))
         (crs (forge-cp-ticket-crs ticket))
         (rollup (forge-cp-ticket-rollup ticket))
         (stage-bar (forge-cp-ui--format-story-stage-bar crs rollup))
         (chk-done (or (forge-cp-ticket-checklist-done ticket) 0))
         (chk-total (or (forge-cp-ticket-checklist-total ticket) 0))
         (chk-str (if (> chk-total 0)
                      (propertize (format "☑ %d/%d" chk-done chk-total)
                                  'font-lock-face
                                  (if (= chk-done chk-total)
                                      'forge-cp-ci-pass
                                    'forge-cp-header-meta))
                    ""))
         (adds (plist-get rollup :additions))
         (dels (plist-get rollup :deletions))
         (diff-str (if (> (+ adds dels) 0)
                       (concat (propertize (format "+%d" adds) 'font-lock-face 'forge-cp-ci-pass)
                               (propertize "/" 'font-lock-face 'forge-cp-header-meta)
                               (propertize (format "-%d" dels) 'font-lock-face 'forge-cp-ci-fail))
                     ""))
         (attn-count (cl-count-if #'forge-cp-ui--cr-attention-reason crs))
         (attn-str (if (> attn-count 0)
                       (propertize (format "⚠ %d" attn-count) 'font-lock-face 'forge-cp-ci-running)
                     ""))
         (short-id (or (forge-cp-ticket-short-id ticket) "UNLINKED"))
         (marked-p (forge-cp-ui--ticket-marked-p ticket))
         (mark-str (if marked-p (propertize "* " 'font-lock-face 'forge-cp-mark) ""))
         (title-face (if is-todo 'forge-cp-ticket-status-todo 'bold))
         (raw-heading
          (concat
           (propertize "▎ " 'font-lock-face repo-face)
           mark-str
           (propertize (format "[%s]" status) 'font-lock-face status-face)
           "  "
           (propertize short-id 'font-lock-face repo-face)
           "  "
           (propertize (or (forge-cp-ticket-title ticket) "") 'font-lock-face title-face)
           (propertize (format " (%d)" (length crs))
                       'font-lock-face 'forge-cp-header-meta)
           (if (string-empty-p stage-bar) "" (concat "   " stage-bar))
           (if (string-empty-p chk-str) "" (concat "  " chk-str))
           (if (string-empty-p diff-str) "" (concat "  " diff-str))
           (if (string-empty-p attn-str) "" (concat "  " attn-str))))
         (heading (forge-cp-ui--apply-banner-face raw-heading banner-face))
         (cr-cols (or cols (forge-cp-ui--compute-column-widths (list ticket) 'story))))
    (magit-insert-section (forge-cp-ticket-section ticket is-todo)
      (magit-insert-heading heading)
      (if crs
          (let ((total-crs (length crs))
                (idx 0))
            (insert (forge-cp-ui--format-story-subline ticket rollup))
            (dolist (cr crs)
              (setq idx (1+ idx))
              (forge-cp-ui--insert-cr-section
               cr
               (list :last-p (= idx total-crs)
                     :cols cr-cols
                     :mode 'story
                     :parent-ticket ticket))))
        (insert (propertize "│  " 'font-lock-face 'forge-cp-tree-gutter)
                (propertize "(no pull requests or local branches yet — press `w' to create worktree)\n"
                            'font-lock-face 'forge-cp-header-meta)))
      (insert "\n"))))

(defun forge-cp-ui--ticket-unlinked-p (ticket)
  "Return non-nil if TICKET represents an unlinked PR/branch bucket."
  (let ((tid (forge-cp-ticket-id ticket)))
    (or (null tid)
        (equal tid "UNLINKED")
        (string-prefix-p "UNLINKED:" tid))))

(defun forge-cp-ui--insert-nested-ticket-section (ticket opts)
  "Insert a nested `forge-cp-ticket-section' inside a Repo card.
OPTS plist carries `:last-p', `:cols', and `:home-repo'."
  (let* ((last-p (plist-get opts :last-p))
         (cols (plist-get opts :cols))
         (home-repo (plist-get opts :home-repo))
         (unlinked-p (forge-cp-ui--ticket-unlinked-p ticket))
         (status (or (forge-cp-ticket-board-status ticket) "Active"))
         (is-todo (and (not unlinked-p)
                       (forge-cp-ui--ticket-unstarted-todo-p ticket)))
         (status-face (if is-todo
                          'forge-cp-ticket-status-todo
                        'forge-cp-ticket-status-active))
         (repo (or (forge-cp-ticket-repo ticket) home-repo))
         (repo-face (if (or is-todo unlinked-p)
                        'forge-cp-ticket-status-todo
                      (forge-cp-ui-repo-face repo)))
         (crs (forge-cp-ticket-crs ticket))
         (rollup (forge-cp-ticket-rollup ticket))
         (stage-bar (forge-cp-ui--format-story-stage-bar crs rollup))
         (chk-done (or (forge-cp-ticket-checklist-done ticket) 0))
         (chk-total (or (forge-cp-ticket-checklist-total ticket) 0))
         (chk-str (if (> chk-total 0)
                      (propertize (format "☑ %d/%d" chk-done chk-total)
                                  'font-lock-face
                                  (if (= chk-done chk-total)
                                      'forge-cp-ci-pass
                                    'forge-cp-header-meta))
                    ""))
         (adds (plist-get rollup :additions))
         (dels (plist-get rollup :deletions))
         (diff-str (if (> (+ adds dels) 0)
                       (concat (propertize (format "+%d" adds) 'font-lock-face 'forge-cp-ci-pass)
                               (propertize "/" 'font-lock-face 'forge-cp-header-meta)
                               (propertize (format "-%d" dels) 'font-lock-face 'forge-cp-ci-fail))
                     ""))
         (attn-count (cl-count-if #'forge-cp-ui--cr-attention-reason crs))
         (attn-str (if (> attn-count 0)
                       (propertize (format "⚠ %d" attn-count) 'font-lock-face 'forge-cp-ci-running)
                     ""))
         (num (forge-cp-ticket-number ticket))
         (id-str (cond
                  (unlinked-p "[Unlinked]")
                  ((and (integerp num) (equal (forge-cp-ticket-repo ticket) home-repo))
                   (format "#%d" num))
                  (t (or (forge-cp-ticket-short-id ticket) "UNLINKED"))))
         (title-face (cond
                      (is-todo 'forge-cp-ticket-status-todo)
                      (unlinked-p 'forge-cp-header-meta)
                      (t 'bold)))
         (conn (propertize (if last-p "│  └─ " "│  ├─ ")
                           'font-lock-face 'forge-cp-tree-gutter))
         (child-prefix (if last-p "│     " "│  │  "))
         (marked-p (forge-cp-ui--ticket-marked-p ticket))
         (mark-str (if marked-p (propertize "* " 'font-lock-face 'forge-cp-mark) ""))
         (heading
          (concat
           conn
           mark-str
           (if unlinked-p
               ""
             (concat (propertize (format "[%s]" status) 'font-lock-face status-face) " "))
           (propertize id-str 'font-lock-face repo-face)
           "  "
           (propertize (or (forge-cp-ticket-title ticket) "") 'font-lock-face title-face)
           (propertize (format " (%d)" (length crs))
                       'font-lock-face 'forge-cp-header-meta)
           (if (string-empty-p stage-bar) "" (concat "   " stage-bar))
           (if (string-empty-p chk-str) "" (concat "  " chk-str))
           (if (string-empty-p diff-str) "" (concat "  " diff-str))
           (if (string-empty-p attn-str) "" (concat "  " attn-str)))))
    (magit-insert-section (forge-cp-ticket-section ticket is-todo)
      (magit-insert-heading heading)
      (if crs
          (let ((total-crs (length crs))
                (idx 0))
            (dolist (cr crs)
              (setq idx (1+ idx))
              (forge-cp-ui--insert-cr-section
               cr
               (list :last-p (= idx total-crs)
                     :cols cols
                     :prefix child-prefix
                     :parent-ticket ticket))))
        (insert (propertize child-prefix 'font-lock-face 'forge-cp-tree-gutter)
                (propertize "(no pull requests or local branches yet — press `w' to create worktree)\n"
                            'font-lock-face 'forge-cp-header-meta))))))

(defun forge-cp-ui--build-repo-groups (tickets)
  "Group TICKETS by each issue's home repository (Repo -> Issue -> Worktrees).
Every normal issue appears once under `forge-cp-ticket-repo' with all of its
related CRs/worktrees intact.  `UNLINKED' CRs are split by each CR's own repo.
Returns a sorted list of repo group plists."
  (let ((by-repo (make-hash-table :test 'equal))
        (unlinked-by-repo (make-hash-table :test 'equal))
        (unlinked-repo-order nil)
        (groups nil))
    (cl-flet ((ensure-group (repo)
                (let ((key (if (and (stringp repo) (not (string-empty-p repo)))
                               repo
                             "UNLINKED")))
                  (or (gethash key by-repo)
                      (let ((g (list :repo key
                                     :short (if (equal key "UNLINKED")
                                                "UNLINKED"
                                              (forge-cp-ui--repo-short-name key))
                                     :tickets nil
                                     :issues 0
                                     :attn 0
                                     :ready 0
                                     :active 0
                                     :open 0
                                     :draft 0
                                     :local 0
                                     :merged 0
                                     :additions 0
                                     :deletions 0)))
                        (puthash key g by-repo)
                        g))))
              (accumulate-ticket (g tkt)
                (plist-put g :tickets (cons tkt (plist-get g :tickets)))
                (unless (forge-cp-ui--ticket-unlinked-p tkt)
                  (plist-put g :issues (1+ (plist-get g :issues))))
                (dolist (cr (forge-cp-ticket-crs tkt))
                  (when (forge-cp-ui--cr-attention-reason cr)
                    (plist-put g :attn (1+ (plist-get g :attn))))
                  (when (forge-cp-ui--cr-ready-p cr)
                    (plist-put g :ready (1+ (plist-get g :ready))))
                  (pcase (forge-cp-cr-status cr)
                    ('open (plist-put g :open (1+ (plist-get g :open)))
                           (plist-put g :active (1+ (plist-get g :active))))
                    ('draft (plist-put g :draft (1+ (plist-get g :draft)))
                            (plist-put g :active (1+ (plist-get g :active))))
                    ('not-opened (plist-put g :local (1+ (plist-get g :local)))
                                 (plist-put g :active (1+ (plist-get g :active))))
                    ('merged (plist-put g :merged (1+ (plist-get g :merged)))))
                  (unless (eq (forge-cp-cr-status cr) 'closed)
                    (when-let* ((ds (forge-cp-cr-effective-diffstat cr)))
                      (plist-put g :additions (+ (plist-get g :additions)
                                                 (or (plist-get ds :additions) 0)))
                      (plist-put g :deletions (+ (plist-get g :deletions)
                                                 (or (plist-get ds :deletions) 0))))))))
      (dolist (tkt tickets)
        (if (or (forge-cp-ui--ticket-unlinked-p tkt)
                (null (forge-cp-ticket-repo tkt))
                (string-empty-p (forge-cp-ticket-repo tkt)))
            ;; Split unlinked CRs by each CR's own repo so they stay under their repo card.
            (dolist (cr (forge-cp-ticket-crs tkt))
              (let ((cr-repo (if (and (stringp (forge-cp-cr-repo cr))
                                      (not (string-empty-p (forge-cp-cr-repo cr))))
                                 (forge-cp-cr-repo cr)
                               "UNLINKED")))
                (unless (gethash cr-repo unlinked-by-repo)
                  (push cr-repo unlinked-repo-order))
                (puthash cr-repo (cons cr (gethash cr-repo unlinked-by-repo))
                         unlinked-by-repo)))
          (accumulate-ticket (ensure-group (forge-cp-ticket-repo tkt)) tkt)))
      (dolist (cr-repo (nreverse unlinked-repo-order))
        (let* ((crs (nreverse (gethash cr-repo unlinked-by-repo)))
               (synthetic (forge-cp-ticket-create
                           :id (if (equal cr-repo "UNLINKED")
                                   "UNLINKED"
                                 (format "UNLINKED:%s" cr-repo))
                           :short-id "UNLINKED"
                           :repo (unless (equal cr-repo "UNLINKED") cr-repo)
                           :number nil
                           :title "Unlinked Pull Requests & Branches"
                           :url nil
                           :board-status "Active"
                           :crs crs)))
          (accumulate-ticket (ensure-group cr-repo) synthetic))))
    (maphash
     (lambda (_k g)
       ;; Sort issues within each repo: real issues before UNLINKED, attention first,
       ;; non-Todo before Todo, active CRs first, then issue number asc.
       (let ((sorted-tkts
              (sort (nreverse (plist-get g :tickets))
                    (lambda (a b)
                      (let* ((ua (forge-cp-ui--ticket-unlinked-p a))
                             (ub (forge-cp-ui--ticket-unlinked-p b))
                             (aa (cl-count-if #'forge-cp-ui--cr-attention-reason
                                              (forge-cp-ticket-crs a)))
                             (ab (cl-count-if #'forge-cp-ui--cr-attention-reason
                                              (forge-cp-ticket-crs b)))
                             (ta (forge-cp-ui--ticket-unstarted-todo-p a))
                             (tb (forge-cp-ui--ticket-unstarted-todo-p b))
                             (ca (length (forge-cp-ticket-crs a)))
                             (cb (length (forge-cp-ticket-crs b)))
                             (na (or (forge-cp-ticket-number a) most-positive-fixnum))
                             (nb (or (forge-cp-ticket-number b) most-positive-fixnum)))
                        (cond
                         ((not (eq ua ub)) (not ua))
                         ((/= aa ab) (> aa ab))
                         ((not (eq ta tb)) (not ta))
                         ((/= ca cb) (> ca cb))
                         ((/= na nb) (< na nb))
                         (t (string< (or (forge-cp-ticket-title a) "")
                                     (or (forge-cp-ticket-title b) "")))))))))
         (plist-put g :tickets sorted-tkts)
         (push g groups)))
     by-repo)
    (sort groups
          (lambda (a b)
            (let ((ua (equal (plist-get a :repo) "UNLINKED"))
                  (ub (equal (plist-get b :repo) "UNLINKED"))
                  (aa (plist-get a :attn))
                  (ba (plist-get b :attn))
                  (ac (plist-get a :active))
                  (bc (plist-get b :active))
                  (ia (plist-get a :issues))
                  (ib (plist-get b :issues)))
              (cond
               ((not (eq ua ub)) (not ua))
               ((/= aa ba) (> aa ba))
               ((/= ac bc) (> ac bc))
               ((/= ia ib) (> ia ib))
               (t (string< (plist-get a :short) (plist-get b :short)))))))))

(defun forge-cp-ui--insert-repo-section (group cols)
  "Insert a 3-level `forge-cp-repo-section' (Repo -> Issue -> Worktrees)."
  (let* ((repo (plist-get group :repo))
         (short (plist-get group :short))
         (repo-face (forge-cp-ui-repo-face repo))
         (tickets (plist-get group :tickets))
         (issues-n (plist-get group :issues))
         (open-n (plist-get group :open))
         (draft-n (plist-get group :draft))
         (local-n (plist-get group :local))
         (merged-n (plist-get group :merged))
         (attn-n (plist-get group :attn))
         (ready-n (plist-get group :ready))
         (adds (plist-get group :additions))
         (dels (plist-get group :deletions))
         (meta-parts nil))
    (when (> issues-n 0)
      (push (propertize (format "%d %s" issues-n (if (= issues-n 1) "issue" "issues"))
                        'font-lock-face 'forge-cp-header-meta)
            meta-parts))
    (when (> open-n 0)
      (push (propertize (format "%d open" open-n) 'font-lock-face 'forge-cp-status-open) meta-parts))
    (when (> draft-n 0)
      (push (propertize (format "%d draft" draft-n) 'font-lock-face 'forge-cp-status-draft) meta-parts))
    (when (> local-n 0)
      (push (propertize (format "%d local" local-n) 'font-lock-face 'forge-cp-status-not-opened) meta-parts))
    (when (> merged-n 0)
      (push (propertize (format "%d merged" merged-n) 'font-lock-face 'forge-cp-status-merged) meta-parts))
    (when (> attn-n 0)
      (push (propertize (format "⚠ %d attn" attn-n) 'font-lock-face 'forge-cp-ci-running) meta-parts))
    (when (> ready-n 0)
      (push (propertize (format "✓ %d ready" ready-n) 'font-lock-face 'forge-cp-ci-pass) meta-parts))
    (when (> (+ adds dels) 0)
      (push (concat (propertize (format "+%d" adds) 'font-lock-face 'forge-cp-ci-pass)
                    (propertize "/" 'font-lock-face 'forge-cp-header-meta)
                    (propertize (format "-%d" dels) 'font-lock-face 'forge-cp-ci-fail))
            meta-parts))
    (let* ((raw-heading
            (concat
             (propertize "▎ " 'font-lock-face repo-face)
             (propertize (forge-cp-ui--pad-right short 18) 'font-lock-face repo-face)
             "  "
             (mapconcat #'identity (nreverse meta-parts)
                        (propertize "  ·  " 'font-lock-face 'forge-cp-header-meta))))
           (heading (forge-cp-ui--apply-banner-face raw-heading 'forge-cp-story-header))
           (total-tkts (length tickets))
           (idx 0))
      (magit-insert-section (forge-cp-repo-section group nil)
        (magit-insert-heading heading)
        (dolist (tkt tickets)
          (setq idx (1+ idx))
          (forge-cp-ui--insert-nested-ticket-section
           tkt
           (list :last-p (= idx total-tkts)
                 :cols cols
                 :home-repo repo)))
        (insert "\n")))))

(defun forge-cp-ui--snapshot-visibility ()
  "Record current visibility of all sections in `magit-section-visibility-cache'."
  (when magit-root-section
    (magit-map-sections
     (lambda (sec)
       (unless (eq sec magit-root-section)
         (magit-section-cache-visibility sec)))
     magit-root-section)))

(defun forge-cp-ui-render (tickets &optional meta cached-worktrees)
  "Render TICKETS into the current `*forge-control-plane*' buffer.
Preserves section fold states and restores cursor position (including
`window-point' on non-selected windows) to the same section."
  (let* ((inhibit-read-only t)
         (wins (get-buffer-window-list (current-buffer) nil t))
         (primary-win (or (get-buffer-window (current-buffer)) (car wins)))
         (saved-pos (if primary-win (window-point primary-win) (point)))
         (saved-ident (when-let* ((sec (ignore-errors
                                         (magit-section-at saved-pos))))
                        (unless (eq sec magit-root-section)
                          (magit-section-ident sec))))
         (saved-line (save-excursion
                       (goto-char (min saved-pos (point-max)))
                       (line-number-at-pos)))
         (saved-starts (mapcar (lambda (w) (cons w (window-start w))) wins))
         (group-by (forge-cp-ui--current-grouping))
         (active-slices (forge-cp-ui--effective-filters))
         (visible-tickets (forge-cp-ui-filter-tickets
                           tickets
                           active-slices
                           forge-cp-ui--repo-filter))
         (repo-groups (when (eq group-by 'repo)
                        (forge-cp-ui--build-repo-groups visible-tickets)))
         (cols (forge-cp-ui--compute-column-widths visible-tickets group-by)))
    (forge-cp-ui--snapshot-visibility)
    (setq forge-cp-ui--tickets tickets)
    (when meta
      (setq forge-cp-ui--meta meta))
    (when cached-worktrees
      (setq forge-cp-ui--cached-worktrees cached-worktrees))
    (setq-local magit-section-cache-visibility t)
    (erase-buffer)
    (magit-insert-section (forge-cp-root-section)
      (forge-cp-ui--insert-header (or forge-cp-ui--meta meta)
                                  tickets
                                  visible-tickets
                                  repo-groups)
      (cond
       ((and (eq group-by 'repo) repo-groups)
        (dolist (grp repo-groups)
          (forge-cp-ui--insert-repo-section grp cols)))
       (visible-tickets
        (dolist (tkt visible-tickets)
          (forge-cp-ui--insert-ticket-section tkt cols)))
       ((or (forge-cp-ui--effective-filters)
            forge-cp-ui--repo-filter)
        (insert (propertize
                 (format " No items matching active filter (%s). Press `0', `\\', or `/' to clear.\n"
                         (or (forge-cp-ui--format-filter-summary
                              (forge-cp-ui--effective-filters)
                              forge-cp-ui--repo-filter)
                             "filtered"))
                 'font-lock-face 'forge-cp-header-meta)))
       (t
        (insert (propertize
                 " No active stories or pull requests found.\n Press `f' to show Todo stories or `gr' to sync.\n"
                 'font-lock-face 'forge-cp-header-meta)))))
    ;; Apply section `hidden' slots as actual `invisible' overlays (matching
    ;; `magit-refresh-buffer') without mutating `magit-section-visibility-cache'.
    (when magit-root-section
      (let ((magit-section-cache-visibility nil))
        (magit-section-show magit-root-section)))
    ;; Restore cursor position cleanly by section identity on buffer + all windows.
    (let ((target (and saved-ident
                       (magit-get-section saved-ident magit-root-section))))
      (cond
       (target
        (goto-char (oref target start)))
       (t
        (goto-char (point-min))
        (forward-line (max 0 (1- saved-line))))))
    (let ((restored-pos (point)))
      (dolist (entry saved-starts)
        (let ((w (car entry))
              (ws (cdr entry)))
          (when (window-live-p w)
            (set-window-point w restored-pos)
            (when (<= ws (point-max))
              (set-window-start w ws t))))))
    (magit-section-update-highlight)
    (run-hooks 'forge-cp-ui-state-change-hook)))

;;;; Section Context Helpers

(defun forge-cp-ui--section-of-class (class)
  "Return the nearest enclosing section of CLASS at point, or nil."
  (let ((sec (magit-current-section)))
    (while (and sec (not (object-of-class-p sec class)))
      (setq sec (oref sec parent)))
    sec))

(defun forge-cp-ui--cr-at-point ()
  "Return `forge-cp-cr' at point, or nil."
  (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-cr-section)))
    (oref sec value)))

(defun forge-cp-ui--find-ticket-for-cr (cr)
  "Find parent `forge-cp-ticket' for CR in `forge-cp-ui--tickets', or nil."
  (when-let* ((tid (and cr (forge-cp-cr-ticket-id cr))))
    (cl-find tid forge-cp-ui--tickets
             :key #'forge-cp-ticket-id
             :test #'equal)))

(defun forge-cp-ui--ticket-at-point ()
  "Return `forge-cp-ticket' at point (including parent Story in Repo view), or nil."
  (or (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-ticket-section)))
        (oref sec value))
      (when-let* ((cr (forge-cp-ui--cr-at-point)))
        (forge-cp-ui--find-ticket-for-cr cr))))

(defun forge-cp-ui--repo-at-point ()
  "Return repository string for enclosing `forge-cp-repo-section' at point, or nil."
  (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-repo-section)))
    (plist-get (oref sec value) :repo)))

(defun forge-cp-ui--check-at-point ()
  "Return `forge-cp-check' at point, or nil."
  (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-check-section)))
    (oref sec value)))

(defun forge-cp-ui--file-at-point ()
  "Return `forge-cp-file-change' at point, or nil."
  (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-file-section)))
    (oref sec value)))

(defun forge-cp-ui--commit-at-point ()
  "Return `forge-cp-commit' at point, or nil."
  (when-let* ((sec (forge-cp-ui--section-of-class 'forge-cp-commit-section)))
    (oref sec value)))

(defun forge-cp-ui--url-at-point ()
  "Return GitHub URL for commit, check, PR, Story, Repo, or board at point."
  (or (when-let* ((cm (forge-cp-ui--commit-at-point)))
        (forge-cp-commit-url cm))
      (when-let* ((chk (forge-cp-ui--check-at-point)))
        (forge-cp-check-url chk))
      (when-let* ((cr (forge-cp-ui--cr-at-point)))
        (forge-cp-cr-url cr))
      (when-let* ((tkt (forge-cp-ui--ticket-at-point)))
        (forge-cp-ticket-url tkt))
      (when-let* ((repo (forge-cp-ui--repo-at-point)))
        (when (and (stringp repo) (string-match-p "/" repo))
          (format "https://github.com/%s" repo)))
      (plist-get forge-cp-ui--meta :project-url)))

(defun forge-cp-ui--next-sibling-target ()
  "Return the next visible sibling section (or ancestor's next sibling).
When point is in the root/header area, returns the first visible
top-level section after point.  Never descends into child sections."
  (when-let* ((cur (magit-current-section)))
    (if (not (oref cur parent))
        (let ((pos (point)))
          (cl-find-if (lambda (c)
                        (and (> (oref c start) pos)
                             (not (get-char-property (oref c start) 'invisible))))
                      (oref cur children)))
      (let ((sec cur)
            (next nil))
        (while (and sec (oref sec parent) (not next))
          (setq next (car (magit-section-siblings sec 'next)))
          (unless next
            (setq sec (oref sec parent))))
        next))))

(defun forge-cp-ui--prev-sibling-target ()
  "Return the previous visible sibling section (or enclosing parent).
When point is in the trailing root area, returns the last visible
top-level section before point."
  (when-let* ((cur (magit-current-section)))
    (if (not (oref cur parent))
        (let ((pos (point)))
          (car (last (cl-remove-if-not
                      (lambda (c)
                        (and (< (oref c start) pos)
                             (not (get-char-property (oref c start) 'invisible))))
                      (oref cur children)))))
      (or (car (magit-section-siblings cur 'prev))
          (and (> (line-beginning-position) (oref cur start))
               cur)
          (let ((parent (oref cur parent)))
            (and parent (oref parent parent) parent))))))

(defun forge-cp-ui--cr-checkout-spec (cr)
  "Return (BRANCH . EXISTING-REMOTE-P) if CR has an un-checked-out branch.
Returns nil when CR is nil, has no branch, or already has a checked-out
worktree directory."
  (when (and cr (forge-cp-cr-branch cr))
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (unless (and wt-path (file-directory-p wt-path))
        (cons (forge-cp-cr-branch cr)
              (and (not (eq (forge-cp-cr-status cr) 'not-opened)) t))))))

;;;; Todo Mark State & Triage Fallbacks

(defun forge-cp-ui--ticket-markable-p (ticket)
  "Return non-nil if TICKET is a real linked `Todo'/`Backlog' Story."
  (and ticket
       (not (forge-cp-ui--ticket-unlinked-p ticket))
       (forge-cp-ticket-repo ticket)
       (integerp (forge-cp-ticket-number ticket))
       (forge-cp-ticket-todo-p ticket)))

(defun forge-cp-ui--ticket-marked-p (ticket)
  "Return non-nil if TICKET is currently marked in `*forge-control-plane*'."
  (and ticket
       (forge-cp-ui--ticket-markable-p ticket)
       (member (forge-cp-ticket-id ticket) forge-cp-ui--marked-ticket-ids)
       t))

(defun forge-cp-ui-marked-tickets ()
  "Return ordered list of currently marked `Todo' `forge-cp-ticket' structs."
  (let ((out nil))
    (dolist (tid forge-cp-ui--marked-ticket-ids)
      (when-let* ((tkt (cl-find tid forge-cp-ui--tickets
                                :key #'forge-cp-ticket-id
                                :test #'equal)))
        (when (forge-cp-ui--ticket-markable-p tkt)
          (push tkt out))))
    (nreverse out)))

(defun forge-cp-ui-clear-marks (&optional ticket-ids)
  "Clear marks in `*forge-control-plane*'.
When TICKET-IDS is non-nil, clears only those IDs; otherwise clears all marks."
  (when-let* ((buf (get-buffer forge-cp-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq forge-cp-ui--marked-ticket-ids
              (if ticket-ids
                  (cl-remove-if (lambda (id) (member id ticket-ids))
                                forge-cp-ui--marked-ticket-ids)
                nil))
        (forge-cp-ui-render forge-cp-ui--tickets
                            forge-cp-ui--meta
                            forge-cp-ui--cached-worktrees)))))

(defun forge-cp-ui--fallback-project-meta ()
  "Return buffer-local Project v2 metadata from `*forge-control-plane*'."
  (or (when-let* ((buf (get-buffer forge-cp-buffer-name)))
        (when (buffer-live-p buf)
          (buffer-local-value 'forge-cp-ui--meta buf)))
      forge-cp-ui--meta))

(defun forge-cp-ui--fallback-surface-notice (notice)
  "Surface NOTICE in `*forge-control-plane*' header when callback is nil."
  (when-let* ((buf (get-buffer forge-cp-buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (setq forge-cp-ui--meta (plist-put (copy-sequence forge-cp-ui--meta) :notice notice))
        (forge-cp-ui-render forge-cp-ui--tickets forge-cp-ui--meta
                            forge-cp-ui--cached-worktrees)))))

(defun forge-cp-ui--rerender-cached ()
  "Re-render `*forge-control-plane*' from its buffer-local cached data."
  (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
    (when (buffer-live-p cp-buf)
      (with-current-buffer cp-buf
        (forge-cp-ui-render forge-cp-ui--tickets
                            forge-cp-ui--meta
                            forge-cp-ui--cached-worktrees)))))

(setq forge-cp-pane-rerender-fn #'forge-cp-ui--rerender-cached
      forge-cp-pane-on-agent-start-fn #'forge-cp-triage-maybe-auto-transition-ticket
      forge-cp-triage-fallback-meta-fn #'forge-cp-ui--fallback-project-meta
      forge-cp-triage-fallback-notice-fn #'forge-cp-ui--fallback-surface-notice)

(provide 'forge-cp-ui)
;;; forge-cp-ui.el ends here
