;;; forge-cp-commands.el --- Interactive commands, keymaps & transients for forge-cp -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Top-of-stack interactive commands, Todo row marking (`*'/`u'/`U'),
;; composable filter & help Transient menus, `forge-control-plane-mode',
;; keymaps, and Evil bindings for `*forge-control-plane*'.
;;
;; Sitting above `forge-cp-ui', `forge-cp-inspect', `forge-cp-agy',
;; `forge-cp-capture', and `forge-cp-doom', this module calls feature entry
;; points directly without upward `forge-cp-ui-*-fn' callbacks.

;;; Code:

(require 'ansi-color)
(require 'cl-lib)
(require 'compile)
(require 'magit-section)
(require 'subr-x)
(require 'transient)
(require 'forge-cp-core)
(require 'forge-cp-git)
(require 'forge-cp-github)
(require 'forge-cp-pane)
(require 'forge-cp-agy-state)
(require 'forge-cp-triage)
(require 'forge-cp-ui)
(require 'forge-cp-inspect)
(require 'forge-cp-agy)
(require 'forge-cp-capture)
(require 'forge-cp-doom)

;;;; External Declarations

(defvar magit-display-buffer-function)
(defvar evil-normal-state-map)
(defvar evil-snipe-disabled-modes)
(defvar persp-mode)
(defvar +workspace--last)
(defvar +workspaces-main)

(declare-function magit-status-setup-buffer "magit-status" (directory))
(declare-function magit-diff-range "magit-diff" (rev-or-range &optional args files))
(declare-function magit-show-commit "magit-diff" (rev &optional args files module))
(declare-function evil-visual-char "evil-commands" (&optional count Point mark type))
(declare-function +workspace-current-name "workspaces" ())
(declare-function +workspace-exists-p "workspaces" (name))
(declare-function +workspace-list-names "workspaces" ())
(declare-function +workspace-switch "workspaces" (name &optional auto-create-p))
(declare-function +workspace/display "workspaces" ())
(declare-function centaur-tabs-mode-on-p "centaur-tabs" ())
(declare-function centaur-tabs-local-mode "centaur-tabs" (&optional arg))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function evil-set-command-property "evil-common" (command &rest properties))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-snipe-local-mode "evil-snipe" (&optional arg))
(declare-function evil-snipe-override-local-mode "evil-snipe" (&optional arg))
(declare-function vi-tilde-fringe-mode "vi-tilde-fringe" (&optional arg))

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
        (forge-cp-agy-state-ack-for-cr cr)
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
        (forge-cp-agy-state-ack-for-cr cr)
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
          (forge-cp-agy-state-ack-for-cr cr)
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
  (forge-cp-inspect-at-point))

(defun forge-cp-ui-toggle-inspect-follow ()
  "Toggle follow-cursor mode for the Right-Pane Inspector."
  (interactive)
  (forge-cp-inspect-toggle-follow))

(defun forge-cp-ui-send-to-antigravity (&optional force-picker)
  "Send the Story/Issue at point to Antigravity Desktop.
When Todo Stories are marked (`*') in `*forge-control-plane*' and FORCE-PICKER
is nil, opens the parallel batch fleet dispatch transient.
With prefix arg FORCE-PICKER (`C-u A'), always open the cross-repo picker."
  (interactive "P")
  (if (and (not force-picker)
           (derived-mode-p 'forge-control-plane-mode)
           (forge-cp-ui-marked-tickets))
      (forge-cp-agy-open-batch-dispatch-menu (forge-cp-ui-marked-tickets))
    (forge-cp-agy-dispatch-at-point force-picker)))

(defun forge-cp-ui-pick-issue-for-antigravity ()
  "Pick an open issue across local repos (or create one) and send to Antigravity."
  (interactive)
  (forge-cp-agy-pick-and-dispatch))

(defun forge-cp-ui-capture-issue ()
  "Capture a new GitHub issue to Project v2 Backlog/Todo without dispatching."
  (interactive)
  (forge-cp-capture-issue))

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
      (forge-cp-agy-state-ack-for-cr cr)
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

(defun forge-cp-ui-next-section (&optional count)
  "Move forward COUNT sections at the same level (`]]')."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (forge-cp-ui-prev-section (- n))
      (let ((origin (point))
            (target nil))
        (dotimes (_ n)
          (when-let* ((next (forge-cp-ui--next-sibling-target)))
            (setq target next)
            (goto-char (oref next start))))
        (if target
            (magit-section-goto target)
          (goto-char origin)
          (message "forge-cp: no next section"))))))

(defun forge-cp-ui-prev-section (&optional count)
  "Move backward COUNT sections at the same level (`[[')."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (forge-cp-ui-next-section (- n))
      (let ((origin (point))
            (target nil))
        (dotimes (_ n)
          (when-let* ((prev (forge-cp-ui--prev-sibling-target)))
            (setq target prev)
            (goto-char (oref prev start))))
        (if target
            (magit-section-goto target)
          (goto-char origin)
          (message "forge-cp: no previous section"))))))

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
        (forge-cp-agy-state-ack-for-cr cr)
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
        (forge-cp-agy-state-ack-for-cr wt-cr)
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
  (forge-cp-doom-open-worktree-workspace))

;;;; Todo Row Marking (* / u / U)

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
                                    (forge-cp-triage-maybe-auto-transition-ticket ticket))))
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

;;;; Issue Triage Commands

(defun forge-cp-ui-set-status ()
  "Transition the Story at point between Project v2 Status columns."
  (interactive)
  (let ((ticket (forge-cp-ui--ticket-at-point)))
    (forge-cp-triage-prompt-status-for-ticket ticket)))

(defun forge-cp-ui-add-issue-to-project ()
  "Add an existing GitHub issue to Project v2 and set its initial Status.
If point is on an off-board Story, adds it directly; otherwise prompts from
open issues across local repositories (or accepts `owner/repo#N')."
  (interactive)
  (let ((tkt (and (derived-mode-p 'forge-control-plane-mode)
                  (forge-cp-ui--ticket-at-point))))
    (forge-cp-triage-add-issue-to-project tkt forge-cp-ui--cached-worktrees)))

(defun forge-cp-ui-edit-issue-body ()
  "Edit the GitHub Issue body for the Story at point in `*forge-cp-compose*'."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (forge-cp-triage-edit-body tkt)))

(defun forge-cp-ui-edit-issue-labels ()
  "Edit GitHub Issue labels for the Story at point."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (forge-cp-triage-edit-labels tkt)))

(defun forge-cp-ui-toggle-issue-state ()
  "Close or reopen the GitHub Issue for the Story at point."
  (interactive)
  (let ((tkt (forge-cp-ui--ticket-at-point)))
    (unless (and tkt (forge-cp-ticket-repo tkt) (integerp (forge-cp-ticket-number tkt)))
      (user-error "Move point to a GitHub Issue Story first"))
    (forge-cp-triage-toggle-issue-state tkt)))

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
    ("]]"  "Skip forward to next item at same level"                      forge-cp-ui-next-section)
    ("[["  "Skip backward to previous item at same level"                 forge-cp-ui-prev-section)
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
    (define-key map (kbd "]]")        #'forge-cp-ui-next-section)
    (define-key map (kbd "[[")        #'forge-cp-ui-prev-section)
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
      (kbd "]]")        #'forge-cp-ui-next-section
      (kbd "[[")        #'forge-cp-ui-prev-section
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
      (kbd "q")         #'forge-cp-ui-quit))
  (when (fboundp 'evil-set-command-property)
    (dolist (cmd '(forge-cp-ui-next-section forge-cp-ui-prev-section))
      (evil-set-command-property cmd :keep-visual t)
      (evil-set-command-property cmd :jump t))))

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

(provide 'forge-cp-commands)
;;; forge-cp-commands.el ends here
