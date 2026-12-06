;;; forge-cp-ui.el --- Magit-section UI, right split & ghostel integration -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Mission Control buffer (`*forge-control-plane*') built on `magit-section',
;; with a hidden-until-needed reusable ~50% right split for `ghostel' shells
;; and `magit-status'.

;;; Code:

(require 'ansi-color)
(require 'cl-lib)
(require 'compile)
(require 'eieio)
(require 'magit-section)
(require 'subr-x)
(require 'transient)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)

;;;; External Declarations

(defvar ghostel-buffer-name)
(defvar ghostel-buffer-name-function)
(defvar ghostel--process)
(defvar ghostel--command-running)
(defvar ghostel-command-start-functions)
(defvar ghostel-command-finish-functions)
(defvar ghostel-exit-functions)
(defvar magit-display-buffer-function)
(defvar doom-real-buffer-modes)
(defvar evil-normal-state-map)
(defvar evil-snipe-disabled-modes)
(defvar persp-mode)
(defvar +workspace--last)
(defvar +workspaces-main)

(declare-function ghostel "ghostel" (&optional arg))
(declare-function ghostel-send-string "ghostel" (string))
(declare-function magit-status-setup-buffer "magit-status" (directory))
(declare-function magit-diff-range "magit-diff" (rev-or-range &optional args files))
(declare-function magit-show-commit "magit-diff" (rev &optional args files module))
(declare-function evil-visual-char "evil-commands" (&optional count Point mark type))
(declare-function persp-add-buffer "persp-mode" (buff-or-buffs &optional perspective switchorno))
(declare-function +workspace-current-name "workspaces" ())
(declare-function +workspace-exists-p "workspaces" (name))
(declare-function +workspace-list-names "workspaces" ())
(declare-function +workspace-switch "workspaces" (name &optional auto-create-p))
(declare-function +workspace/display "workspaces" ())
(declare-function centaur-tabs-mode-on-p "centaur-tabs" ())
(declare-function centaur-tabs-local-mode "centaur-tabs" (&optional arg))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-snipe-local-mode "evil-snipe" (&optional arg))
(declare-function evil-snipe-override-local-mode "evil-snipe" (&optional arg))
(declare-function vi-tilde-fringe-mode "vi-tilde-fringe" (&optional arg))

;;;; Constants & Buffer-Local State

(defconst forge-cp-buffer-name "*forge-control-plane*"
  "Name of the Git Control Plane buffer.")

(defvar-local forge-cp-worktree-path-stamp nil
  "Permanent buffer-local truename of the worktree owning a `ghostel' buffer.")
(put 'forge-cp-worktree-path-stamp 'permanent-local t)

(defvar-local forge-cp-ghostel-role nil
  "Role of a managed `ghostel' buffer: `'shell' or `'agent'.")
(put 'forge-cp-ghostel-role 'permanent-local t)

(defvar-local forge-cp-agent-state nil
  "Attention state for a managed agent `ghostel' buffer: `'waiting' or `'idle'.")
(put 'forge-cp-agent-state 'permanent-local t)

(defvar-local forge-cp-agent-last-activity 0.0
  "Float epoch time of the most recent PTY redraw in an agent buffer.")
(put 'forge-cp-agent-last-activity 'permanent-local t)

(defvar-local forge-cp-agent-label nil
  "Display label (e.g. \"opencode\", \"hermes\") for an agent `ghostel' buffer.")
(put 'forge-cp-agent-label 'permanent-local t)

(defvar forge-cp-ui--activity-render-timer nil
  "Debounced timer for lightweight UI badge refreshes on agent activity.")

(defvar forge-cp-ui--idle-recheck-timer nil
  "Timer that re-renders badges after `forge-cp-agent-active-window-seconds'.")

(defvar forge-cp-ui--agy-states nil
  "Cached alist of normalized workspace paths to Antigravity Desktop state plists.")

(defvar forge-cp-ui--agy-acked (make-hash-table :test 'equal)
  "Map of Antigravity `conversationId' to last acknowledged `updatedAt' timestamp.")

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

(defvar forge-cp-ui-state-change-hook nil
  "Normal hook run after `*forge-control-plane*' renders or agent states change.")

(defvar forge-cp-ui--detail-cache (make-hash-table :test 'equal)
  "Tier-2 cache mapping CR state keys to `(:files LIST :commits LIST)'.")

(defvar forge-cp-ui--detail-in-flight (make-hash-table :test 'equal)
  "Set of CR identity keys currently fetching Tier-2 details.")

(defvar forge-cp-ui-refresh-fn nil
  "Callback `(fn &optional force)' invoked to refresh data from `forge-cp'.")

(defvar forge-cp-ui-rebuild-fn nil
  "Callback `(fn include-todo-p)' invoked to rebuild tickets from cached data.")

(defvar forge-cp-ui-add-worktree-fn nil
  "Callback `(fn worktree)' to optimistically register a newly created worktree.")

(defvar forge-cp-ui-inspect-fn nil
  "Callback `(fn)' invoked to open the Right-Pane Inspector at point.")

(defvar forge-cp-ui-toggle-follow-fn nil
  "Callback `(fn)' invoked to toggle Inspector follow-cursor mode.")

(defvar forge-cp-ui-agy-dispatch-fn nil
  "Callback `(fn &optional force-picker)' to dispatch an issue to Antigravity.")

(defvar forge-cp-ui-agy-batch-dispatch-fn nil
  "Callback `(fn tickets)' to batch-dispatch marked Todo Stories.")

(defvar forge-cp-ui-agy-pick-fn nil
  "Callback `(fn)' invoked to pick or create a repo issue for Antigravity.")

(defvar forge-cp-ui-open-workspace-fn nil
  "Callback `(fn)' to open a Doom workspace (`W') for CR at point.")

(defvar forge-cp-ui-read-issue-fn nil
  "Optional `(fn prompt issues &rest opts)' for Marginalia/Embark picking.")

(defvar forge-cp-ui-capture-fn nil
  "Callback `(fn)' invoked to capture a new GitHub issue without dispatching.")

(defvar forge-cp-ui-project-meta-fn nil
  "Callback `(fn)' returning cached Project v2 metadata plist.")

(defvar forge-cp-ui-store-project-meta-fn nil
  "Callback `(fn meta-plist)' persisting fetched Project v2 metadata into cache.")

(defvar forge-cp-ui-set-notice-fn nil
  "Callback `(fn notice-str)' to surface a non-fatal header notice.")

(defvar forge-cp-ui-update-ticket-fn nil
  "Callback `(fn tid patch &optional fallback)' for optimistic ticket updates.")

(defvar forge-cp-ui-edit-issue-body-fn nil
  "Callback `(fn ticket)' invoked to edit a Story's issue body.")

(defvar forge-cp-ui-edit-issue-labels-fn nil
  "Callback `(fn ticket)' invoked to edit a Story's issue labels.")

(defvar forge-cp-ui-toggle-issue-state-fn nil
  "Callback `(fn ticket)' invoked to close or reopen a Story's issue.")

;; Testable async overrides for Project v2 mutations
(defvar forge-cp-ui-add-project-item-fn nil
  "Optional override `(fn project-id content-id callback)' for tests.")

(defvar forge-cp-ui-update-project-status-fn nil
  "Optional override `(fn proj-id item-id field-id opt-id cb)' for tests.")

(defvar forge-cp-ui-fetch-issue-node-id-fn nil
  "Optional override `(fn repo number callback)' for tests.")

(defvar forge-cp-ui-fetch-open-issues-fn nil
  "Optional override `(fn repos callback)' for tests.")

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

;;;; 3-Layer Per-Worktree Ghostel Integration

(defun forge-cp-ui--truename-dir (path)
  "Return canonical directory truename for PATH, or nil."
  (when (and (stringp path) (not (string-empty-p path)))
    (file-name-as-directory
     (condition-case nil
         (file-truename (expand-file-name path))
       (error (expand-file-name path))))))

(defun forge-cp-ui--ghostel-live-p (buf)
  "Return non-nil if BUF is a live `ghostel-mode' buffer with a live process."
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (derived-mode-p 'ghostel-mode)
              (boundp 'ghostel--process)
              (process-live-p ghostel--process)))))

(defun forge-cp-ui--ghostel-buffer-name (wt-path repo &optional role)
  "Compute deterministic `ghostel' buffer name for WT-PATH, REPO, and ROLE.
ROLE is `'shell' (default) or `'agent'."
  (let* ((repo-short (if (and (stringp repo) (not (string-empty-p repo)))
                         (file-name-nondirectory repo)
                       "repo"))
         (wt-base (file-name-nondirectory (directory-file-name wt-path)))
         (prefix (if (eq role 'agent) "*ghostel-agent:" "*ghostel:")))
    (format "%s%s:%s*" prefix repo-short wt-base)))

(defun forge-cp-ui--ghostel-role-matches-p (buf role)
  "Return non-nil if BUF matches ROLE (`'shell' or `'agent')."
  (let ((buf-role (buffer-local-value 'forge-cp-ghostel-role buf)))
    (if (eq role 'agent)
        (eq buf-role 'agent)
      (not (eq buf-role 'agent)))))

(defun forge-cp-ui-find-ghostel-buffer (wt-path &optional repo role)
  "Locate a live `ghostel' buffer for WT-PATH and ROLE (`'shell' or `'agent').
1. Buffer with `forge-cp-worktree-path-stamp' matching truename and ROLE.
2. Buffer with deterministic name for ROLE.
3. For `'shell' only: live `ghostel-mode' buffer inside WT-PATH (non-agent)."
  (when (and (stringp wt-path) (not (string-empty-p wt-path)))
    (let* ((role (or role 'shell))
           (target-true (forge-cp-ui--truename-dir wt-path))
           (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo role))
           (bufs (buffer-list)))
      (or
       ;; Layer 1: permanent worktree path stamp + role
       (cl-find-if
        (lambda (b)
          (and (forge-cp-ui--ghostel-live-p b)
               (forge-cp-ui--ghostel-role-matches-p b role)
               (let ((stamp (buffer-local-value 'forge-cp-worktree-path-stamp b)))
                 (and stamp (string= (forge-cp-ui--truename-dir stamp) target-true)))))
        bufs)
       ;; Layer 2: deterministic buffer name
       (let ((named (get-buffer det-name)))
         (when (and (forge-cp-ui--ghostel-live-p named)
                    (forge-cp-ui--ghostel-role-matches-p named role))
           named))
       ;; Layer 3 (shell only): any non-agent ghostel buffer inside wt-path
       (when (eq role 'shell)
         (cl-find-if
          (lambda (b)
            (and (forge-cp-ui--ghostel-live-p b)
                 (forge-cp-ui--ghostel-role-matches-p b 'shell)
                 (let ((dir (forge-cp-ui--truename-dir
                             (buffer-local-value 'default-directory b))))
                   (and dir (string-prefix-p target-true dir)))))
          bufs))))))

(defun forge-cp-ui-agent-status (buf)
  "Compute live status symbol for agent `ghostel' buffer BUF.
Returns `'waiting', `'running', `'active', or `'idle'."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (let ((now (float-time))
            (window (max 1 (or forge-cp-agent-active-window-seconds 4))))
        (cond
         ((eq forge-cp-agent-state 'waiting) 'waiting)
         ((and (numberp forge-cp-agent-last-activity)
               (> forge-cp-agent-last-activity 0.0)
               (< (- now forge-cp-agent-last-activity) window))
          'running)
         ((bound-and-true-p ghostel--command-running) 'active)
         (t 'idle))))))

(defun forge-cp-ui--schedule-badge-rerender (&optional delay)
  "Schedule a lightweight cached re-render of `*forge-control-plane*'."
  (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
    (when (and (buffer-live-p cp-buf) (get-buffer-window cp-buf t))
      (unless (and (timerp forge-cp-ui--activity-render-timer)
                   (memq forge-cp-ui--activity-render-timer timer-list))
        (setq forge-cp-ui--activity-render-timer
              (run-at-time
               (or delay 0.5) nil
               (lambda ()
                 (setq forge-cp-ui--activity-render-timer nil)
                 (when-let* ((b (get-buffer forge-cp-buffer-name)))
                   (when (and (buffer-live-p b) (get-buffer-window b t))
                     (with-current-buffer b
                       (forge-cp-ui-render forge-cp-ui--tickets
                                           forge-cp-ui--meta
                                           forge-cp-ui--cached-worktrees)))))))))))

(defun forge-cp-ui--schedule-idle-recheck ()
  "Schedule a re-render after the active window to decay `[agent:run]'."
  (when (timerp forge-cp-ui--idle-recheck-timer)
    (cancel-timer forge-cp-ui--idle-recheck-timer))
  (let ((wait (+ 0.5 (max 1 (or forge-cp-agent-active-window-seconds 4)))))
    (setq forge-cp-ui--idle-recheck-timer
          (run-at-time
           wait nil
           (lambda ()
             (setq forge-cp-ui--idle-recheck-timer nil)
             (forge-cp-ui--schedule-badge-rerender 0.05))))))

(defun forge-cp-ui--on-ghostel-command-start (buf)
  "Mark agent BUF active on OSC 133 command start."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (with-current-buffer buf
      (setq-local forge-cp-agent-state 'idle
                  forge-cp-agent-last-activity (float-time)))
    (forge-cp-ui--schedule-badge-rerender 0.2)
    (forge-cp-ui--schedule-idle-recheck)
    (run-hooks 'forge-cp-ui-state-change-hook)))

(defun forge-cp-ui--on-ghostel-command-finish (buf _exit-code)
  "Mark unselected agent BUF as `'waiting' on OSC 133 command finish."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (unless (eq (window-buffer (selected-window)) buf)
      (with-current-buffer buf
        (setq-local forge-cp-agent-state 'waiting)))
    (forge-cp-ui--schedule-badge-rerender 0.1)
    (run-hooks 'forge-cp-ui-state-change-hook)))

(defun forge-cp-ui--on-ghostel-exit (_buf _status)
  "Refresh `*forge-control-plane*' badges when a managed `ghostel' exits."
  (forge-cp-ui--schedule-badge-rerender 0.1)
  (run-hooks 'forge-cp-ui-state-change-hook))

(defun forge-cp-ui--on-ghostel-notification (&rest _)
  "Mark unselected agent buffer as `'waiting' on OSC 9 / OSC 777 notification."
  (let ((buf (current-buffer)))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent)
               (not (eq (window-buffer (selected-window)) buf)))
      (setq-local forge-cp-agent-state 'waiting)
      (forge-cp-ui--schedule-badge-rerender 0.1)
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui--on-ghostel-redraw (buf &optional _force)
  "Track recent PTY output activity in managed agent `ghostel' buffers."
  (when (and (buffer-live-p buf)
             (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent))
    (let* ((now (float-time))
           (prev (buffer-local-value 'forge-cp-agent-last-activity buf))
           (window (max 1 (or forge-cp-agent-active-window-seconds 4)))
           (was-idle (>= (- now (or prev 0.0)) window)))
      (with-current-buffer buf
        (setq-local forge-cp-agent-last-activity now))
      (when was-idle
        (forge-cp-ui--schedule-badge-rerender 0.3))
      (forge-cp-ui--schedule-idle-recheck))))

(defun forge-cp-ui-clear-waiting-on-focus (&optional _frame)
  "Clear `'waiting' badge when user focuses a managed agent buffer."
  (let ((buf (window-buffer (selected-window))))
    (when (and (buffer-live-p buf)
               (eq (buffer-local-value 'forge-cp-ghostel-role buf) 'agent)
               (eq (buffer-local-value 'forge-cp-agent-state buf) 'waiting))
      (with-current-buffer buf
        (setq-local forge-cp-agent-state 'idle))
      (forge-cp-ui--schedule-badge-rerender 0.05)
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui--install-ghostel-hooks ()
  "Wire `ghostel' command, notification, redraw, and exit hooks for radar."
  (add-hook 'ghostel-command-start-functions #'forge-cp-ui--on-ghostel-command-start)
  (add-hook 'ghostel-command-finish-functions #'forge-cp-ui--on-ghostel-command-finish)
  (add-hook 'ghostel-exit-functions #'forge-cp-ui--on-ghostel-exit)
  (advice-add 'ghostel--handle-notification :after #'forge-cp-ui--on-ghostel-notification)
  (advice-add 'ghostel--redraw-now :after #'forge-cp-ui--on-ghostel-redraw))

(with-eval-after-load 'ghostel
  (forge-cp-ui--install-ghostel-hooks))

(defun forge-cp-ui--resolve-agent-command (cmd-str)
  "Resolve executable path in CMD-STR, checking user CLI directories as fallback."
  (let* ((trimmed (string-trim (or cmd-str "")))
         (parts (split-string-and-unquote trimmed))
         (exe (car parts))
         (rest (cdr parts))
         (resolved
          (when exe
            (or (executable-find exe)
                (cl-find-if
                 #'file-executable-p
                 (mapcar (lambda (dir) (expand-file-name exe dir))
                         '("~/.opencode/bin"
                           "~/.local/bin"
                           "~/.cargo/bin"
                           "~/.npm-global/bin"
                           "/snap/bin"
                           "/usr/local/bin")))))))
    (if resolved
        (mapconcat #'shell-quote-argument (cons resolved rest) " ")
      trimmed)))

;;;; Antigravity Desktop Hook State Reader

(defun forge-cp-ui--normalize-path-key (path)
  "Normalize PATH for workspace matching (case-insensitive under `/mnt/')."
  (when (and (stringp path) (not (string-empty-p path)))
    (let* ((expanded (condition-case nil
                         (file-truename (expand-file-name path))
                       (error (expand-file-name path))))
           (clean (directory-file-name expanded)))
      (if (string-match-p "\\`/mnt/[A-Za-z]\\(?:/\\|\\'\\)" clean)
          (downcase clean)
        clean))))

(defun forge-cp-ui-read-antigravity-states (&optional dir now)
  "Read live Antigravity Desktop conversation states from DIR.
Returns a sorted alist of `(NORMALIZED-PATH . PLIST)' where PLIST has
`:status' (`'running', `'waiting', `'error'), `:conversation-id', and
`:updated-at'."
  (let ((state-dir (or dir forge-cp-antigravity-state-dir))
        (cur-time (or now (float-time)))
        (stale-limit (max 60 (or forge-cp-antigravity-stale-seconds 7200)))
        (run-limit (max 30 (or forge-cp-antigravity-running-timeout-seconds 600)))
        (by-ws (make-hash-table :test 'equal)))
    (when (and (stringp state-dir) (file-directory-p state-dir))
      (dolist (file (directory-files state-dir t "\\.json\\'"))
        (ignore-errors
          (let* ((raw (with-temp-buffer
                        (insert-file-contents file)
                        (buffer-string)))
                 (parsed (json-parse-string raw
                                            :object-type 'alist
                                            :array-type 'list
                                            :null-object nil
                                            :false-object nil))
                 (conv-id (alist-get 'conversationId parsed))
                 (workspaces (alist-get 'workspaces parsed))
                 (raw-status (alist-get 'status parsed))
                 (updated-at (or (alist-get 'updatedAt parsed) 0.0))
                 (age (- cur-time updated-at))
                 (status (cond
                          ((> age stale-limit) nil)
                          ((equal raw-status "running")
                           (when (<= age run-limit) 'running))
                          ((equal raw-status "waiting") 'waiting)
                          ((equal raw-status "error") 'error)
                          (t nil))))
            (when (and status workspaces)
              (dolist (ws workspaces)
                (when-let* ((key (forge-cp-ui--normalize-path-key ws)))
                  (let ((existing (gethash key by-ws)))
                    (when (or (null existing)
                              (> updated-at (or (plist-get existing :updated-at) 0.0)))
                      (puthash key
                               (list :status status
                                     :conversation-id conv-id
                                     :updated-at updated-at)
                               by-ws))))))))))
    (let ((alist nil))
      (maphash (lambda (k v) (push (cons k v) alist)) by-ws)
      (sort alist (lambda (a b) (string< (car a) (car b)))))))

(defun forge-cp-ui-antigravity-status-for-path (wt-path &optional states)
  "Return active Antigravity Desktop state plist matching WT-PATH, or nil."
  (when-let* ((wt-key (forge-cp-ui--normalize-path-key wt-path)))
    (let ((wt-prefix (concat wt-key "/"))
          (best nil))
      (dolist (entry (or states forge-cp-ui--agy-states))
        (let ((ws-key (car entry))
              (info (cdr entry)))
          (when (or (string= ws-key wt-key)
                    (string-prefix-p wt-prefix ws-key))
            (let* ((conv-id (plist-get info :conversation-id))
                   (updated-at (or (plist-get info :updated-at) 0.0))
                   (status (plist-get info :status))
                   (acked-at (and conv-id (gethash conv-id forge-cp-ui--agy-acked))))
              (unless (and (memq status '(waiting error))
                           acked-at
                           (>= acked-at updated-at))
                (when (or (null best)
                          (> updated-at (or (plist-get best :updated-at) 0.0)))
                  (setq best info)))))))
      best)))

(defun forge-cp-ui--ack-antigravity-for-cr (cr)
  "Acknowledge any waiting/error Antigravity Desktop alert on CR's worktree."
  (when-let* ((wt (and cr (forge-cp-cr-worktree cr)))
              (wt-path (forge-cp-worktree-path wt))
              (info (forge-cp-ui-antigravity-status-for-path wt-path))
              (conv-id (plist-get info :conversation-id)))
    (when (memq (plist-get info :status) '(waiting error))
      (puthash conv-id (or (plist-get info :updated-at) (float-time))
               forge-cp-ui--agy-acked)
      (forge-cp-ui--schedule-badge-rerender 0.05)
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui-poll-antigravity-states ()
  "Refresh cached Antigravity Desktop states and re-render only if changed."
  (let ((fresh (forge-cp-ui-read-antigravity-states)))
    (unless (equal fresh forge-cp-ui--agy-states)
      (setq forge-cp-ui--agy-states fresh)
      (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
        (when (and (buffer-live-p cp-buf) (get-buffer-window cp-buf t))
          (with-current-buffer cp-buf
            (forge-cp-ui-render forge-cp-ui--tickets
                                forge-cp-ui--meta
                                forge-cp-ui--cached-worktrees))))
      (run-hooks 'forge-cp-ui-state-change-hook))))

(defun forge-cp-ui--register-workspace-buffer (buf)
  "Register BUF with Doom's active `persp-mode' workspace if available."
  (when (and (buffer-live-p buf) (fboundp 'persp-add-buffer))
    (ignore-errors (persp-add-buffer buf))))

;;;; Hidden-Until-Needed Reusable Right Split

(defun forge-cp-ui--find-right-pane ()
  "Return the live right-pane window in the current frame, or nil.
Never returns a window currently displaying `*forge-control-plane*'."
  (let ((cp-buf (get-buffer forge-cp-buffer-name)))
    (cl-find-if (lambda (w)
                  (and (window-parameter w 'forge-cp-right-pane)
                       (not (eq (window-buffer w) cp-buf))))
                (window-list nil 'no-minibuf))))

(defun forge-cp-ui--ensure-right-pane ()
  "Return the reusable right-pane window, creating a ~50% right split if needed."
  (or (forge-cp-ui--find-right-pane)
      (let* ((cp-win (or (get-buffer-window forge-cp-buffer-name)
                         (selected-window)))
             (new-win
              (with-selected-window cp-win
                (if (>= (frame-width) 130)
                    (split-window-right)
                  (split-window-below)))))
        (set-window-parameter new-win 'forge-cp-right-pane t)
        new-win)))

(defun forge-cp--display-in-right-pane (buffer)
  "Display BUFFER in the reusable right split and return that window.
Configures `quit-restore' and `magit-dedicated' so pressing `q' in Magit
closes the right split back to full width and refocuses `*forge-control-plane*'
without killing background `ghostel' buffers."
  (let ((cp-win (get-buffer-window forge-cp-buffer-name))
        (win (forge-cp-ui--ensure-right-pane)))
    (set-window-buffer win buffer)
    (set-window-parameter win 'quit-restore (list 'window 'window cp-win buffer))
    (set-window-parameter win 'magit-dedicated t)
    (forge-cp-ui--register-workspace-buffer buffer)
    (select-window win)
    win))

(defun forge-cp-ui--open-or-toggle-ghostel (wt-path repo &optional no-toggle)
  "Open or toggle a regular shell `ghostel' for WT-PATH in the right split.
When NO-TOGGLE is non-nil, focus the existing terminal instead of hiding it."
  (unless (and (stringp wt-path) (file-directory-p wt-path))
    (user-error "Worktree directory does not exist: %s" wt-path))
  (let* ((existing (forge-cp-ui-find-ghostel-buffer wt-path repo 'shell))
         (right-win (forge-cp-ui--find-right-pane)))
    (if (and (not no-toggle)
             existing right-win (eq (window-buffer right-win) existing))
        ;; Toggle off: hide right split while keeping ghostel process alive.
        (delete-window right-win)
      (let ((win (forge-cp-ui--ensure-right-pane))
            (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo 'shell))
            (target-true (forge-cp-ui--truename-dir wt-path)))
        (set-window-parameter win 'magit-dedicated nil)
        (if existing
            (progn
              (with-current-buffer existing
                (setq-local forge-cp-worktree-path-stamp target-true)
                (setq-local forge-cp-ghostel-role 'shell))
              (set-window-buffer win existing)
              (forge-cp-ui--register-workspace-buffer existing)
              (select-window win))
          ;; Clean up any dead ghostel buffer sharing the deterministic name.
          (let ((stale (get-buffer det-name)))
            (when (and stale (not (forge-cp-ui--ghostel-live-p stale)))
              (kill-buffer stale)))
          (require 'ghostel)
          (select-window win)
          (let ((default-directory (file-name-as-directory (expand-file-name wt-path)))
                (ghostel-buffer-name det-name)
                (ghostel-buffer-name-function nil))
            (let ((buf (ghostel)))
              (when (buffer-live-p buf)
                (with-current-buffer buf
                  (setq-local forge-cp-worktree-path-stamp target-true)
                  (setq-local forge-cp-ghostel-role 'shell))
                (forge-cp-ui--register-workspace-buffer buf)))))
        ;; Re-render cached view so `[term]' indicator updates immediately.
        (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
          (with-current-buffer cp-buf
            (forge-cp-ui-render forge-cp-ui--tickets forge-cp-ui--meta
                                forge-cp-ui--cached-worktrees)))))))

(defun forge-cp-ui--prompt-agent-command ()
  "Prompt user for an agent CLI from `forge-cp-agent-commands'.
Returns `(LABEL . COMMAND-STRING)'."
  (let* ((labels (mapcar #'car forge-cp-agent-commands))
         (choice (completing-read "Agent command: " labels nil nil nil nil (car labels)))
         (trimmed (string-trim choice)))
    (when (string-empty-p trimmed)
      (user-error "No agent command selected"))
    (if-let* ((entry (assoc trimmed forge-cp-agent-commands)))
        entry
      (cons (file-name-nondirectory (car (split-string-and-unquote trimmed)))
            trimmed))))

(defun forge-cp-ui--open-or-toggle-agent (wt-path repo &optional force-new ticket)
  "Open or toggle a dedicated coding-agent `ghostel' buffer for WT-PATH.
Completely separate from the regular `t' shell buffer.
With non-nil FORCE-NEW, prompt to launch a fresh agent session.
When TICKET is provided and a fresh session starts, auto-transitions `Todo'
Stories to `In Progress' if `forge-cp-auto-transition-on-dispatch' is non-nil."
  (unless (and (stringp wt-path) (file-directory-p wt-path))
    (user-error "Worktree directory does not exist: %s" wt-path))
  (let* ((existing (forge-cp-ui-find-ghostel-buffer wt-path repo 'agent))
         (right-win (forge-cp-ui--find-right-pane)))
    (cond
     ((and (not force-new)
           existing right-win (eq (window-buffer right-win) existing))
      ;; Toggle off: hide right split while keeping agent running.
      (delete-window right-win))
     ((and (not force-new) existing)
      (let ((win (forge-cp-ui--ensure-right-pane))
            (target-true (forge-cp-ui--truename-dir wt-path)))
        (set-window-parameter win 'magit-dedicated nil)
        (with-current-buffer existing
          (setq-local forge-cp-worktree-path-stamp target-true)
          (setq-local forge-cp-ghostel-role 'agent)
          (setq-local forge-cp-agent-state 'idle))
        (set-window-buffer win existing)
        (forge-cp-ui--register-workspace-buffer existing)
        (select-window win)
        (forge-cp-ui--schedule-badge-rerender 0.05)))
     (t
      (let* ((spec (forge-cp-ui--prompt-agent-command))
             (label (car spec))
             (cmd (forge-cp-ui--resolve-agent-command (cdr spec)))
             (win (forge-cp-ui--ensure-right-pane))
             (det-name (forge-cp-ui--ghostel-buffer-name wt-path repo 'agent))
             (target-true (forge-cp-ui--truename-dir wt-path)))
        (when (and existing force-new)
          (unless (y-or-n-p (format "Kill existing agent buffer %s and restart? "
                                    (buffer-name existing)))
            (user-error "Kept existing agent buffer"))
          (let ((kill-buffer-query-functions nil))
            (kill-buffer existing)))
        (let ((stale (get-buffer det-name)))
          (when (and stale (not (forge-cp-ui--ghostel-live-p stale)))
            (kill-buffer stale)))
        (set-window-parameter win 'magit-dedicated nil)
        (require 'ghostel)
        (select-window win)
        (let ((default-directory (file-name-as-directory (expand-file-name wt-path)))
              (ghostel-buffer-name det-name)
              (ghostel-buffer-name-function nil))
          (let ((buf (ghostel)))
            (when (buffer-live-p buf)
              (with-current-buffer buf
                (setq-local forge-cp-worktree-path-stamp target-true)
                (setq-local forge-cp-ghostel-role 'agent)
                (setq-local forge-cp-agent-label label)
                (setq-local forge-cp-agent-state 'idle)
                (setq-local forge-cp-agent-last-activity (float-time)))
              (forge-cp-ui--register-workspace-buffer buf)
              ;; Launch bare agent CLI cleanly after shell initializes.
              (run-at-time
               0.15 nil
               (lambda ()
                 (when (forge-cp-ui--ghostel-live-p buf)
                   (with-current-buffer buf
                     (ghostel-send-string (concat cmd "\r")))))))))
        (when-let* ((cp-buf (get-buffer forge-cp-buffer-name)))
          (with-current-buffer cp-buf
            (forge-cp-ui-render forge-cp-ui--tickets forge-cp-ui--meta
                                forge-cp-ui--cached-worktrees)))
        (when ticket
          (forge-cp-ui-maybe-auto-transition-ticket ticket)))))))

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
              (when (forge-cp-ui-find-ghostel-buffer wt-path (forge-cp-cr-repo cr) 'shell)
                (push (propertize "[term]" 'font-lock-face 'forge-cp-term-badge) parts))
              (when-let* ((agent-buf (forge-cp-ui-find-ghostel-buffer
                                      wt-path (forge-cp-cr-repo cr) 'agent)))
                (push (forge-cp-ui--format-agent-badge agent-buf) parts))
              (when-let* ((agy-info (forge-cp-ui-antigravity-status-for-path wt-path))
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
                        (forge-cp-ui-antigravity-status-for-path wt-path))))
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
               (forge-cp-ui-antigravity-status-for-path wt-path))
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
                        (forge-cp-ui-antigravity-status-for-path wt-path)))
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

;;;; Interactive Commands

(defun forge-cp-ui-open-magit ()
  "Open `magit-status' in the right split for the CR worktree at point."
  (interactive)
  (let ((cr (forge-cp-ui--cr-at-point)))
    (unless cr
      (user-error "Move point to a PR / branch row first"))
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--ack-antigravity-for-cr cr)
        (require 'magit)
        (let ((magit-display-buffer-function #'forge-cp--display-in-right-pane))
          (magit-status-setup-buffer (file-name-as-directory wt-path))))
       ((y-or-n-p (format "No local worktree checked out for %s. Create one now? "
                          (or (forge-cp-cr-branch cr) (forge-cp-cr-title cr))))
        (forge-cp-ui-new-worktree))
       (t
        (message "No local worktree for this CR"))))))

(defun forge-cp-ui-toggle-section ()
  "Toggle section fold at point, lazily loading CR files & commits when unfolding."
  (interactive)
  (let ((sec (magit-current-section)))
    (when sec
      (magit-section-toggle sec)
      (when (and (object-of-class-p sec 'forge-cp-cr-section)
                 (not (oref sec hidden)))
        (forge-cp-ui--ensure-cr-details (oref sec value))))))

(defun forge-cp-ui-show-section ()
  "Expand section at point, lazily loading CR files & commits if needed."
  (interactive)
  (let ((sec (magit-current-section)))
    (when sec
      (magit-section-show sec)
      (when (and (object-of-class-p sec 'forge-cp-cr-section)
                 (not (oref sec hidden)))
        (forge-cp-ui--ensure-cr-details (oref sec value))))))

(defun forge-cp-ui--apply-filters (next-slices repo-filter)
  "Apply NEXT-SLICES and REPO-FILTER and re-render."
  (let* ((prev-todo (memq 'todo (forge-cp-ui--effective-filters)))
         (clean-slices (forge-cp-ui--normalize-filter-list next-slices))
         (next-todo (memq 'todo clean-slices)))
    (setq forge-cp-ui--active-filters clean-slices
          forge-cp-ui--active-filter (car clean-slices)
          forge-cp-ui--repo-filter (when (and (stringp repo-filter)
                                              (not (string-empty-p repo-filter)))
                                     repo-filter))
    (if (and (eq (current-buffer) (get-buffer forge-cp-buffer-name))
             (functionp forge-cp-ui-rebuild-fn)
             (or (and prev-todo (not next-todo))
                 (and next-todo (not prev-todo))))
        (funcall forge-cp-ui-rebuild-fn
                 (or forge-cp-ui--include-todo next-todo))
      (forge-cp-ui-render forge-cp-ui--tickets
                          forge-cp-ui--meta
                          forge-cp-ui--cached-worktrees))
    (message "forge-cp: filter → %s"
             (or (forge-cp-ui--format-filter-summary
                  clean-slices forge-cp-ui--repo-filter)
                 "all"))))

(defun forge-cp-ui-toggle-kpi-slice (slice)
  "Toggle Mission Control KPI filter SLICE and re-render.
Passing `'all' or nil clears all active KPI and repository filters."
  (interactive
   (list (intern (completing-read
                  "Toggle filter slice: "
                  '("all" "attention" "ci-fail" "ready" "active" "todo")
                  nil t))))
  (when-let* ((buf (or (and (derived-mode-p 'forge-control-plane-mode)
                            (current-buffer))
                       (get-buffer forge-cp-buffer-name))))
    (with-current-buffer buf
      (if (or (null slice) (eq slice 'all))
          (forge-cp-ui--apply-filters nil nil)
        (let* ((cur (forge-cp-ui--effective-filters))
               (next (if (memq slice cur)
                         (remq slice cur)
                       (append cur (list slice)))))
          (forge-cp-ui--apply-filters next forge-cp-ui--repo-filter))))))

(defun forge-cp-ui-filter-toggle-attention ()
  "Toggle the `attention' filter slice (`1')."
  (interactive)
  (forge-cp-ui-toggle-kpi-slice 'attention))

(defun forge-cp-ui-filter-toggle-ci-fail ()
  "Toggle the `ci-fail' filter slice (`2')."
  (interactive)
  (forge-cp-ui-toggle-kpi-slice 'ci-fail))

(defun forge-cp-ui-filter-toggle-ready ()
  "Toggle the `ready' filter slice (`3')."
  (interactive)
  (forge-cp-ui-toggle-kpi-slice 'ready))

(defun forge-cp-ui-filter-toggle-active ()
  "Toggle the `active' (local worktrees) filter slice (`4')."
  (interactive)
  (forge-cp-ui-toggle-kpi-slice 'active))

(defun forge-cp-ui-filter-toggle-todo ()
  "Toggle the `todo' (Todo / Backlog) filter slice (`5')."
  (interactive)
  (forge-cp-ui-toggle-kpi-slice 'todo))

(defun forge-cp-ui-clear-filters ()
  "Clear all active KPI and repository filters (`0' / `\\')."
  (interactive)
  (when-let* ((buf (or (and (derived-mode-p 'forge-control-plane-mode)
                            (current-buffer))
                       (get-buffer forge-cp-buffer-name))))
    (with-current-buffer buf
      (forge-cp-ui--apply-filters nil nil))))

(defun forge-cp-ui-toggle-repo-filter (repo)
  "Toggle repository filter for REPO and re-render."
  (interactive
   (list (completing-read
          "Filter repository: "
          (cons "all"
                (mapcar (lambda (s) (plist-get s :repo))
                        (forge-cp-ui--compute-repo-summaries forge-cp-ui--tickets)))
          nil t)))
  (when-let* ((buf (or (and (derived-mode-p 'forge-control-plane-mode)
                            (current-buffer))
                       (get-buffer forge-cp-buffer-name))))
    (with-current-buffer buf
      (setq forge-cp-ui--repo-filter
            (if (or (null repo)
                    (equal repo "all")
                    (string-empty-p repo)
                    (and forge-cp-ui--repo-filter
                         (forge-cp-ui--repo-matches-p repo forge-cp-ui--repo-filter)))
                nil
              repo))
      (forge-cp-ui-render forge-cp-ui--tickets
                          forge-cp-ui--meta
                          forge-cp-ui--cached-worktrees)
      (message "forge-cp: repo filter → %s"
               (or (and forge-cp-ui--repo-filter
                        (forge-cp-ui--repo-short-name forge-cp-ui--repo-filter))
                   "all")))))

(defun forge-cp-ui-filter-repo ()
  "Prompt to filter `*forge-control-plane*' to a single repository (or all)."
  (interactive)
  (let* ((summaries (forge-cp-ui--compute-repo-summaries forge-cp-ui--tickets))
         (choices (cons (cons "all (show every repository)" nil)
                        (mapcar (lambda (s)
                                  (let ((r (plist-get s :repo))
                                        (attn (plist-get s :attn))
                                        (act (plist-get s :active)))
                                    (cons (format "%s (%d active%s)"
                                                  r act
                                                  (if (> attn 0)
                                                      (format ", %d attn" attn)
                                                    ""))
                                          r)))
                                summaries)))
         (picked (completing-read
                  (format "Filter repo [current: %s]: "
                          (or (and forge-cp-ui--repo-filter
                                   (forge-cp-ui--repo-short-name forge-cp-ui--repo-filter))
                              "all"))
                  (mapcar #'car choices) nil t))
         (repo (cdr (assoc picked choices))))
    (setq forge-cp-ui--repo-filter repo)
    (forge-cp-ui-render forge-cp-ui--tickets
                        forge-cp-ui--meta
                        forge-cp-ui--cached-worktrees)
    (message "forge-cp: repo filter → %s"
             (or (and repo (forge-cp-ui--repo-short-name repo)) "all"))))

(defun forge-cp-ui-toggle-grouping ()
  "Toggle board grouping between `'story' (Story cards) and `'repo' (Repo cards)."
  (interactive)
  (let ((next (if (eq (forge-cp-ui--current-grouping) 'repo) 'story 'repo)))
    (setq forge-cp-ui--group-by next)
    (forge-cp-ui-render forge-cp-ui--tickets
                        forge-cp-ui--meta
                        forge-cp-ui--cached-worktrees)
    (message "forge-cp: grouping → %s" (if (eq next 'repo) "By Repo" "By Story"))))

(defun forge-cp-ui--filter-toggle-desc (slice label key-hint &optional count)
  "Return dynamic Transient description for filter SLICE."
  (let* ((active (memq slice (forge-cp-ui--effective-filters)))
         (badge (if active
                    (propertize "[ON]" 'face 'forge-cp-ci-pass)
                  (propertize "[  ]" 'face 'forge-cp-header-meta)))
         (cnt-str (if (integerp count)
                      (propertize (format " (%d)" count) 'face 'forge-cp-header-meta)
                    "")))
    (format "%s %s%s  (%s)" badge label cnt-str key-hint)))

(defun forge-cp-ui--board-kpis ()
  "Return KPI plist for current `*forge-control-plane*' buffer."
  (forge-cp-ui--compute-kpis forge-cp-ui--tickets))

(transient-define-prefix forge-cp-filter-menu ()
  "Composable filter & view menu for `*forge-control-plane*'."
  ["Composable Filters (combine any slices and repository)"
   [("a" forge-cp-ui-filter-toggle-attention
     :description (lambda ()
                    (forge-cp-ui--filter-toggle-desc
                     'attention "Attention (waiting/CI/conflicts)" "1"
                     (plist-get (forge-cp-ui--board-kpis) :attention)))
     :transient t)
    ("c" forge-cp-ui-filter-toggle-ci-fail
     :description (lambda ()
                    (forge-cp-ui--filter-toggle-desc
                     'ci-fail "CI Failing" "2"
                     (plist-get (forge-cp-ui--board-kpis) :ci-fail)))
     :transient t)
    ("r" forge-cp-ui-filter-toggle-ready
     :description (lambda ()
                    (forge-cp-ui--filter-toggle-desc
                     'ready "Ready to Merge" "3"
                     (plist-get (forge-cp-ui--board-kpis) :ready)))
     :transient t)
    ("w" forge-cp-ui-filter-toggle-active
     :description (lambda ()
                    (forge-cp-ui--filter-toggle-desc
                     'active "Active Worktrees" "4"
                     (plist-get (forge-cp-ui--board-kpis) :active)))
     :transient t)
    ("t" forge-cp-ui-filter-toggle-todo
     :description (lambda ()
                    (forge-cp-ui--filter-toggle-desc
                     'todo "Todo / Backlog" "5"
                     (or (plist-get forge-cp-ui--meta :todo-count)
                         (plist-get (forge-cp-ui--board-kpis) :todo))))
     :transient t)]
   [("R" forge-cp-ui-filter-repo
     :description (lambda ()
                    (format "Repository: %s  (R)"
                            (or (and forge-cp-ui--repo-filter
                                     (forge-cp-ui--repo-short-name forge-cp-ui--repo-filter))
                                "all")))
     :transient t)
    ("T" forge-cp-ui-toggle-todo
     :description (lambda ()
                    (format "Include Todo on board: %s  (f)"
                            (if forge-cp-ui--include-todo "ON" "OFF")))
     :transient t)
    ("S" forge-cp-ui-toggle-grouping
     :description (lambda ()
                    (format "Grouping: %s  (S)"
                            (if (eq (forge-cp-ui--current-grouping) 'repo) "By Repo" "By Story")))
     :transient t)
    ("x" "Clear all active filters  (0 / \\)" forge-cp-ui-clear-filters :transient t)
    ("q" "Done" transient-quit-one)]])

(defun forge-cp-ui-filter ()
  "Open the composable Transient filter menu (`/`)."
  (interactive)
  (call-interactively #'forge-cp-filter-menu))

(defun forge-cp-ui--render-patch-buffer (buf-name header patch &optional dir)
  "Display unified diff PATCH with HEADER in BUF-NAME in the right split."
  (let ((buf (get-buffer-create buf-name)))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (when header (insert header))
        (insert (or patch "(no textual patch returned for this file — binary or empty)\n")))
      (when (and dir (file-directory-p dir))
        (setq default-directory (file-name-as-directory dir)))
      (diff-mode)
      (setq-local buffer-read-only t)
      (goto-char (point-min)))
    (let ((win (forge-cp--display-in-right-pane buf)))
      (set-window-parameter win 'magit-dedicated t))))

(defun forge-cp-ui-diff-file-at-point ()
  "Show single-file diff in the right pane for the changed file at point."
  (interactive)
  (let ((fc (forge-cp-ui--file-at-point))
        (cr (forge-cp-ui--cr-at-point)))
    (unless (and fc cr)
      (user-error "Move point to a changed file row first"))
    (let* ((rel-path (forge-cp-file-change-path fc))
           (wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--ack-antigravity-for-cr cr)
        (let ((tracked-p (= 0 (call-process "git" nil nil nil
                                            "-C" wt-path
                                            "ls-files" "--error-unmatch" "--" rel-path))))
          (if (not tracked-p)
              ;; Brand-new untracked file: synthesize a clean unified diff preview.
              (let* ((abs (expand-file-name rel-path wt-path))
                     (content (if (file-readable-p abs)
                                  (with-temp-buffer
                                    (insert-file-contents abs nil 0 262144)
                                    (buffer-string))
                                ""))
                     (plus-lines (mapconcat (lambda (l) (concat "+" l))
                                            (split-string content "\n")
                                            "\n"))
                     (hdr (format "diff --git a/%s b/%s\nnew file (untracked)\n--- /dev/null\n+++ b/%s\n"
                                  rel-path rel-path rel-path)))
                (forge-cp-ui--render-patch-buffer
                 (format "*forge-cp-diff:%s*" (file-name-nondirectory rel-path))
                 hdr (concat plus-lines "\n") wt-path))
            (forge-cp-git-resolve-merge-base-async
             wt-path
             (lambda (rev)
               (if (null rev)
                   (message "forge-cp: could not determine merge-base for %s" wt-path)
                 (require 'magit-diff)
                 (let ((default-directory (file-name-as-directory wt-path))
                       (magit-display-buffer-function #'forge-cp--display-in-right-pane))
                   (magit-diff-range rev nil (list rel-path)))))))))
       (t
        (let* ((repo-short (file-name-nondirectory (or (forge-cp-cr-repo cr) "repo")))
               (num (or (forge-cp-cr-number cr) 0))
               (old-p (or (forge-cp-file-change-old-path fc) rel-path))
               (hdr (format "diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n"
                            old-p rel-path old-p rel-path)))
          (forge-cp-ui--render-patch-buffer
           (format "*forge-cp-patch:%s#%d:%s*"
                   repo-short num (file-name-nondirectory rel-path))
           hdr
           (forge-cp-file-change-patch fc))))))))

(defun forge-cp-ui-visit-file ()
  "Open the editable file at point in the right pane when checked out locally."
  (interactive)
  (let ((fc (forge-cp-ui--file-at-point))
        (cr (forge-cp-ui--cr-at-point)))
    (unless (and fc cr)
      (user-error "Move point to a changed file row first"))
    (let* ((rel-path (forge-cp-file-change-path fc))
           (wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (let ((abs-file (expand-file-name rel-path wt-path)))
          (unless (file-exists-p abs-file)
            (user-error "File deleted or not present on disk: %s" abs-file))
          (forge-cp-ui--ack-antigravity-for-cr cr)
          (let* ((buf (find-file-noselect abs-file))
                 (win (forge-cp--display-in-right-pane buf)))
            (set-window-parameter win 'magit-dedicated nil))))
       ((y-or-n-p (format "No local worktree checked out for %s. Create one now? "
                          (or (forge-cp-cr-branch cr) (forge-cp-cr-title cr))))
        (forge-cp-ui-new-worktree))
       (t
        (message "No local worktree checked out — press RET to view remote patch"))))))

(defun forge-cp-ui-visit-file-or-visual ()
  "Visit changed file at point on file rows, or start visual selection."
  (interactive)
  (if (forge-cp-ui--file-at-point)
      (forge-cp-ui-visit-file)
    (if (fboundp 'evil-visual-char)
        (call-interactively #'evil-visual-char)
      (call-interactively #'set-mark-command))))

(defun forge-cp-ui-show-commit-at-point ()
  "Show commit at point via `magit-show-commit' in the right split (or browser)."
  (interactive)
  (let ((cm (forge-cp-ui--commit-at-point))
        (cr (forge-cp-ui--cr-at-point)))
    (unless cm
      (user-error "Move point to a commit row first"))
    (let* ((sha (forge-cp-commit-sha cm))
           (wt (and cr (forge-cp-cr-worktree cr)))
           (local-dir (or (and wt (forge-cp-worktree-path wt)
                               (file-directory-p (forge-cp-worktree-path wt))
                               (forge-cp-worktree-path wt))
                          (and wt (forge-cp-worktree-repo-root wt)
                               (file-directory-p (forge-cp-worktree-repo-root wt))
                               (forge-cp-worktree-repo-root wt)))))
      (if (and local-dir
               (= 0 (call-process "git" nil nil nil "-C" local-dir
                                  "cat-file" "-e" (concat sha "^{commit}"))))
          (progn
            (require 'magit-diff)
            (let ((default-directory (file-name-as-directory local-dir))
                  (magit-display-buffer-function #'forge-cp--display-in-right-pane))
              (magit-show-commit sha)))
        (if-let* ((url (forge-cp-commit-url cm)))
            (browse-url url)
          (message "Commit %s is not fetched locally yet"
                   (or (forge-cp-commit-short-sha cm) sha)))))))

(defun forge-cp-ui-inspect ()
  "Open Right-Pane Inspector (`*forge-cp-inspect*') for Story or CR at point."
  (interactive)
  (if (functionp forge-cp-ui-inspect-fn)
      (funcall forge-cp-ui-inspect-fn)
    (user-error "Inspector module not loaded")))

(defun forge-cp-ui-toggle-inspect-follow ()
  "Toggle follow-cursor mode for the Right-Pane Inspector."
  (interactive)
  (if (functionp forge-cp-ui-toggle-follow-fn)
      (funcall forge-cp-ui-toggle-follow-fn)
    (user-error "Inspector module not loaded")))

(defun forge-cp-ui-send-to-antigravity (&optional force-picker)
  "Send the Story/Issue at point to Antigravity Desktop.
When Todo Stories are marked (`*') in `*forge-control-plane*' and FORCE-PICKER
is nil, opens the parallel batch fleet dispatch transient.
With prefix arg FORCE-PICKER (`C-u A'), always open the cross-repo picker."
  (interactive "P")
  (cond
   ((and (not force-picker)
         (derived-mode-p 'forge-control-plane-mode)
         (forge-cp-ui-marked-tickets)
         (functionp forge-cp-ui-agy-batch-dispatch-fn))
    (funcall forge-cp-ui-agy-batch-dispatch-fn (forge-cp-ui-marked-tickets)))
   ((functionp forge-cp-ui-agy-dispatch-fn)
    (funcall forge-cp-ui-agy-dispatch-fn force-picker))
   (t
    (user-error "Antigravity dispatch module not loaded"))))

(defun forge-cp-ui-pick-issue-for-antigravity ()
  "Pick an open issue across local repos (or create one) and send to Antigravity."
  (interactive)
  (if (functionp forge-cp-ui-agy-pick-fn)
      (funcall forge-cp-ui-agy-pick-fn)
    (user-error "Antigravity dispatch module not loaded")))

(defun forge-cp-ui-capture-issue ()
  "Capture a new GitHub issue to Project v2 Backlog/Todo without dispatching."
  (interactive)
  (if (functionp forge-cp-ui-capture-fn)
      (funcall forge-cp-ui-capture-fn)
    (user-error "Capture module not loaded")))

(defun forge-cp-ui-ret ()
  "Context-aware RET: KPI/Repo pill, file diff, commit, check, CR Magit, or fold."
  (interactive)
  (let ((kpi-slice (get-text-property (point) 'forge-cp-kpi-filter))
        (repo-filter (get-text-property (point) 'forge-cp-repo-filter))
        (help-action (get-text-property (point) 'forge-cp-help-action)))
    (cond
     (help-action
      (call-interactively #'forge-cp-dispatch))
     (kpi-slice
      (forge-cp-ui-toggle-kpi-slice kpi-slice))
     (repo-filter
      (forge-cp-ui-toggle-repo-filter repo-filter))
     ((forge-cp-ui--file-at-point)
      (forge-cp-ui-diff-file-at-point))
     ((forge-cp-ui--commit-at-point)
      (forge-cp-ui-show-commit-at-point))
     ((forge-cp-ui--check-at-point)
      (forge-cp-ui-browse))
     ((let ((sec (magit-current-section)))
        (and sec (or (object-of-class-p sec 'forge-cp-checks-group-section)
                     (object-of-class-p sec 'forge-cp-files-group-section)
                     (object-of-class-p sec 'forge-cp-commits-group-section))))
      (magit-section-toggle (magit-current-section)))
     ((forge-cp-ui--cr-at-point)
      (let* ((cr (forge-cp-ui--cr-at-point))
             (wt (forge-cp-cr-worktree cr))
             (wt-path (and wt (forge-cp-worktree-path wt))))
        (if (and wt-path (file-directory-p wt-path))
            (forge-cp-ui-open-magit)
          (if (forge-cp-cr-url cr)
              (browse-url (forge-cp-cr-url cr))
            (forge-cp-ui-open-magit)))))
     ((forge-cp-ui--section-of-class 'forge-cp-ticket-section)
      (magit-section-toggle (forge-cp-ui--section-of-class 'forge-cp-ticket-section)))
     ((forge-cp-ui--section-of-class 'forge-cp-repo-section)
      (magit-section-toggle (forge-cp-ui--section-of-class 'forge-cp-repo-section)))
     (t
      (message "Nothing actionable at point")))))

(defun forge-cp-ui-toggle-terminal ()
  "Open or toggle the regular per-worktree `ghostel' shell in the right split."
  (interactive)
  (let ((cr (forge-cp-ui--cr-at-point)))
    (unless cr
      (user-error "Move point to a PR / branch row first"))
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--open-or-toggle-ghostel wt-path (forge-cp-cr-repo cr)))
       ((y-or-n-p (format "No local worktree checked out for %s. Create one now? "
                          (or (forge-cp-cr-branch cr) (forge-cp-cr-title cr))))
        (forge-cp-ui-new-worktree))
       (t
        (message "No local worktree for this CR"))))))

(defun forge-cp-ui-toggle-agent (&optional force-new)
  "Open or toggle a dedicated coding-agent `ghostel' buffer in the right split.
Uses a separate `*ghostel-agent:...*' buffer independent from `t'.
With prefix arg FORCE-NEW (`C-u a'), prompt to start a fresh agent session."
  (interactive "P")
  (let ((cr (forge-cp-ui--cr-at-point))
        (ticket (forge-cp-ui--ticket-at-point)))
    (unless cr
      (user-error "Move point to a PR / branch row first"))
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--open-or-toggle-agent wt-path (forge-cp-cr-repo cr) force-new ticket))
       ((y-or-n-p (format "No local worktree checked out for %s. Create one now? "
                          (or (forge-cp-cr-branch cr) (forge-cp-cr-title cr))))
        (forge-cp-ui-new-worktree))
       (t
        (message "No local worktree for this CR"))))))

(defun forge-cp-ui-diff-branch ()
  "Open `magit-diff-range' against the branch merge-base in the right split.
Shows all committed and uncommitted changes on the CR's local worktree."
  (interactive)
  (let ((cr (forge-cp-ui--cr-at-point)))
    (unless cr
      (user-error "Move point to a PR / branch row first"))
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (unless (and wt-path (file-directory-p wt-path))
        (user-error "No local worktree checked out for %s"
                    (or (forge-cp-cr-branch cr) (forge-cp-cr-title cr))))
      (forge-cp-ui--ack-antigravity-for-cr cr)
      (message "Resolving merge-base for %s..." (or (forge-cp-cr-branch cr) wt-path))
      (forge-cp-git-resolve-merge-base-async
       wt-path
       (lambda (rev)
         (if (null rev)
             (message "forge-cp: could not determine default base branch for %s" wt-path)
           (require 'magit-diff)
           (let ((default-directory (file-name-as-directory wt-path))
                 (magit-display-buffer-function #'forge-cp--display-in-right-pane))
             (magit-diff-range rev))))))))

(defun forge-cp-ui--pick-actions-target ()
  "Return GitHub Actions target plist at point, or nil."
  (let* ((chk (forge-cp-ui--check-at-point))
         (cr (forge-cp-ui--cr-at-point))
         (wt (and cr (forge-cp-cr-worktree cr)))
         (wt-path (and wt (forge-cp-worktree-path wt))))
    (cond
     (chk
      (when-let* ((parsed (forge-cp-github-parse-actions-url (forge-cp-check-url chk))))
        (list :repo (plist-get parsed :repo)
              :run-id (plist-get parsed :run-id)
              :job-id (plist-get parsed :job-id)
              :name (or (forge-cp-check-name chk) "job")
              :failed-p (eq (forge-cp-check-status chk) 'fail)
              :wt-path wt-path)))
     (cr
      (let* ((checks (forge-cp-cr-checks cr))
             (chosen (or (cl-find-if
                          (lambda (c)
                            (and (eq (forge-cp-check-status c) 'fail)
                                 (forge-cp-github-parse-actions-url (forge-cp-check-url c))))
                          checks)
                         (cl-find-if
                          (lambda (c)
                            (forge-cp-github-parse-actions-url (forge-cp-check-url c)))
                          checks))))
        (when chosen
          (let ((parsed (forge-cp-github-parse-actions-url (forge-cp-check-url chosen))))
            (list :repo (plist-get parsed :repo)
                  :run-id (plist-get parsed :run-id)
                  :job-id (plist-get parsed :job-id)
                  :name (or (forge-cp-check-name chosen) "run")
                  :failed-p (eq (forge-cp-check-status chosen) 'fail)
                  :wt-path wt-path))))))))

(defun forge-cp-ui-view-ci-logs ()
  "Fetch GitHub Actions logs for the check or PR at point into the right split.
Opens in `compilation-mode' rooted at the CR's local worktree when available."
  (interactive)
  (let ((target (forge-cp-ui--pick-actions-target)))
    (unless target
      (user-error "No GitHub Actions check run found at point"))
    (let* ((repo (plist-get target :repo))
           (run-id (plist-get target :run-id))
           (job-id (plist-get target :job-id))
           (name (plist-get target :name))
           (failed-p (plist-get target :failed-p))
           (wt-path (plist-get target :wt-path))
           (buf-name (format "*forge-cp-ci:%s:%s*"
                             (file-name-nondirectory repo)
                             (forge-cp-worktree-slug name))))
      (message "Fetching GitHub Actions logs for %s (%s)..." name repo)
      (forge-cp-github-fetch-actions-log-async
       repo run-id job-id failed-p
       (lambda (ok text)
         (if (not ok)
             (message "forge-cp: failed to fetch CI logs: %s" text)
           (let ((buf (get-buffer-create buf-name)))
             (with-current-buffer buf
               (let ((inhibit-read-only t))
                 (erase-buffer)
                 (insert text)
                 (ansi-color-apply-on-region (point-min) (point-max)))
               (when (and wt-path (file-directory-p wt-path))
                 (setq default-directory (file-name-as-directory wt-path)))
               (compilation-mode)
               (setq-local forge-cp-ci-repo repo)
               (goto-char (point-min)))
             (let ((win (forge-cp--display-in-right-pane buf)))
               (set-window-parameter win 'magit-dedicated nil)))))))))

(defun forge-cp-ui--reveal-section (sec)
  "Unfold all hidden ancestors of SEC, move point to its start, and highlight."
  (let ((ancestors nil)
        (cur (oref sec parent)))
    (while (and cur (not (eq cur magit-root-section)))
      (push cur ancestors)
      (setq cur (oref cur parent)))
    (dolist (anc ancestors)
      (when (oref anc hidden)
        (magit-section-show anc)))
    (goto-char (oref sec start))
    (magit-section-update-highlight)))

(defun forge-cp-ui--collect-attention-sections ()
  "Return list of `(SECTION . REASON)' for attention CRs in buffer order."
  (let ((items nil))
    (when magit-root-section
      (magit-map-sections
       (lambda (sec)
         (when (object-of-class-p sec 'forge-cp-cr-section)
           (when-let* ((reason (forge-cp-ui--cr-attention-reason (oref sec value))))
             (push (cons sec reason) items))))
       magit-root-section))
    (nreverse items)))

(defun forge-cp-ui-next-attention ()
  "Jump to the next CR needing attention (waiting agent/agy, failed CI, conflicts)."
  (interactive)
  (let ((agent-waiting nil)
        (other-attn nil))
    (dolist (item (forge-cp-ui--collect-attention-sections))
      (let ((reason (cdr item)))
        (if (or (string-suffix-p "waiting" reason)
                (string-prefix-p "Antigravity" reason))
            (push item agent-waiting)
          (push item other-attn))))
    (let* ((candidates (append (nreverse agent-waiting) (nreverse other-attn)))
           (cur-pos (point))
           (next (or (cl-find-if (lambda (item) (> (oref (car item) start) cur-pos))
                                 candidates)
                     (car candidates))))
      (if (null next)
          (message "forge-cp: all clear — no agents waiting or failing checks")
        (let ((sec (car next))
              (reason (cdr next)))
          (forge-cp-ui--reveal-section sec)
          (message "Attention: %s (%s)"
                   (or (forge-cp-cr-branch (oref sec value))
                       (forge-cp-cr-title (oref sec value)))
                   reason))))))

(defun forge-cp-ui-next-attention-item ()
  "Jump forward in buffer order to the next CR needing attention (`]!')."
  (interactive)
  (let* ((items (forge-cp-ui--collect-attention-sections))
         (line-end (line-end-position))
         (next (or (cl-find-if (lambda (item) (> (oref (car item) start) line-end))
                               items)
                   (car items))))
    (if (null next)
        (message "forge-cp: all clear — no attention items")
      (forge-cp-ui--reveal-section (car next))
      (message "Attention: %s (%s)"
               (or (forge-cp-cr-branch (oref (car next) value))
                   (forge-cp-cr-title (oref (car next) value)))
               (cdr next)))))

(defun forge-cp-ui-prev-attention-item ()
  "Jump backward in buffer order to the previous CR needing attention (`[!')."
  (interactive)
  (let* ((items (forge-cp-ui--collect-attention-sections))
         (line-beg (line-beginning-position))
         (prev (or (car (last (cl-remove-if-not
                               (lambda (item) (< (oref (car item) start) line-beg))
                               items)))
                   (car (last items)))))
    (if (null prev)
        (message "forge-cp: all clear — no attention items")
      (forge-cp-ui--reveal-section (car prev))
      (message "Attention: %s (%s)"
               (or (forge-cp-cr-branch (oref (car prev) value))
                   (forge-cp-cr-title (oref (car prev) value)))
               (cdr prev)))))

(defun forge-cp-ui--story-sections ()
  "Return all `forge-cp-ticket-section' instances in buffer order."
  (let ((sections nil))
    (when magit-root-section
      (magit-map-sections
       (lambda (sec)
         (when (object-of-class-p sec 'forge-cp-ticket-section)
           (push sec sections)))
       magit-root-section))
    (nreverse sections)))

(defun forge-cp-ui-next-story ()
  "Move point to the next Story heading (`gj')."
  (interactive)
  (let* ((stories (forge-cp-ui--story-sections))
         (line-end (line-end-position))
         (next (cl-find-if (lambda (s) (> (oref s start) line-end)) stories)))
    (if next
        (forge-cp-ui--reveal-section next)
      (message "forge-cp: already at last story"))))

(defun forge-cp-ui-prev-story ()
  "Move point to the previous Story heading (`gk')."
  (interactive)
  (let* ((stories (forge-cp-ui--story-sections))
         (line-beg (line-beginning-position))
         (prev (car (last (cl-remove-if-not
                           (lambda (s) (< (oref s start) line-beg))
                           stories)))))
    (if prev
        (forge-cp-ui--reveal-section prev)
      (message "forge-cp: already at first story"))))

(defun forge-cp-ui-goto-definition ()
  "Context-aware `gd': visit file, or open worktree/repo directory in right pane."
  (interactive)
  (cond
   ((forge-cp-ui--file-at-point)
    (forge-cp-ui-visit-file))
   ((forge-cp-ui--cr-at-point)
    (let* ((cr (forge-cp-ui--cr-at-point))
           (wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--ack-antigravity-for-cr cr)
        (let* ((buf (dired-noselect (file-name-as-directory (expand-file-name wt-path))))
               (win (forge-cp--display-in-right-pane buf)))
          (set-window-parameter win 'magit-dedicated nil)))
       ((and (forge-cp-cr-url cr) (not (string-empty-p (forge-cp-cr-url cr))))
        (browse-url (forge-cp-cr-url cr)))
       (t
        (user-error "No local worktree or URL for this CR")))))
   ((forge-cp-ui--ticket-at-point)
    (let* ((tkt (forge-cp-ui--ticket-at-point))
           (wt-cr (cl-find-if #'forge-cp-ui--cr-active-work-p
                              (forge-cp-ticket-crs tkt)))
           (wt-path (and wt-cr (forge-cp-worktree-path (forge-cp-cr-worktree wt-cr)))))
      (cond
       ((and wt-path (file-directory-p wt-path))
        (forge-cp-ui--ack-antigravity-for-cr wt-cr)
        (let* ((buf (dired-noselect (file-name-as-directory (expand-file-name wt-path))))
               (win (forge-cp--display-in-right-pane buf)))
          (set-window-parameter win 'magit-dedicated nil)))
       ((and (forge-cp-ticket-url tkt) (not (string-empty-p (forge-cp-ticket-url tkt))))
        (browse-url (forge-cp-ticket-url tkt)))
       (t
        (user-error "No local worktree or URL for %s"
                    (or (forge-cp-ticket-short-id tkt) "this Story"))))))
   ((forge-cp-ui--repo-at-point)
    (let* ((repo (forge-cp-ui--repo-at-point))
           (repos (forge-cp-git-list-base-repos forge-cp-ui--cached-worktrees))
           (base-dir (cdr (assoc repo repos))))
      (unless (and base-dir (file-directory-p base-dir))
        (user-error "No local base clone found for %s" repo))
      (let* ((buf (dired-noselect (file-name-as-directory (expand-file-name base-dir))))
             (win (forge-cp--display-in-right-pane buf)))
        (set-window-parameter win 'magit-dedicated nil))))
   (t
    (user-error "Move point to a file, CR, Story, or repository row first"))))

(defun forge-cp-ui-open-worktree-workspace ()
  "Open/switch to a dedicated Doom workspace (`W') rooted at CR's worktree."
  (interactive)
  (if (functionp forge-cp-ui-open-workspace-fn)
      (funcall forge-cp-ui-open-workspace-fn)
    (user-error "Doom workspace integration not loaded")))

;;;; Todo Row Marking (* / u / U)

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

(defun forge-cp-ui--advance-to-next-story ()
  "Advance point to the next Story heading after marking/unmarking."
  (let* ((stories (forge-cp-ui--story-sections))
         (line-end (line-end-position))
         (next (cl-find-if (lambda (s) (> (oref s start) line-end)) stories)))
    (when next
      (forge-cp-ui--reveal-section next))))

(defun forge-cp-ui-toggle-mark ()
  "Toggle `*` selection mark on the `Todo' Story at point and advance."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (forge-cp-ui--ticket-markable-p tkt)
      (user-error "Only Todo/Backlog Stories with a GitHub issue can be marked"))
    (let ((tid (forge-cp-ticket-id tkt)))
      (if (member tid forge-cp-ui--marked-ticket-ids)
          (setq forge-cp-ui--marked-ticket-ids
                (delete tid forge-cp-ui--marked-ticket-ids))
        (setq forge-cp-ui--marked-ticket-ids
              (append forge-cp-ui--marked-ticket-ids (list tid)))))
    (forge-cp-ui-render forge-cp-ui--tickets
                        forge-cp-ui--meta
                        forge-cp-ui--cached-worktrees)
    (forge-cp-ui--advance-to-next-story)
    (message "forge-cp: %d Todo %s marked"
             (length (forge-cp-ui-marked-tickets))
             (if (= (length (forge-cp-ui-marked-tickets)) 1) "story" "stories"))))

(defun forge-cp-ui-unmark-story ()
  "Remove selection mark from the Story at point and advance."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless tkt
      (user-error "Move point to a Story row first"))
    (let ((tid (forge-cp-ticket-id tkt)))
      (setq forge-cp-ui--marked-ticket-ids
            (delete tid forge-cp-ui--marked-ticket-ids)))
    (forge-cp-ui-render forge-cp-ui--tickets
                        forge-cp-ui--meta
                        forge-cp-ui--cached-worktrees)
    (forge-cp-ui--advance-to-next-story)))

(defun forge-cp-ui-unmark-all ()
  "Clear all `*` marks in `*forge-control-plane*'."
  (interactive)
  (let ((n (length forge-cp-ui--marked-ticket-ids)))
    (setq forge-cp-ui--marked-ticket-ids nil)
    (forge-cp-ui-render forge-cp-ui--tickets
                        forge-cp-ui--meta
                        forge-cp-ui--cached-worktrees)
    (message "forge-cp: cleared %d %s" n (if (= n 1) "mark" "marks"))))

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

(defun forge-cp-ui-new-worktree ()
  "Create a new managed worktree for the Story or CR at point and open `ghostel'."
  (interactive)
  (let* ((cr (forge-cp-ui--cr-at-point))
         (ticket (forge-cp-ui--ticket-at-point))
         (repos (forge-cp-git-list-base-repos forge-cp-ui--cached-worktrees)))
    (unless repos
      (user-error "No local base git repositories found in %S" forge-cp-repo-directories))
    (let* ((preferred-repo (or (and cr (forge-cp-cr-repo cr))
                               (and ticket (forge-cp-ticket-repo ticket))))
           (default-match (assoc preferred-repo repos))
           (chosen-repo-name
            (if (and default-match (or cr (= (length repos) 1)))
                (car default-match)
              (completing-read "Target repository: "
                               (mapcar #'car repos)
                               nil t nil nil (car default-match))))
           (base-path (cdr (assoc chosen-repo-name repos)))
           (checkout-spec (forge-cp-ui--cr-checkout-spec cr))
           (existing-remote-p (cdr checkout-spec))
           (branch-name
            (if checkout-spec
                (car checkout-spec)
              (let* ((default-slug
                      (if ticket
                          (forge-cp-worktree-slug
                           (downcase (truncate-string-to-width
                                      (or (forge-cp-ticket-title ticket) "work")
                                      32 nil nil nil)))
                        "work"))
                     (slug (read-string
                            (format "Branch slug (%s): " chosen-repo-name)
                            default-slug)))
                (if ticket
                    (forge-cp-format-branch-for-ticket ticket chosen-repo-name slug)
                  (forge-cp-worktree-slug slug))))))
      (message "Creating worktree %s in %s..." branch-name chosen-repo-name)
      (forge-cp-git-create-worktree-async
       base-path branch-name existing-remote-p
       (lambda (ok path-or-err)
         (if (not ok)
             (message "forge-cp: worktree creation failed: %s" path-or-err)
           (message "forge-cp: created worktree %s" path-or-err)
           (when (functionp forge-cp-ui-add-worktree-fn)
             (funcall forge-cp-ui-add-worktree-fn
                      (forge-cp-worktree-create
                       :repo chosen-repo-name
                       :repo-root base-path
                       :branch branch-name
                       :path path-or-err
                       :dirty nil
                       :ahead 0
                       :behind 0)))
           (forge-cp-ui--open-or-toggle-ghostel path-or-err chosen-repo-name t)
           (let ((transitioned (and ticket
                                    (forge-cp-ui-maybe-auto-transition-ticket ticket))))
             (unless transitioned
               (when (functionp forge-cp-ui-refresh-fn)
                 (funcall forge-cp-ui-refresh-fn t))))))))))

(defun forge-cp-ui-toggle-todo ()
  "Toggle visibility of \"Todo\" board stories in `*forge-control-plane*'."
  (interactive)
  (setq forge-cp-ui--include-todo (not forge-cp-ui--include-todo))
  (if (functionp forge-cp-ui-rebuild-fn)
      (funcall forge-cp-ui-rebuild-fn forge-cp-ui--include-todo)
    (when (functionp forge-cp-ui-refresh-fn)
      (funcall forge-cp-ui-refresh-fn t)))
  (message "forge-cp: Todo stories %s"
           (if forge-cp-ui--include-todo "shown" "hidden")))

;;;; Project v2 Status Transitions & Issue Triage

(defun forge-cp-ui--project-meta ()
  "Return cached Project v2 metadata plist (`:project-id', `:status-options')."
  (or (and (functionp forge-cp-ui-project-meta-fn)
           (funcall forge-cp-ui-project-meta-fn))
      (when-let* ((buf (get-buffer forge-cp-buffer-name)))
        (when (buffer-live-p buf)
          (buffer-local-value 'forge-cp-ui--meta buf)))
      forge-cp-ui--meta))

(defun forge-cp-ui--find-status-option (status-options target-name)
  "Find `(CANONICAL-NAME . OPTION-ID)' in STATUS-OPTIONS matching TARGET-NAME."
  (when (and (stringp target-name) (not (string-empty-p (string-trim target-name))))
    (let ((needle (forge-cp--normalize-board-status target-name)))
      (cl-find-if (lambda (pair)
                    (string= (forge-cp--normalize-board-status (car pair)) needle))
                  status-options))))

(defun forge-cp-ui-resolve-default-new-issue-status (status-options)
  "Resolve the default Status column name for newly created issues.
Checks `forge-cp-default-new-issue-status' first, then \"Backlog\", \"Todo\",
\"Ready\", and finally the first non-\"Done\" entry in STATUS-OPTIONS."
  (when status-options
    (or (when-let* ((pref (and (stringp forge-cp-default-new-issue-status)
                               (forge-cp-ui--find-status-option
                                status-options forge-cp-default-new-issue-status))))
          (car pref))
        (cl-some (lambda (candidate)
                   (car (forge-cp-ui--find-status-option status-options candidate)))
                 '("Backlog" "Todo" "Ready"))
        (car (cl-find-if (lambda (pair)
                           (not (string= (forge-cp--normalize-board-status (car pair)) "done")))
                         status-options))
        (caar status-options))))

(defun forge-cp-ui-auto-add-ticket-to-project (ticket &optional on-done)
  "Automatically add newly created TICKET to the active Project v2 board.
Respects `forge-cp-auto-add-created-issues' and uses
`forge-cp-ui-resolve-default-new-issue-status' to pick the initial Status
column.  If disabled or Project v2 metadata is unavailable, invokes ON-DONE
with `(nil nil)' without signaling an error."
  (let* ((meta (and forge-cp-auto-add-created-issues
                    (forge-cp-ui--project-meta)))
         (options (plist-get meta :status-options))
         (target-status (forge-cp-ui-resolve-default-new-issue-status options)))
    (if (and ticket
             (plist-get meta :project-id)
             (plist-get meta :status-field-id)
             target-status)
        (forge-cp-ui-transition-ticket-status ticket target-status t on-done)
      (when (functionp on-done)
        (funcall on-done nil nil))
      nil)))

(defun forge-cp-ui--surface-project-notice (notice)
  "Display non-fatal NOTICE in `*forge-control-plane*' header and echo area."
  (when (and (stringp notice) (not (string-empty-p notice)))
    (if (functionp forge-cp-ui-set-notice-fn)
        (funcall forge-cp-ui-set-notice-fn notice)
      (when-let* ((buf (get-buffer forge-cp-buffer-name)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (setq forge-cp-ui--meta (plist-put (copy-sequence forge-cp-ui--meta) :notice notice))
            (forge-cp-ui-render forge-cp-ui--tickets forge-cp-ui--meta
                                forge-cp-ui--cached-worktrees)))))
    (message "forge-cp: %s" notice)))

(defun forge-cp-ui--completing-read-ordered (prompt candidates &optional default require-match)
  "Run `completing-read' preserving CANDIDATES display order."
  (let ((table (lambda (string pred action)
                 (if (eq action 'metadata)
                     '(metadata (display-sort-function . identity)
                                (cycle-sort-function . identity))
                   (complete-with-action action candidates string pred)))))
    (completing-read prompt table nil require-match nil nil default)))

(defun forge-cp-ui-transition-ticket-status (ticket target-status &optional quiet-p on-done)
  "Transition `forge-cp-ticket' TICKET to TARGET-STATUS on GitHub Project v2.
Automatically adds off-board issues to the active Project v2 board first (and
resolves their GraphQL `node-id' if missing).  When QUIET-P is non-nil,
returns nil silently instead of signaling `user-error' when Project v2 metadata
is unavailable.  Optional ON-DONE is invoked with `(OK-P ERROR-OR-NIL)'."
  (let* ((meta (forge-cp-ui--project-meta))
         (project-id (plist-get meta :project-id))
         (field-id (plist-get meta :status-field-id))
         (options (plist-get meta :status-options))
         (opt (forge-cp-ui--find-status-option options target-status))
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
                   (forge-cp-ui--surface-project-notice err-msg)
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

(defun forge-cp-ui--resolve-active-status-name (&optional status-options)
  "Return preferred active status name from STATUS-OPTIONS, or \"In Progress\"."
  (or (cl-some (lambda (candidate)
                 (car (forge-cp-ui--find-status-option status-options candidate)))
               '("In Progress" "Active" "Doing"))
      "In Progress"))

(defun forge-cp-ui-maybe-auto-transition-ticket (ticket)
  "Auto-transition TICKET from `Backlog'/`Todo'/`Ready' to active if configured.
Returns non-nil if a transition was initiated, nil otherwise."
  (when (and forge-cp-auto-transition-on-dispatch
             ticket
             (forge-cp-ticket-repo ticket)
             (integerp (forge-cp-ticket-number ticket))
             (member (forge-cp--normalize-board-status
                      (forge-cp-ticket-board-status ticket))
                     '("todo" "backlog" "ready")))
    (let* ((options (plist-get (forge-cp-ui--project-meta) :status-options))
           (target (forge-cp-ui--resolve-active-status-name options)))
      (forge-cp-ui-transition-ticket-status ticket target t))))

(defun forge-cp-ui-prompt-status-for-ticket (ticket)
  "Prompt for a Project v2 Status option and transition TICKET."
  (unless (and ticket
               (forge-cp-ticket-repo ticket)
               (integerp (forge-cp-ticket-number ticket))
               (not (equal (forge-cp-ticket-id ticket) "UNLINKED")))
    (user-error "Move point to a GitHub Issue Story first"))
  (let* ((meta (forge-cp-ui--project-meta))
         (options (plist-get meta :status-options)))
    (unless (and (plist-get meta :project-id)
                 (plist-get meta :status-field-id)
                 options)
      (user-error "GitHub Project v2 metadata unavailable — sync first (`gr') or check project scope"))
    (let* ((names (mapcar #'car options))
           (cur (or (forge-cp-ticket-board-status ticket) ""))
           (cur-norm (forge-cp--normalize-board-status cur))
           (active-opt (cl-some (lambda (candidate)
                                  (car (forge-cp-ui--find-status-option options candidate)))
                                '("In Progress" "Active" "Doing")))
           (default-opt
            (cond
             ((member cur-norm '("todo" "backlog" "ready"))
              active-opt)
             ((member cur-norm '("in progress" "active" "doing"))
              (car (forge-cp-ui--find-status-option options "Done")))
             (t
              (or active-opt (car names)))))
           (verb (if (forge-cp-ticket-project-item-id ticket) "Status" "Add to board with Status"))
           (picked (forge-cp-ui--completing-read-ordered
                    (format "%s for %s [%s]: "
                            verb
                            (or (forge-cp-ticket-short-id ticket) (forge-cp-ticket-id ticket))
                            (if (string-empty-p cur) "off-board" cur))
                    names default-opt t)))
      (when (and (stringp picked) (not (string-empty-p picked)))
        (forge-cp-ui-transition-ticket-status ticket picked nil)))))

(defun forge-cp-ui-set-status ()
  "Transition the Story at point between Project v2 Status columns."
  (interactive)
  (let ((ticket (forge-cp-ui--ticket-at-point)))
    (forge-cp-ui-prompt-status-for-ticket ticket)))

(defun forge-cp-ui-add-issue-to-project ()
  "Add an existing GitHub issue to Project v2 and set its initial Status.
If point is on an off-board Story, adds it directly; otherwise prompts from
open issues across local repositories (or accepts `owner/repo#N')."
  (interactive)
  (let ((meta (forge-cp-ui--project-meta)))
    (unless (and (plist-get meta :project-id)
                 (plist-get meta :status-field-id)
                 (plist-get meta :status-options))
      (user-error "GitHub Project v2 metadata unavailable — sync first (`gr') or check project scope")))
  (let ((tkt (and (derived-mode-p 'forge-control-plane-mode)
                  (forge-cp-ui--ticket-at-point))))
    (if (and tkt
             (forge-cp-ticket-repo tkt)
             (integerp (forge-cp-ticket-number tkt))
             (not (equal (forge-cp-ticket-id tkt) "UNLINKED"))
             (null (forge-cp-ticket-project-item-id tkt)))
        (forge-cp-ui-prompt-status-for-ticket tkt)
      (let* ((all-repos (forge-cp-git-list-base-repos forge-cp-ui--cached-worktrees))
             (gh-repos (cl-remove-if-not
                        (lambda (pair) (string-match-p "/" (car pair)))
                        all-repos))
             (repo-names (mapcar #'car gh-repos))
             (fetch-fn (or forge-cp-ui-fetch-open-issues-fn
                           #'forge-cp-github-fetch-open-issues-async)))
        (if (null repo-names)
            (let* ((raw (string-trim (read-string "GitHub issue (owner/repo#N): ")))
                   (parsed (forge-cp-parse-ticket-id raw)))
              (unless parsed
                (user-error "Expected format owner/repo#N, got: %s" raw))
              (forge-cp-ui-prompt-status-for-ticket
               (forge-cp-ticket-create
                :id raw
                :short-id (forge-cp-ticket-short-id-from-id raw)
                :repo (car parsed)
                :number (cdr parsed)
                :title raw
                :board-status "Off-board")))
          (progn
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
                                 (:raw (when-let* ((parsed (forge-cp-parse-ticket-id
                                                            (string-trim (cdr sel)))))
                                         (let ((tid (string-trim (cdr sel))))
                                           (forge-cp-ticket-create
                                            :id tid
                                            :short-id (forge-cp-ticket-short-id-from-id tid)
                                            :repo (car parsed)
                                            :number (cdr parsed)
                                            :title tid
                                            :board-status "Off-board"))))))
                           (let ((by-label (make-hash-table :test 'equal))
                                 (labels nil))
                             (dolist (item issues)
                               (let ((lbl (format "%-32s  %s"
                                                  (or (forge-cp-ticket-id item) "")
                                                  (or (forge-cp-ticket-title item) ""))))
                                 (puthash lbl item by-label)
                                 (push lbl labels)))
                             (let ((picked (forge-cp-ui--completing-read-ordered
                                            prompt (nreverse labels) nil nil)))
                               (or (gethash picked by-label)
                                   (when-let* ((parsed (forge-cp-parse-ticket-id (string-trim picked))))
                                     (let ((tid (string-trim picked)))
                                       (forge-cp-ticket-create
                                        :id tid
                                        :short-id (forge-cp-ticket-short-id-from-id tid)
                                        :repo (car parsed)
                                        :number (cdr parsed)
                                        :title tid
                                        :board-status "Off-board")))))))))
                   (if chosen
                       (forge-cp-ui-prompt-status-for-ticket chosen)
                     (user-error "Select an issue or enter owner/repo#N"))))))))))))

(defun forge-cp-ui-edit-issue-body ()
  "Edit the GitHub Issue body for the Story at point in `*forge-cp-compose*'."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (if (functionp forge-cp-ui-edit-issue-body-fn)
        (funcall forge-cp-ui-edit-issue-body-fn tkt)
      (user-error "Inspector module not loaded"))))

(defun forge-cp-ui-edit-issue-labels ()
  "Edit GitHub Issue labels for the Story at point."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (if (functionp forge-cp-ui-edit-issue-labels-fn)
        (funcall forge-cp-ui-edit-issue-labels-fn tkt)
      (user-error "Inspector module not loaded"))))

(defun forge-cp-ui-toggle-issue-state ()
  "Close or reopen the GitHub Issue for the Story at point."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (if (functionp forge-cp-ui-toggle-issue-state-fn)
        (funcall forge-cp-ui-toggle-issue-state-fn tkt)
      (user-error "Inspector module not loaded"))))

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

(defun forge-cp-ui-browse ()
  "Open the URL of the check, PR, Story, or Project v2 board in the browser."
  (interactive)
  (let ((url (forge-cp-ui--url-at-point)))
    (if (and (stringp url) (not (string-empty-p url)))
        (browse-url url)
      (user-error "No URL associated with item at point"))))

(defun forge-cp-ui-refresh ()
  "Manually refresh GitHub and local git state (bypasses focus debounce)."
  (interactive)
  (if (functionp forge-cp-ui-refresh-fn)
      (funcall forge-cp-ui-refresh-fn t)
    (message "forge-cp: refresh handler not initialized")))

(defun forge-cp-ui--leave-dedicated-workspace ()
  "Switch away from `forge-cp-workspace-name' while keeping it alive.
Returns non-nil if a workspace switch was performed, nil otherwise."
  (when (and (stringp forge-cp-workspace-name)
             (not (string-empty-p forge-cp-workspace-name))
             (bound-and-true-p persp-mode)
             (fboundp '+workspace-current-name)
             (fboundp '+workspace-switch)
             (equal (+workspace-current-name) forge-cp-workspace-name))
    (let* ((last (and (boundp '+workspace--last) +workspace--last))
           (other-existing
            (and (fboundp '+workspace-list-names)
                 (cl-find-if (lambda (ws)
                               (and (stringp ws)
                                    (not (equal ws forge-cp-workspace-name))))
                             (+workspace-list-names))))
           (fallback-main
            (if (and (boundp '+workspaces-main)
                     (stringp +workspaces-main)
                     (not (equal +workspaces-main forge-cp-workspace-name)))
                +workspaces-main
              "main"))
           (target
            (cond
             ((and (stringp last)
                   (not (equal last forge-cp-workspace-name))
                   (fboundp '+workspace-exists-p)
                   (+workspace-exists-p last))
              last)
             (other-existing other-existing)
             (t fallback-main))))
      (+workspace-switch target t)
      (when (fboundp '+workspace/display)
        (+workspace/display))
      t)))

(defun forge-cp-ui-quit ()
  "Leave `*forge-control-plane*'.
When in the dedicated `forge-cp-workspace-name' workspace, switches back to
the previous workspace (or opens a fresh main workspace with the Doom
homescreen if none exists) while keeping the `forge-cp' workspace intact.
Otherwise hides any open right pane and buries `*forge-control-plane*'."
  (interactive)
  (unless (forge-cp-ui--leave-dedicated-workspace)
    (when-let* ((right-win (forge-cp-ui--find-right-pane)))
      (when (and (window-live-p right-win) (not (one-window-p t)))
        (delete-window right-win)))
    (quit-window)))

;;;; Transient Help Menu

(transient-define-prefix forge-cp-dispatch ()
  "Git Control Plane detailed command & keybinding reference."
  [["Inspect & Navigate"
    ("RET" "Context action: diff file, commit, Magit, toggle pill, or URL" forge-cp-ui-ret)
    ("i"   "Open Inspector in right pane (also `K' in Evil)"              forge-cp-ui-inspect)
    ("I"   "Toggle Inspector follow-cursor preview mode"                  forge-cp-ui-toggle-inspect-follow)
    ("gd"  "Jump to file, worktree directory, or repo base (Emacs: M-.)"  forge-cp-ui-goto-definition)
    ("gj"  "Jump to next Story heading (Emacs: M-n)"                      forge-cp-ui-next-story)
    ("gk"  "Jump to previous Story heading (Emacs: M-p)"                  forge-cp-ui-prev-story)
    ("!"   "Jump to next item needing attention (agents first)"           forge-cp-ui-next-attention)
    ("]!"  "Jump forward to next attention item (buffer order)"           forge-cp-ui-next-attention-item)
    ("[!"  "Jump backward to previous attention item (buffer order)"      forge-cp-ui-prev-attention-item)
    ("o"   "Open PR, issue, check, commit, or repo in browser"            forge-cp-ui-browse)]
   ["Filter & View"
    ("/"   "Open composable Filter menu (slices + repo)"                  forge-cp-ui-filter)
    ("1"   "Toggle Attention filter (waiting agents, CI fail, conflicts)" forge-cp-ui-filter-toggle-attention)
    ("2"   "Toggle CI Failing filter"                                     forge-cp-ui-filter-toggle-ci-fail)
    ("3"   "Toggle Ready-to-Merge filter (open, clean, approved)"         forge-cp-ui-filter-toggle-ready)
    ("4"   "Toggle Active Worktrees filter (checked-out locally)"         forge-cp-ui-filter-toggle-active)
    ("5"   "Toggle Todo / Backlog filter"                                 forge-cp-ui-filter-toggle-todo)
    ("R"   "Filter by repository"                                         forge-cp-ui-filter-repo)
    ("0"   "Clear all active filters (also `\\')"                         forge-cp-ui-clear-filters)
    ("S"   "Toggle Repo vs Story board grouping"                          forge-cp-ui-toggle-grouping)
    ("f"   "Toggle showing Todo / Backlog stories on board"               forge-cp-ui-toggle-todo)]]
  [["Worktrees, Git & Agents"
    ("t"   "Toggle per-worktree `ghostel' shell (right pane)"             forge-cp-ui-toggle-terminal)
    ("a"   "Toggle coding-agent terminal (`C-u a' restarts fresh)"        forge-cp-ui-toggle-agent)
    ("A"   "Dispatch Story or marked fleet to Antigravity (`C-u A' pick)" forge-cp-ui-send-to-antigravity)
    ("c"   "Pick or create any repo issue -> Antigravity"                 forge-cp-ui-pick-issue-for-antigravity)
    ("W"   "Open CR worktree in dedicated Doom workspace (`repo#N')"      forge-cp-ui-open-worktree-workspace)
    ("w"   "Create new managed worktree for Story / CR"                   forge-cp-ui-new-worktree)
    ("m"   "Open Magit status for worktree (right pane)"                  forge-cp-ui-open-magit)
    ("d"   "Diff branch vs merge-base (right pane)"                       forge-cp-ui-diff-branch)
    ("v"   "Visit changed file in worktree (right pane)"                  forge-cp-ui-visit-file)]
   ["Issues, Triage, Folding & Sync"
    ("n"   "Capture new GitHub issue to Project v2 Backlog"               forge-cp-ui-capture-issue)
    ("s"   "Move Story between Project v2 Status columns"                 forge-cp-ui-set-status)
    ("P"   "Add existing / off-board issue to Project v2"                 forge-cp-ui-add-issue-to-project)
    ("e"   "Edit Story issue body in Markdown compose buffer"             forge-cp-ui-edit-issue-body)
    ("L"   "Edit Story issue labels"                                      forge-cp-ui-edit-issue-labels)
    ("X"   "Close or reopen Story GitHub issue"                           forge-cp-ui-toggle-issue-state)
    ("*"   "Mark/unmark Todo Story for batch fleet dispatch (`u'/`U')"    forge-cp-ui-toggle-mark)
    ("l"   "View GitHub Actions log for check / PR (right pane)"          forge-cp-ui-view-ci-logs)
    ("TAB" "Fold/unfold section (lazily loads PR files & commits)"        forge-cp-ui-toggle-section)
    ("S-TAB" "Cycle all folds globally (`M-1'/`M-2'/`M-3' by level)"      magit-section-cycle-global)
    ("gr"  "Force refresh GitHub + local git (Emacs: `g')"                forge-cp-ui-refresh)
    ("q"   "Leave `forge-cp' workspace / quit control plane"              forge-cp-ui-quit)]])

;;;; Major Mode & Keymaps

(defvar forge-control-plane-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map magit-section-mode-map)
    (define-key map (kbd "TAB")       #'forge-cp-ui-toggle-section)
    (define-key map [tab]             #'forge-cp-ui-toggle-section)
    (define-key map [backtab]         #'magit-section-cycle-global)
    (define-key map (kbd "M-1")       #'magit-section-show-level-1-all)
    (define-key map (kbd "M-2")       #'magit-section-show-level-2-all)
    (define-key map (kbd "M-3")       #'magit-section-show-level-3-all)
    (define-key map (kbd "RET")       #'forge-cp-ui-ret)
    (define-key map [return]          #'forge-cp-ui-ret)
    (define-key map (kbd "i")         #'forge-cp-ui-inspect)
    (define-key map (kbd "K")         #'forge-cp-ui-inspect)
    (define-key map (kbd "I")         #'forge-cp-ui-toggle-inspect-follow)
    (define-key map (kbd "M-.")       #'forge-cp-ui-goto-definition)
    (define-key map (kbd "M-n")       #'forge-cp-ui-next-story)
    (define-key map (kbd "M-p")       #'forge-cp-ui-prev-story)
    (define-key map (kbd "m")         #'forge-cp-ui-open-magit)
    (define-key map (kbd "d")         #'forge-cp-ui-diff-branch)
    (define-key map (kbd "v")         #'forge-cp-ui-visit-file-or-visual)
    (define-key map (kbd "t")         #'forge-cp-ui-toggle-terminal)
    (define-key map (kbd "a")         #'forge-cp-ui-toggle-agent)
    (define-key map (kbd "A")         #'forge-cp-ui-send-to-antigravity)
    (define-key map (kbd "c")         #'forge-cp-ui-pick-issue-for-antigravity)
    (define-key map (kbd "W")         #'forge-cp-ui-open-worktree-workspace)
    (define-key map (kbd "*")         #'forge-cp-ui-toggle-mark)
    (define-key map (kbd "u")         #'forge-cp-ui-unmark-story)
    (define-key map (kbd "U")         #'forge-cp-ui-unmark-all)
    (define-key map (kbd "n")         #'forge-cp-ui-capture-issue)
    (define-key map (kbd "l")         #'forge-cp-ui-view-ci-logs)
    (define-key map (kbd "!")         #'forge-cp-ui-next-attention)
    (define-key map (kbd "]!")        #'forge-cp-ui-next-attention-item)
    (define-key map (kbd "[!")        #'forge-cp-ui-prev-attention-item)
    (define-key map (kbd "/")         #'forge-cp-ui-filter)
    (define-key map (kbd "1")         #'forge-cp-ui-filter-toggle-attention)
    (define-key map (kbd "2")         #'forge-cp-ui-filter-toggle-ci-fail)
    (define-key map (kbd "3")         #'forge-cp-ui-filter-toggle-ready)
    (define-key map (kbd "4")         #'forge-cp-ui-filter-toggle-active)
    (define-key map (kbd "5")         #'forge-cp-ui-filter-toggle-todo)
    (define-key map (kbd "0")         #'forge-cp-ui-clear-filters)
    (define-key map (kbd "\\")        #'forge-cp-ui-clear-filters)
    (define-key map (kbd "R")         #'forge-cp-ui-filter-repo)
    (define-key map (kbd "S")         #'forge-cp-ui-toggle-grouping)
    (define-key map (kbd "w")         #'forge-cp-ui-new-worktree)
    (define-key map (kbd "s")         #'forge-cp-ui-set-status)
    (define-key map (kbd "P")         #'forge-cp-ui-add-issue-to-project)
    (define-key map (kbd "e")         #'forge-cp-ui-edit-issue-body)
    (define-key map (kbd "L")         #'forge-cp-ui-edit-issue-labels)
    (define-key map (kbd "X")         #'forge-cp-ui-toggle-issue-state)
    (define-key map (kbd "f")         #'forge-cp-ui-toggle-todo)
    (define-key map (kbd "o")         #'forge-cp-ui-browse)
    (define-key map (kbd "g")         #'forge-cp-ui-refresh)
    (define-key map (kbd "?")         #'forge-cp-dispatch)
    (define-key map (kbd "q")         #'forge-cp-ui-quit)
    map)
  "Keymap for `forge-control-plane-mode'.")

(defun forge-cp-ui--setup-evil-bindings ()
  "Configure Evil normal and motion state bindings for `forge-control-plane-mode'."
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'forge-control-plane-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal motion) forge-control-plane-mode-map
      (kbd "TAB")       #'forge-cp-ui-toggle-section
      [tab]             #'forge-cp-ui-toggle-section
      [backtab]         #'magit-section-cycle-global
      (kbd "M-1")       #'magit-section-show-level-1-all
      (kbd "M-2")       #'magit-section-show-level-2-all
      (kbd "M-3")       #'magit-section-show-level-3-all
      (kbd "za")        #'forge-cp-ui-toggle-section
      (kbd "zc")        #'magit-section-hide
      (kbd "zo")        #'forge-cp-ui-show-section
      (kbd "RET")       #'forge-cp-ui-ret
      [return]          #'forge-cp-ui-ret
      (kbd "i")         #'forge-cp-ui-inspect
      (kbd "K")         #'forge-cp-ui-inspect
      (kbd "I")         #'forge-cp-ui-toggle-inspect-follow
      (kbd "gd")        #'forge-cp-ui-goto-definition
      (kbd "gj")        #'forge-cp-ui-next-story
      (kbd "gk")        #'forge-cp-ui-prev-story
      (kbd "m")         #'forge-cp-ui-open-magit
      (kbd "d")         #'forge-cp-ui-diff-branch
      (kbd "v")         #'forge-cp-ui-visit-file-or-visual
      (kbd "t")         #'forge-cp-ui-toggle-terminal
      (kbd "a")         #'forge-cp-ui-toggle-agent
      (kbd "A")         #'forge-cp-ui-send-to-antigravity
      (kbd "c")         #'forge-cp-ui-pick-issue-for-antigravity
      (kbd "W")         #'forge-cp-ui-open-worktree-workspace
      (kbd "*")         #'forge-cp-ui-toggle-mark
      (kbd "u")         #'forge-cp-ui-unmark-story
      (kbd "U")         #'forge-cp-ui-unmark-all
      (kbd "n")         #'forge-cp-ui-capture-issue
      (kbd "l")         #'forge-cp-ui-view-ci-logs
      (kbd "!")         #'forge-cp-ui-next-attention
      (kbd "]!")        #'forge-cp-ui-next-attention-item
      (kbd "[!")        #'forge-cp-ui-prev-attention-item
      (kbd "/")         #'forge-cp-ui-filter
      (kbd "1")         #'forge-cp-ui-filter-toggle-attention
      (kbd "2")         #'forge-cp-ui-filter-toggle-ci-fail
      (kbd "3")         #'forge-cp-ui-filter-toggle-ready
      (kbd "4")         #'forge-cp-ui-filter-toggle-active
      (kbd "5")         #'forge-cp-ui-filter-toggle-todo
      (kbd "0")         #'forge-cp-ui-clear-filters
      (kbd "\\")        #'forge-cp-ui-clear-filters
      (kbd "R")         #'forge-cp-ui-filter-repo
      (kbd "S")         #'forge-cp-ui-toggle-grouping
      (kbd "w")         #'forge-cp-ui-new-worktree
      (kbd "s")         #'forge-cp-ui-set-status
      (kbd "P")         #'forge-cp-ui-add-issue-to-project
      (kbd "e")         #'forge-cp-ui-edit-issue-body
      (kbd "L")         #'forge-cp-ui-edit-issue-labels
      (kbd "X")         #'forge-cp-ui-toggle-issue-state
      (kbd "f")         #'forge-cp-ui-toggle-todo
      (kbd "o")         #'forge-cp-ui-browse
      (kbd "gr")        #'forge-cp-ui-refresh
      (kbd "?")         #'forge-cp-dispatch
      (kbd "q")         #'forge-cp-ui-quit)))

(with-eval-after-load 'evil
  (forge-cp-ui--setup-evil-bindings))

(with-eval-after-load 'evil-snipe
  (when (boundp 'evil-snipe-disabled-modes)
    (add-to-list 'evil-snipe-disabled-modes 'forge-control-plane-mode)))

(define-derived-mode forge-control-plane-mode magit-section-mode "Forge-CP"
  "Major mode for the Doom Emacs Git Control Plane (`*forge-control-plane*')."
  :group 'forge-cp
  (setq-local truncate-lines t)
  (setq-local buffer-read-only t)
  (setq-local magit-section-cache-visibility t)
  (setq-local forge-cp-ui--group-by forge-cp-default-grouping)
  ;; Prevent evil-snipe from stealing `s' / `S' in mission control.
  (when (and (bound-and-true-p evil-snipe-local-mode)
             (fboundp 'evil-snipe-local-mode))
    (evil-snipe-local-mode -1))
  (when (and (bound-and-true-p evil-snipe-override-local-mode)
             (fboundp 'evil-snipe-override-local-mode))
    (evil-snipe-override-local-mode -1))
  ;; Clean mission-control chrome.
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (setq-local display-line-numbers nil)
  (when (and (bound-and-true-p vi-tilde-fringe-mode)
             (fboundp 'vi-tilde-fringe-mode))
    (vi-tilde-fringe-mode -1))
  (when (and (fboundp 'centaur-tabs-mode-on-p)
             (fboundp 'centaur-tabs-local-mode)
             (centaur-tabs-mode-on-p))
    (centaur-tabs-local-mode 1))
  (when (and (bound-and-true-p minimap-mode)
             (fboundp 'minimap-mode))
    (minimap-mode -1)))

(provide 'forge-cp-ui)
;;; forge-cp-ui.el ends here
