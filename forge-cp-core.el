;;; forge-cp-core.el --- Core data model and ticket joiner for forge-cp -*- lexical-binding: t; -*-

;; Author: Roman
;; Keywords: git, tools, vc

;;; Commentary:
;; Pure data structures, customization variables, ticket-ID extraction helpers,
;; and the pure ticket/PR/worktree joiner for the Doom Emacs Git Control Plane.

;;; Code:

(require 'cl-lib)
(require 'iso8601)
(require 'seq)
(require 'subr-x)

;;;; Customization

(defgroup forge-cp nil
  "Git Control Plane for supervising LLM-authored changes across repos."
  :group 'tools
  :prefix "forge-cp-")

(defcustom forge-cp-repo-directories '("~/git")
  "List of parent directories containing base git clones."
  :type '(repeat directory)
  :group 'forge-cp)

(defcustom forge-cp-worktree-root "~/git/worktrees"
  "Root directory where managed worktrees are created.
Worktrees are placed under `<forge-cp-worktree-root>/<repo-name>/<branch-slug>'."
  :type 'directory
  :group 'forge-cp)

(defcustom forge-cp-github-project-number nil
  "Integer personal GitHub Project v2 number to read, or nil to auto-select.
When nil, the first open personal Project v2 board returned by GitHub is used."
  :type '(choice (const :tag "Auto-select first open personal project" nil)
                 (integer :tag "Project v2 number"))
  :group 'forge-cp)

(defcustom forge-cp-auto-add-created-issues t
  "When non-nil, automatically add issues created via `forge-cp' to Project v2."
  :type 'boolean
  :group 'forge-cp)

(defcustom forge-cp-default-new-issue-status nil
  "Preferred Project v2 Status name for newly created issues, or nil to auto-pick.
When nil, prefers \"Backlog\", \"Todo\", \"Ready\", or the first available
non-Done Status option on the active Project v2 board."
  :type '(choice (const :tag "Auto-pick (Backlog / Todo / Ready / first)" nil)
                 (string :tag "Status column name"))
  :group 'forge-cp)

(defcustom forge-cp-tracker-repo nil
  "Optional \"owner/repo\" fallback repository for `gh-N/' branch prefixes.
When non-nil, `gh-N/' and `issue-N/' branches resolve against this repository."
  :type '(choice (const :tag "None (infer from repo or active board)" nil)
                 (string :tag "Tracker repo (owner/repo)"))
  :group 'forge-cp)

(defcustom forge-cp-poll-interval 60
  "Seconds between background polls while `*forge-control-plane*' is visible."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-focus-debounce-seconds 10
  "Minimum seconds between focus-triggered background refreshes."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-gh-executable "gh"
  "Executable name or absolute path for the GitHub CLI (`gh').
If not found on `exec-path', `forge-cp-github' also checks `/snap/bin/gh'."
  :type 'string
  :group 'forge-cp)

(defcustom forge-cp-agent-commands
  '(("opencode" . "opencode")
    ("hermes"   . "hermes")
    ("claude"   . "claude")
    ("codex"    . "codex"))
  "Alist of `(LABEL . COMMAND)' coding agent CLIs offered by `a'.
COMMAND may be an executable name, absolute path, or command with arguments.
Custom commands can also be typed directly at the prompt."
  :type '(alist :key-type (string :tag "Label")
                :value-type (string :tag "Command"))
  :group 'forge-cp)

(defcustom forge-cp-agent-active-window-seconds 4
  "Seconds after recent PTY output during which an agent shows `[agent:run]'."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-antigravity-state-dir "~/.cache/forge-cp/agy"
  "Directory holding per-conversation JSON files written by Antigravity hooks.
Set to nil to disable Antigravity Desktop status badges.
On WSL with Windows Antigravity Desktop, point this at
`/mnt/c/Users/<you>/.cache/forge-cp/agy'."
  :type '(choice (const :tag "Disabled" nil)
                 (directory :tag "State directory"))
  :group 'forge-cp)

(defcustom forge-cp-antigravity-stale-seconds 7200
  "Seconds before an Antigravity Desktop status file is treated as stale."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-antigravity-running-timeout-seconds 600
  "Seconds before an un-updated `running' Antigravity state decays."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-antigravity-queue-dir "~/.cache/forge-cp/agy-queue"
  "Spool directory watched by the `forge-cp-bridge' Antigravity sidecar.
On WSL with Windows Antigravity Desktop, point this at
`/mnt/c/Users/<you>/.cache/forge-cp/agy-queue'."
  :type 'directory
  :group 'forge-cp)

(defcustom forge-cp-antigravity-projects-dir "~/.gemini/config/projects"
  "Directory containing Antigravity Desktop project JSON definitions.
On WSL with Windows Antigravity Desktop, point this at
`/mnt/c/Users/<you>/.gemini/config/projects'."
  :type 'directory
  :group 'forge-cp)

(defcustom forge-cp-antigravity-models
  '(("Neon (High)"     . "gemini-4-neon-high")
    ("Neon (Extra)"    . "gemini-4-neon-xhigh")
    ("Neon (Medium)"   . "gemini-4-neon-medium")
    ("Neon (Low)"      . "gemini-4-neon-low")
    ("Carbon (High)"   . "gemini-4-carbon-high")
    ("Carbon (Medium)" . "gemini-4-carbon-medium")
    ("Carbon (Low)"    . "gemini-4-carbon-low")
    ("Hydrogen (High)" . "gemini-4-hydrogen-high")
    ("Hydrogen (Med)"  . "gemini-4-hydrogen-medium"))
  "Alist of `(LABEL . MODEL-ID)' choices offered when dispatching to Antigravity."
  :type '(alist :key-type (string :tag "Label")
                :value-type (string :tag "Model ID"))
  :group 'forge-cp)

(defcustom forge-cp-antigravity-default-model "Neon (High)"
  "Default model label from `forge-cp-antigravity-models' for dispatch."
  :type 'string
  :group 'forge-cp)

(defcustom forge-cp-antigravity-default-mode 'plan
  "Default workflow mode for Antigravity dispatch.
One of `plan', `grill', `boost', `goal', `refine', `implement', or `context'."
  :type '(choice (const :tag "Plan first (/plan)" plan)
                 (const :tag "Interview first (/grill-me)" grill)
                 (const :tag "Deep plan & verify (/boost)" boost)
                 (const :tag "Autonomous fleet (/goal)" goal)
                 (const :tag "Refine / Spec (read-only)" refine)
                 (const :tag "Implement directly" implement)
                 (const :tag "Context only" context))
  :group 'forge-cp)

(defcustom forge-cp-antigravity-dispatch-timeout-seconds 25
  "Seconds to wait for `forge-cp-bridge' sidecar confirmation before timing out."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-stale-dim-hours 24
  "Hours since last update after which a PR or branch age badge dims."
  :type 'number
  :group 'forge-cp)

(defcustom forge-cp-stale-warn-hours 72
  "Hours since last update after which an active PR or branch highlights stale."
  :type 'number
  :group 'forge-cp)

(defcustom forge-cp-workspace-name "forge-cp"
  "Doom Emacs workspace name dedicated to `*forge-control-plane*'.
When non-nil and Doom's `:ui workspaces' (`persp-mode') is active,
`forge-control-plane' switches to (creating if needed) this workspace
before displaying `*forge-control-plane*'.  Set to nil to open in the
current workspace."
  :type '(choice (const :tag "Use current workspace" nil)
                 (string :tag "Workspace name"))
  :group 'forge-cp)

(defcustom forge-cp-worktree-workspace-initial-buffer 'dired
  "Initial buffer opened when jumping to a CR's dedicated Doom workspace (`W').
Either `dired' (worktree directory) or `magit-status'."
  :type '(choice (const :tag "Dired at worktree root" dired)
                 (const :tag "Magit status" magit-status))
  :group 'forge-cp)

(defcustom forge-cp-modeline-show-when-clear nil
  "When non-nil, show `[forge-cp ✓]' in the modeline even when attention is 0.
When nil (default), the global modeline badge is hidden when all clear."
  :type 'boolean
  :group 'forge-cp)

(defcustom forge-cp-modeline-use-global-mode-string t
  "When non-nil, `forge-cp-modeline-mode' appends to `global-mode-string'.
Both `doom-modeline' (via `misc-info') and vanilla Emacs mode-line display
`global-mode-string' automatically across all windows and workspaces."
  :type 'boolean
  :group 'forge-cp)

(defcustom forge-cp-dashboard-key "SPC g p"
  "Keybinding hint displayed next to the `forge-cp' Doom dashboard entry."
  :type 'string
  :group 'forge-cp)

(defcustom forge-cp-batch-report-display 'on-failure
  "When to open `*forge-cp-batch-report*' after a parallel fleet dispatch."
  :type '(choice (const :tag "Only when any item fails" on-failure)
                 (const :tag "Always show after batch dispatch" always)
                 (const :tag "Echo-area summary only" never))
  :group 'forge-cp)

(defcustom forge-cp-auto-transition-on-dispatch t
  "When non-nil, move `Backlog'/`Todo'/`Ready' Stories to active status on start.
Applies automatically when dispatching an Antigravity session (`A'),
launching a fresh coding-agent terminal (`a'), or creating a Story
worktree (`w') against a Story currently in \"Backlog\", \"Todo\", or
\"Ready\"."
  :type 'boolean
  :group 'forge-cp)

(defcustom forge-cp-default-grouping 'repo
  "Default top-level grouping mode for `*forge-control-plane*'.
Either `repo' (3-level Repo -> Issue -> Worktrees/PRs grouped by each
issue's home repository) or `story' (flat Story -> Worktrees/PRs).
Toggle live with `S'."
  :type '(choice (const :tag "By Repository (Repo -> Issue -> Worktrees)" repo)
                 (const :tag "By Story (Flat)" story))
  :group 'forge-cp)

(defcustom forge-cp-repo-face-alist nil
  "Optional alist mapping repository names to specific faces.
Keys may be either full \"owner/repo\" strings or short repo names
like \"forge-cp\".  Repositories not listed here receive a
deterministic color from `forge-cp-repo-0' through `forge-cp-repo-7'."
  :type '(alist :key-type (string :tag "Repository")
                :value-type (face :tag "Face"))
  :group 'forge-cp)

(defcustom forge-cp-title-max-width nil
  "Maximum display width for CR titles on collapsed board rows.
When nil, adapts automatically to the current window width so
alignment and right-side telemetry stay legible even in a split pane."
  :type '(choice (const :tag "Auto-adapt to window width" nil)
                 (integer :tag "Fixed column width"))
  :group 'forge-cp)

(defcustom forge-cp-capture-issue-types
  '("bug" "feature" "problem" "enhancement")
  "Preset issue types / labels offered during `forge-cp-capture-issue'."
  :type '(repeat string)
  :group 'forge-cp)

(defcustom forge-cp-capture-context-lines 5
  "Number of surrounding lines before and after point captured from code buffers."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-capture-log-context-lines 10
  "Number of surrounding lines captured from compilation or CI log buffers."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-capture-max-snippet-lines 80
  "Maximum number of lines included in a captured code or log snippet."
  :type 'integer
  :group 'forge-cp)

(defcustom forge-cp-capture-annotate-hl-todo 'ask
  "Whether to rewrite a captured `hl-todo' comment (`TODO:' -> `TODO(#N):').
When `ask', prompts after the issue is created.  When t, annotates
automatically.  When nil, never modifies the source buffer."
  :type '(choice (const :tag "Ask after creation" ask)
                 (const :tag "Always annotate" t)
                 (const :tag "Never annotate" nil))
  :group 'forge-cp)

(defcustom forge-cp-capture-todo-keywords
  '("TODO" "FIXME" "BUG" "HACK" "KLUDGE" "NOTE" "XXX" "OPTIMIZE" "PERF")
  "Fallback `hl-todo' keyword list used when `hl-todo-keyword-alist' is unset."
  :type '(repeat string)
  :group 'forge-cp)

;;;; Data Structures

(cl-defstruct (forge-cp-check (:constructor forge-cp-check-create))
  "A single CI check run or commit status context."
  name          ; string, e.g. "cargo-test"
  status        ; symbol: 'pass | 'fail | 'running | 'skipped
  url)          ; string or nil

(cl-defstruct (forge-cp-file-change (:constructor forge-cp-file-change-create))
  "A single changed file in a PR or local branch diff."
  path          ; string relative path
  old-path      ; string previous path on rename, or nil
  status        ; symbol: 'modified | 'added | 'deleted | 'renamed
  (additions 0) ; integer
  (deletions 0) ; integer
  patch         ; optional unified diff patch string (remote PRs)
  dirty)        ; boolean: non-nil when file has uncommitted working-tree changes

(cl-defstruct (forge-cp-commit (:constructor forge-cp-commit-create))
  "A single commit on a PR or local feature branch."
  sha           ; string full commit SHA
  short-sha     ; string abbreviated SHA
  timestamp     ; float epoch seconds or ISO-8601 string or nil
  author        ; string author name/login or nil
  subject       ; string commit headline
  url)          ; string commit URL or nil

(cl-defstruct (forge-cp-comment (:constructor forge-cp-comment-create))
  "A single issue, PR, or review thread comment."
  id            ; string GraphQL node ID or nil
  author        ; string login/name
  body          ; string Markdown body
  created-at    ; string ISO-8601 or float epoch or nil
  url)          ; string or nil

(cl-defstruct (forge-cp-review-thread (:constructor forge-cp-review-thread-create))
  "A GitHub Pull Request review thread with diff hunk context."
  id            ; string GraphQL node ID (e.g. "PRRT_...")
  path          ; string file path
  line          ; integer line number or nil
  is-resolved   ; boolean
  is-outdated   ; boolean
  diff-hunk     ; string unified diff hunk or nil
  comments)     ; list of `forge-cp-comment'

(cl-defstruct (forge-cp-worktree (:constructor forge-cp-worktree-create))
  "A local git worktree or branch-only ref."
  repo              ; string "owner/repo" (or local dir basename if no GitHub remote)
  repo-root         ; string absolute path to base clone in ~/git/<repo>
  branch            ; string, e.g. "gh-12/power-curve"
  path              ; string checked-out worktree directory path, or nil if branch-only
  dirty             ; boolean
  ahead             ; integer
  behind            ; integer
  (additions 0)     ; integer insertions vs merge-base
  (deletions 0)     ; integer deletions vs merge-base
  (changed-files 0) ; integer changed files vs merge-base
  updated-at)       ; float epoch seconds of latest commit/activity, or nil

(cl-defstruct (forge-cp-cr (:constructor forge-cp-cr-create))
  "A Change Request (GitHub PR or synthesized local `'not-opened' branch)."
  forge         ; symbol: 'github
  ticket-id     ; string "owner/repo#12" or "UNLINKED"
  repo          ; string "owner/repo"
  number        ; integer PR number, or nil when status is 'not-opened
  title         ; string (PR title, or branch name when 'not-opened)
  url           ; string or nil
  status        ; symbol: 'not-opened | 'draft | 'open | 'merged | 'closed
  branch        ; string headRefName / local branch name
  base-branch   ; string baseRefName or nil
  mergeable     ; symbol: 'mergeable | 'conflicting | 'unknown | nil
  review-state  ; string: "APPROVED" | "CHANGES_REQUESTED" | "REVIEW_REQUIRED" | nil
  ci-status     ; symbol: 'pass | 'fail | 'running | 'none
  checks        ; list of `forge-cp-check'
  worktree      ; `forge-cp-worktree' or nil
  body          ; optional PR body string used for ticket-ID resolution
  (unresolved-comments 0) ; integer count of unresolved PR review threads
  additions     ; integer PR/branch insertions or nil
  deletions     ; integer PR/branch deletions or nil
  changed-files ; integer PR/branch changed files count or nil
  updated-at)   ; string ISO-8601 or float epoch or nil

(cl-defstruct (forge-cp-ticket (:constructor forge-cp-ticket-create))
  "A Story / Issue grouping zero or more `forge-cp-cr' items."
  id                ; string "owner/repo#12" or "UNLINKED"
  short-id          ; string "repo#12" or "UNLINKED"
  repo              ; string "owner/repo" or nil
  number            ; integer or nil
  title             ; string
  url               ; string or nil
  board-status      ; string: "In Progress", "Todo", "Active", etc.
  crs               ; list of `forge-cp-cr'
  body              ; optional Issue Markdown body
  labels            ; list of label name strings
  (checklist-done 0)  ; integer completed Markdown task items
  (checklist-total 0) ; integer total Markdown task items
  node-id           ; optional Issue GraphQL node ID (e.g. "I_kwDO...")
  project-item-id   ; optional ProjectV2Item GraphQL node ID (e.g. "PVTI_...")
  state)            ; optional Issue state string ("OPEN" | "CLOSED" | nil)

;;;; Pure Helpers

(defun forge-cp-ticket-short-id-from-id (ticket-id)
  "Convert full TICKET-ID like \"owner/repo#12\" to \"repo#12\"."
  (cond
   ((or (null ticket-id) (equal ticket-id "UNLINKED"))
    "UNLINKED")
   ((string-match "\\`[^/]+/\\([^#]+#[0-9]+\\)\\'" ticket-id)
    (match-string 1 ticket-id))
   (t ticket-id)))

(defun forge-cp-parse-ticket-id (ticket-id)
  "Parse TICKET-ID \"owner/repo#12\" into (REPO . NUMBER), or nil."
  (when (and (stringp ticket-id)
             (string-match "\\`\\([^#]+\\)#\\([0-9]+\\)\\'" ticket-id))
    (cons (match-string 1 ticket-id)
          (string-to-number (match-string 2 ticket-id)))))

(defun forge-cp-parse-github-remote (remote-url)
  "Extract \"owner/repo\" from a GitHub REMOTE-URL, or return nil.
Supports SSH (`git@github.com:owner/repo.git',
`ssh://git@github.com/owner/repo.git') and HTTPS
(`https://github.com/owner/repo(.git)')."
  (when (stringp remote-url)
    (let ((url (string-trim remote-url)))
      (when (or (string-match
                 "\\`git@github\\.com:\\([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\)/*\\'"
                 url)
                (string-match
                 "\\`ssh://git@github\\.com\\(?::[0-9]+\\)?/\\([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\)/*\\'"
                 url)
                (string-match
                 "\\`https?://\\(?:[^@/]+@\\)?github\\.com/\\([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\)/*\\'"
                 url))
        (let ((slug (match-string 1 url)))
          (setq slug (replace-regexp-in-string "/+\\'" "" slug))
          (setq slug (replace-regexp-in-string "\\.git\\'" "" slug))
          (setq slug (replace-regexp-in-string "/+\\'" "" slug))
          (when (string-match-p "\\`[^/]+/[^/]+\\'" slug)
            slug))))))

(defun forge-cp-extract-body-ticket-id (body default-repo)
  "Extract \"owner/repo#N\" from PR BODY text using DEFAULT-REPO if needed.
Matches Refs/Closes/Fixes/Resolves followed by optional owner/repo and #N."
  (when (and (stringp body) (not (string-empty-p body)))
    (let ((case-fold-search t))
      (when (string-match
             "\\<\\(?:Refs\\|Closes\\|Fixes\\|Resolves\\)[[:space:]]+\\(?:\\([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\)\\)?#\\([0-9]+\\)\\>"
             body)
        (let ((repo (or (match-string 1 body) default-repo))
              (num (match-string 2 body)))
          (when (and repo (not (string-empty-p repo)) num)
            (format "%s#%s" repo num)))))))

(defun forge-cp-extract-branch-ticket-id (branch repo-full-name active-tickets)
  "Infer ticket ID \"owner/repo#N\" from BRANCH and REPO-FULL-NAME.
Uses ACTIVE-TICKETS for cross-repo owner lookup (Pattern 1) or fallback
disambiguation when REPO-FULL-NAME is nil (Pattern 2).
Pattern 1 (cross-repo): `^<repo-short>-<N>/' where prefix is not `gh'/`issue'.
Pattern 2 (same-repo):  `^(gh|issue)-<N>/'."
  (when (and (stringp branch) (not (string-empty-p branch)))
    (let ((case-fold-search t))
      (cond
       ;; Pattern 2: gh-N/... or issue-N/...
       ((string-match "\\`\\(?:gh\\|issue\\)-\\([0-9]+\\)/" branch)
        (let* ((num (string-to-number (match-string 1 branch)))
               (same-repo-id (when (and repo-full-name
                                        (not (string-empty-p repo-full-name)))
                               (format "%s#%d" repo-full-name num))))
          (cond
           ((and forge-cp-tracker-repo
                 (not (string-empty-p forge-cp-tracker-repo)))
            (format "%s#%d" forge-cp-tracker-repo num))
           (same-repo-id
            same-repo-id)
           (t
            (let ((matching (cl-remove-if-not
                             (lambda (tkt)
                               (eql (forge-cp-ticket-number tkt) num))
                             active-tickets)))
              (when (= (length matching) 1)
                (forge-cp-ticket-id (car matching))))))))
       ;; Pattern 1: <prefix>-<N>/... where prefix is not gh/issue
       ((string-match "\\`\\([A-Za-z0-9_.-]+\\)-\\([0-9]+\\)/" branch)
        (let* ((prefix (match-string 1 branch))
               (num (string-to-number (match-string 2 branch)))
               (prefix-down (downcase prefix)))
          (unless (member prefix-down '("gh" "issue"))
            (let* ((matched-ticket
                    (or (cl-find-if
                         (lambda (tkt)
                           (and (forge-cp-ticket-repo tkt)
                                (string= (file-name-nondirectory
                                          (forge-cp-ticket-repo tkt))
                                         prefix)))
                         active-tickets)
                        (cl-find-if
                         (lambda (tkt)
                           (and (forge-cp-ticket-repo tkt)
                                (string= (downcase
                                          (file-name-nondirectory
                                           (forge-cp-ticket-repo tkt)))
                                         prefix-down)))
                         active-tickets)))
                   (owner (when (and repo-full-name
                                     (string-match "\\`\\([^/]+\\)/" repo-full-name))
                            (match-string 1 repo-full-name))))
              (cond
               (matched-ticket
                (format "%s#%d" (forge-cp-ticket-repo matched-ticket) num))
               (owner
                (format "%s/%s#%d" owner prefix num))
               (t
                (format "%s#%d" prefix num)))))))
       (t nil)))))

(defun forge-cp-worktree-slug (branch)
  "Sanitize BRANCH into a safe filesystem/buffer slug."
  (let* ((raw (or branch "branch"))
         (clean (replace-regexp-in-string "[^A-Za-z0-9_.-]+" "-" raw))
         (collapsed (replace-regexp-in-string "-+" "-" clean))
         (trimmed (replace-regexp-in-string "\\`-\\|-\\'" "" collapsed)))
    (if (string-empty-p trimmed) "branch" trimmed)))

(defun forge-cp-format-branch-for-ticket (ticket target-repo slug)
  "Format a branch name for TICKET in TARGET-REPO using SLUG.
Uses `gh-<N>/<slug>' when TARGET-REPO matches TICKET's repo (or
`forge-cp-tracker-repo'), otherwise `<ticket-repo-short>-<N>/<slug>'."
  (let* ((ticket-repo (forge-cp-ticket-repo ticket))
         (number (forge-cp-ticket-number ticket))
         (clean-slug (forge-cp-worktree-slug slug)))
    (cond
     ((null number) clean-slug)
     ((or (null ticket-repo)
          (equal ticket-repo target-repo)
          (and forge-cp-tracker-repo
               (equal forge-cp-tracker-repo ticket-repo)))
      (format "gh-%d/%s" number clean-slug))
     (t
      (format "%s-%d/%s"
              (file-name-nondirectory ticket-repo)
              number
              clean-slug)))))

(defun forge-cp-parse-markdown-checklist (body)
  "Count Markdown task list items in BODY outside fenced code blocks.
Returns `(DONE . TOTAL)' integer pair."
  (let ((done 0)
        (total 0)
        (in-fence nil))
    (when (and (stringp body) (not (string-empty-p body)))
      (dolist (raw-line (split-string body "\n"))
        (let ((line (string-trim-right raw-line "\r")))
          (cond
           ((string-match-p "\\`[[:space:]]*\\(?:```\\|~~~\\)" line)
            (setq in-fence (not in-fence)))
           ((and (not in-fence)
                 (string-match "\\`[[:space:]]*[-*+][[:space:]]+\\[\\([ xX]\\)\\]\\(?:[[:space:]]\\|\\'\\)"
                               line))
            (setq total (1+ total))
            (unless (string= (match-string 1 line) " ")
              (setq done (1+ done))))))))
    (cons done total)))

(defun forge-cp-toggle-markdown-checklist-item (body task-index)
  "Toggle the 0-based TASK-INDEX Markdown task item in BODY outside fences.
Preserves line endings, indentation, and bullet characters (`-', `*', `+').
Returns `(NEW-BODY . NEW-CHECKED-P)', or nil if TASK-INDEX is out of range."
  (when (and (stringp body)
             (integerp task-index)
             (>= task-index 0))
    (let ((lines (split-string body "\n"))
          (in-fence nil)
          (idx 0)
          (toggled nil)
          (new-checked nil)
          (out nil))
      (dolist (raw-line lines)
        (let* ((has-cr (string-suffix-p "\r" raw-line))
               (line (if has-cr (substring raw-line 0 -1) raw-line)))
          (cond
           ((string-match-p "\\`[[:space:]]*\\(?:```\\|~~~\\)" line)
            (setq in-fence (not in-fence))
            (push raw-line out))
           ((and (not in-fence)
                 (string-match
                  "\\`\\([[:space:]]*[-*+][[:space:]]+\\[\\)\\([ xX]\\)\\(\\]\\(?:[[:space:]]\\|\\'\\).*\\)\\'"
                  line))
            (if (= idx task-index)
                (let* ((prefix (match-string 1 line))
                       (mark (match-string 2 line))
                       (suffix (match-string 3 line))
                       (now-checked (string= mark " "))
                       (new-mark (if now-checked "x" " "))
                       (rebuilt (concat prefix new-mark suffix (if has-cr "\r" ""))))
                  (setq toggled t
                        new-checked now-checked)
                  (push rebuilt out))
              (push raw-line out))
            (setq idx (1+ idx)))
           (t
            (push raw-line out)))))
      (when toggled
        (cons (mapconcat #'identity (nreverse out) "\n")
              new-checked)))))

(defun forge-cp-parse-timestamp (ts)
  "Normalize TS (number epoch or ISO-8601 string) to float epoch seconds, or nil."
  (cond
   ((and (numberp ts) (> ts 0))
    (float ts))
   ((and (stringp ts) (not (string-empty-p ts)))
    (condition-case nil
        (let ((decoded (iso8601-parse (string-trim ts))))
          (float-time (encode-time decoded)))
      (error
       (condition-case nil
           (float-time (date-to-time (string-trim ts)))
         (error nil)))))
   (t nil)))

(defun forge-cp-format-relative-age (ts &optional now)
  "Format TS as a compact relative age string (`now', `6m', `2h', `4d', `3w').
Optional NOW overrides `(float-time)' for deterministic tests."
  (when-let* ((epoch (forge-cp-parse-timestamp ts)))
    (let* ((cur (or now (float-time)))
           (delta (max 0.0 (- cur epoch))))
      (cond
       ((< delta 60) "now")
       ((< delta 3600) (format "%dm" (floor (/ delta 60.0))))
       ((< delta 86400) (format "%dh" (floor (/ delta 3600.0))))
       ((< delta (* 30 86400)) (format "%dd" (floor (/ delta 86400.0))))
       ((< delta (* 365 86400)) (format "%dw" (floor (/ delta (* 7.0 86400.0)))))
       (t (format "%dy" (floor (/ delta (* 365.0 86400.0)))))))))

(defun forge-cp-cr-effective-diffstat (cr)
  "Return effective diffstat plist for CR, or nil.
Plist keys are `:additions', `:deletions', and `:changed-files'.
Prefers live local worktree stats when CR is `not-opened', dirty, or lacks PR
stats."
  (when cr
    (let* ((wt (forge-cp-cr-worktree cr))
           (wt-path (and wt (forge-cp-worktree-path wt)))
           (wt-add (and wt (or (forge-cp-worktree-additions wt) 0)))
           (wt-del (and wt (or (forge-cp-worktree-deletions wt) 0)))
           (wt-files (and wt (or (forge-cp-worktree-changed-files wt) 0)))
           (wt-has-stats (and wt-path (> (+ wt-add wt-del wt-files) 0)))
           (pr-has-stats (or (integerp (forge-cp-cr-additions cr))
                             (integerp (forge-cp-cr-deletions cr))
                             (integerp (forge-cp-cr-changed-files cr)))))
      (cond
       ((and wt-path
             (or (eq (forge-cp-cr-status cr) 'not-opened)
                 (and (forge-cp-worktree-dirty wt) wt-has-stats)
                 (and (not pr-has-stats) wt-has-stats)))
        (when (or wt-has-stats (eq (forge-cp-cr-status cr) 'not-opened))
          (list :additions wt-add
                :deletions wt-del
                :changed-files wt-files)))
       (pr-has-stats
        (list :additions (or (forge-cp-cr-additions cr) 0)
              :deletions (or (forge-cp-cr-deletions cr) 0)
              :changed-files (or (forge-cp-cr-changed-files cr) 0)))
       (wt-has-stats
        (list :additions wt-add
              :deletions wt-del
              :changed-files wt-files))
       (t nil)))))

(defun forge-cp-cr-effective-updated-at (cr)
  "Return latest float epoch timestamp for CR across PR and local worktree, or nil."
  (when cr
    (let* ((pr-ts (forge-cp-parse-timestamp (forge-cp-cr-updated-at cr)))
           (wt (forge-cp-cr-worktree cr))
           (wt-ts (and wt (forge-cp-parse-timestamp (forge-cp-worktree-updated-at wt)))))
      (cond
       ((and pr-ts wt-ts) (max pr-ts wt-ts))
       (pr-ts pr-ts)
       (wt-ts wt-ts)
       (t nil)))))

(defun forge-cp-cr-stage (cr)
  "Classify CR into lifecycle pipeline stage symbol:
`'local', `'draft', `'open', `'review', `'merged', or `'closed'."
  (pcase (forge-cp-cr-status cr)
    ('not-opened 'local)
    ('draft 'draft)
    ('merged 'merged)
    ('closed 'closed)
    ('open
     (if (and (stringp (forge-cp-cr-review-state cr))
              (not (string-empty-p (forge-cp-cr-review-state cr))))
         'review
       'open))
    (_ 'open)))

(defun forge-cp-ticket-rollup (ticket)
  "Compute Story-level lifecycle and diffstat rollup plist for TICKET."
  (let ((local 0)
        (draft 0)
        (open 0)
        (review 0)
        (merged 0)
        (closed 0)
        (additions 0)
        (deletions 0)
        (ci-fail 0))
    (dolist (cr (forge-cp-ticket-crs ticket))
      (pcase (forge-cp-cr-stage cr)
        ('local  (setq local (1+ local)))
        ('draft  (setq draft (1+ draft)))
        ('open   (setq open (1+ open)))
        ('review (setq review (1+ review)))
        ('merged (setq merged (1+ merged)))
        ('closed (setq closed (1+ closed))))
      (when (eq (forge-cp-cr-ci-status cr) 'fail)
        (setq ci-fail (1+ ci-fail)))
      (unless (eq (forge-cp-cr-status cr) 'closed)
        (when-let* ((ds (forge-cp-cr-effective-diffstat cr)))
          (setq additions (+ additions (or (plist-get ds :additions) 0))
                deletions (+ deletions (or (plist-get ds :deletions) 0))))))
    (let* ((active-total (+ local draft open review merged))
           (denom (if (> active-total 0) active-total (+ active-total closed))))
      (list :local local
            :draft draft
            :open open
            :review review
            :merged merged
            :closed closed
            :total denom
            :additions additions
            :deletions deletions
            :ci-fail ci-fail))))

;;;; Pure Joiner

(defun forge-cp--normalize-board-status (status)
  "Return normalized lowercase board STATUS string."
  (downcase (string-trim (or status ""))))

(defun forge-cp-ticket-todo-p (ticket)
  "Return non-nil if TICKET is in a Todo / Backlog Project v2 column."
  (and ticket
       (member (forge-cp--normalize-board-status
                (forge-cp-ticket-board-status ticket))
               '("todo" "backlog"))
       t))

(defun forge-cp--cr-status-rank (status)
  "Return sort priority rank for CR STATUS."
  (pcase status
    ('open 0)
    ('draft 1)
    ('not-opened 2)
    ('merged 3)
    ('closed 4)
    (_ 5)))

(defun forge-cp--cr-active-p (cr)
  "Return non-nil if CR is actively open or draft."
  (memq (forge-cp-cr-status cr) '(open draft)))

(defun forge-cp-release-please-branch-p (branch)
  "Return non-nil when BRANCH is an automated `release-please' PR branch."
  (and (stringp branch)
       (let ((case-fold-search t))
         (string-match-p "\\`release-please\\(?:--\\|/\\)" branch))))

(defun forge-cp-cr-automated-release-p (cr)
  "Return non-nil when CR represents an automated release PR."
  (and cr (forge-cp-release-please-branch-p (forge-cp-cr-branch cr))))

(defun forge-cp--ticket-done-or-closed-p (tid board-status-map metadata-map)
  "Return non-nil when TID is marked Done on board or CLOSED in metadata."
  (or (string= (or (gethash tid board-status-map) "") "done")
      (when-let* ((known (gethash tid metadata-map))
                  (st (forge-cp-ticket-state known)))
        (string= (upcase st) "CLOSED"))))

(defun forge-cp--merge-cr-records (existing incoming)
  "Merge INCOMING `forge-cp-cr' into a copy of EXISTING, preserving richer fields."
  (let ((merged (copy-forge-cp-cr existing)))
    (when (and (or (null (forge-cp-cr-ticket-id merged))
                   (equal (forge-cp-cr-ticket-id merged) "UNLINKED"))
               (forge-cp-cr-ticket-id incoming)
               (not (equal (forge-cp-cr-ticket-id incoming) "UNLINKED")))
      (setf (forge-cp-cr-ticket-id merged) (forge-cp-cr-ticket-id incoming)))
    (when (and (null (forge-cp-cr-body merged)) (forge-cp-cr-body incoming))
      (setf (forge-cp-cr-body merged) (forge-cp-cr-body incoming)))
    (when (and (null (forge-cp-cr-url merged)) (forge-cp-cr-url incoming))
      (setf (forge-cp-cr-url merged) (forge-cp-cr-url incoming)))
    (when (and (null (forge-cp-cr-base-branch merged)) (forge-cp-cr-base-branch incoming))
      (setf (forge-cp-cr-base-branch merged) (forge-cp-cr-base-branch incoming)))
    (when (and (null (forge-cp-cr-checks merged)) (forge-cp-cr-checks incoming))
      (setf (forge-cp-cr-checks merged) (forge-cp-cr-checks incoming)))
    (when (and (eq (forge-cp-cr-ci-status merged) 'none)
               (forge-cp-cr-ci-status incoming)
               (not (eq (forge-cp-cr-ci-status incoming) 'none)))
      (setf (forge-cp-cr-ci-status merged) (forge-cp-cr-ci-status incoming)))
    (when (and (null (forge-cp-cr-mergeable merged)) (forge-cp-cr-mergeable incoming))
      (setf (forge-cp-cr-mergeable merged) (forge-cp-cr-mergeable incoming)))
    (when (and (null (forge-cp-cr-review-state merged)) (forge-cp-cr-review-state incoming))
      (setf (forge-cp-cr-review-state merged) (forge-cp-cr-review-state incoming)))
    (when (and (null (forge-cp-cr-worktree merged)) (forge-cp-cr-worktree incoming))
      (setf (forge-cp-cr-worktree merged) (forge-cp-cr-worktree incoming)))
    (when (and (null (forge-cp-cr-additions merged)) (forge-cp-cr-additions incoming))
      (setf (forge-cp-cr-additions merged) (forge-cp-cr-additions incoming)))
    (when (and (null (forge-cp-cr-deletions merged)) (forge-cp-cr-deletions incoming))
      (setf (forge-cp-cr-deletions merged) (forge-cp-cr-deletions incoming)))
    (when (and (null (forge-cp-cr-changed-files merged)) (forge-cp-cr-changed-files incoming))
      (setf (forge-cp-cr-changed-files merged) (forge-cp-cr-changed-files incoming)))
    (when (and (null (forge-cp-cr-updated-at merged)) (forge-cp-cr-updated-at incoming))
      (setf (forge-cp-cr-updated-at merged) (forge-cp-cr-updated-at incoming)))
    (setf (forge-cp-cr-unresolved-comments merged)
          (max (or (forge-cp-cr-unresolved-comments merged) 0)
               (or (forge-cp-cr-unresolved-comments incoming) 0)))
    merged))

(defun forge-cp--make-placeholder-ticket (ticket-id metadata-map)
  "Create an Active `forge-cp-ticket' for TICKET-ID using METADATA-MAP."
  (let* ((known (gethash ticket-id metadata-map))
         (parsed (forge-cp-parse-ticket-id ticket-id))
         (repo (or (and known (forge-cp-ticket-repo known))
                   (car parsed)))
         (num (or (and known (forge-cp-ticket-number known))
                  (cdr parsed)))
         (short-id (or (and known (forge-cp-ticket-short-id known))
                       (forge-cp-ticket-short-id-from-id ticket-id)))
         (title (or (and known (forge-cp-ticket-title known))
                    short-id))
         (url (or (and known (forge-cp-ticket-url known))
                  (when (and repo num (string-match-p "/" repo))
                    (format "https://github.com/%s/issues/%d" repo num))))
         (body (and known (forge-cp-ticket-body known)))
         (labels (and known (forge-cp-ticket-labels known)))
         (chk-done (or (and known (forge-cp-ticket-checklist-done known)) 0))
         (chk-total (or (and known (forge-cp-ticket-checklist-total known)) 0))
         (node-id (and known (forge-cp-ticket-node-id known)))
         (project-item-id (and known (forge-cp-ticket-project-item-id known)))
         (state (and known (forge-cp-ticket-state known))))
    (forge-cp-ticket-create
     :id ticket-id
     :short-id short-id
     :repo repo
     :number num
     :title title
     :url url
     :board-status "Active"
     :crs nil
     :body body
     :labels labels
     :checklist-done chk-done
     :checklist-total chk-total
     :node-id node-id
     :project-item-id project-item-id
     :state state)))

(defun forge-cp--sort-crs (crs)
  "Sort CRS by status (`open -> draft -> not-opened -> merged -> closed')."
  (sort (copy-sequence crs)
        (lambda (a b)
          (let ((ra (forge-cp--cr-status-rank (forge-cp-cr-status a)))
                (rb (forge-cp--cr-status-rank (forge-cp-cr-status b))))
            (if (/= ra rb)
                (< ra rb)
              (let ((na (forge-cp-cr-number a))
                    (nb (forge-cp-cr-number b)))
                (cond
                 ((and na nb (/= na nb)) (> na nb))
                 ((not (equal (forge-cp-cr-repo a) (forge-cp-cr-repo b)))
                  (string< (or (forge-cp-cr-repo a) "")
                           (or (forge-cp-cr-repo b) "")))
                 (t
                  (string< (or (forge-cp-cr-branch a) "")
                           (or (forge-cp-cr-branch b) ""))))))))))

(defun forge-cp-build-tickets (board-tickets pr-records worktrees include-todo-p
                                             &optional extra-metadata)
  "Join BOARD-TICKETS, PR-RECORDS, and WORKTREES into ordered tickets.
When INCLUDE-TODO-P is non-nil, include \"Todo\" and \"Backlog\" board stories
\(always excluding \"Done\").  Optional EXTRA-METADATA is a list of
`forge-cp-ticket' structs used solely to enrich titles/URLs of auto-surfaced
off-board tickets without adding them to the board.  Auto-surfaces active
off-board, \"Todo\", and \"Backlog\" tickets referenced by open/draft PRs or
local issue-prefixed branches/worktrees without resurrecting done/closed tickets
solely for merged/closed PRs."
  (let* ((metadata-map (make-hash-table :test 'equal))
         (board-status-map (make-hash-table :test 'equal))
         (ticket-map (make-hash-table :test 'equal))
         (non-done-board-tickets nil)
         (board-active-order nil)
         (board-todo-order nil)
         (surfaced-order nil)
         (unlinked-crs nil)
         (deferred-prs (make-hash-table :test 'equal))
         (pr-dedup (make-hash-table :test 'equal))
         (pr-order nil)
         (pr-by-repo-branch (make-hash-table :test 'equal)))

    ;; 0. Seed metadata-map with optional off-board metadata (does not add to board).
    (dolist (tkt extra-metadata)
      (when-let* ((tid (forge-cp-ticket-id tkt)))
        (puthash tid tkt metadata-map)))

    ;; 1. Index metadata for all board tickets and filter visible board tickets.
    (dolist (tkt board-tickets)
      (let* ((tid (forge-cp-ticket-id tkt))
             (norm-status (forge-cp--normalize-board-status
                           (forge-cp-ticket-board-status tkt))))
        (when tid
          (puthash tid tkt metadata-map)
          (puthash tid norm-status board-status-map)
          (unless (string= norm-status "done")
            (push tkt non-done-board-tickets))
          (cond
           ((string= norm-status "done")
            nil)
           ((forge-cp-ticket-todo-p tkt)
            (when include-todo-p
              (let ((copy (copy-forge-cp-ticket tkt)))
                (setf (forge-cp-ticket-crs copy) nil)
                (puthash tid copy ticket-map)
                (push tid board-todo-order))))
           (t
            (let ((copy (copy-forge-cp-ticket tkt)))
              (setf (forge-cp-ticket-crs copy) nil)
              (puthash tid copy ticket-map)
              (push tid board-active-order)))))))
    (setq board-active-order (nreverse board-active-order))
    (setq board-todo-order (nreverse board-todo-order))
    (setq non-done-board-tickets (nreverse non-done-board-tickets))

    ;; Known non-Done tickets list used for branch disambiguation (includes
    ;; Todo/Backlog board items even when `include-todo-p' is nil).
    (let ((active-tickets (copy-sequence non-done-board-tickets)))

      (cl-flet ((surface-ticket (tid)
                  (let ((tkt (forge-cp--make-placeholder-ticket tid metadata-map))
                        (prior (nreverse (gethash tid deferred-prs))))
                    (remhash tid deferred-prs)
                    (when prior
                      (setf (forge-cp-ticket-crs tkt) prior))
                    (puthash tid tkt ticket-map)
                    (push tid surfaced-order)
                    (push tkt active-tickets)
                    tkt)))

        ;; 2. Deduplicate PR records by (repo . number).
        (dolist (pr pr-records)
          (let* ((key (cons (forge-cp-cr-repo pr) (forge-cp-cr-number pr)))
                 (existing (gethash key pr-dedup)))
            (if existing
                (puthash key (forge-cp--merge-cr-records existing pr) pr-dedup)
              (puthash key (copy-forge-cp-cr pr) pr-dedup)
              (push key pr-order))))
        (setq pr-order (nreverse pr-order))

        ;; 3. Resolve ticket-id for each deduplicated PR and index by (repo . branch).
        (let ((resolved-prs nil))
          (dolist (key pr-order)
            (let* ((pr (gethash key pr-dedup))
                   (explicit-id (forge-cp-cr-ticket-id pr))
                   (resolved-id
                    (cond
                     ((forge-cp-cr-automated-release-p pr)
                      "UNLINKED")
                     ((and explicit-id
                           (not (string-empty-p explicit-id))
                           (not (equal explicit-id "UNLINKED")))
                      explicit-id)
                     ((forge-cp-extract-body-ticket-id
                       (forge-cp-cr-body pr) (forge-cp-cr-repo pr)))
                     ((forge-cp-extract-branch-ticket-id
                       (forge-cp-cr-branch pr) (forge-cp-cr-repo pr) active-tickets))
                     (t "UNLINKED"))))
              (setf (forge-cp-cr-ticket-id pr) resolved-id)
              (push pr resolved-prs)
              (when (and (forge-cp-cr-repo pr) (forge-cp-cr-branch pr))
                (let* ((rb-key (cons (forge-cp-cr-repo pr) (forge-cp-cr-branch pr)))
                       (cur (gethash rb-key pr-by-repo-branch)))
                  ;; Prefer lower status rank (open/draft over merged/closed) for worktree attach.
                  (when (or (null cur)
                            (< (forge-cp--cr-status-rank (forge-cp-cr-status pr))
                               (forge-cp--cr-status-rank (forge-cp-cr-status cur))))
                    (puthash rb-key pr pr-by-repo-branch))))))
          (setq resolved-prs (nreverse resolved-prs))

          ;; 4. Attach PRs to tickets (or UNLINKED).
          (dolist (pr resolved-prs)
            (let ((tid (forge-cp-cr-ticket-id pr)))
              (cond
               ((equal tid "UNLINKED")
                (when (forge-cp--cr-active-p pr)
                  (push pr unlinked-crs)))
               ((gethash tid ticket-map)
                (let ((tkt (gethash tid ticket-map)))
                  (setf (forge-cp-ticket-crs tkt)
                        (append (forge-cp-ticket-crs tkt) (list pr)))))
               ((and (forge-cp--cr-active-p pr)
                     (not (forge-cp--ticket-done-or-closed-p tid board-status-map metadata-map)))
                (let ((tkt (surface-ticket tid)))
                  (setf (forge-cp-ticket-crs tkt)
                        (append (forge-cp-ticket-crs tkt) (list pr)))))
               ((not (forge-cp--ticket-done-or-closed-p tid board-status-map metadata-map))
                (puthash tid (cons pr (gethash tid deferred-prs)) deferred-prs)))))

          ;; 5. Join local worktrees/branches by (repo . branch).
          ;; Deduplicate worktrees preferring checked-out paths over branch-only refs.
          (let ((wt-by-rb (make-hash-table :test 'equal))
                (wt-order nil))
            (dolist (wt worktrees)
              (let* ((rb (cons (forge-cp-worktree-repo wt)
                               (forge-cp-worktree-branch wt)))
                     (existing (gethash rb wt-by-rb)))
                (cond
                 ((null existing)
                  (puthash rb wt wt-by-rb)
                  (push rb wt-order))
                 ((and (null (forge-cp-worktree-path existing))
                       (forge-cp-worktree-path wt))
                  (puthash rb wt wt-by-rb)))))
            (dolist (rb (nreverse wt-order))
              (let* ((wt (gethash rb wt-by-rb))
                     (matched-pr (gethash rb pr-by-repo-branch)))
                (if matched-pr
                    ;; Attach worktree to matching PR (even if merged/closed) — never duplicate.
                    (progn
                      (setf (forge-cp-cr-worktree matched-pr) wt)
                      (let ((tid (forge-cp-cr-ticket-id matched-pr)))
                        (when (and (forge-cp-worktree-path wt)
                                   tid
                                   (not (equal tid "UNLINKED"))
                                   (not (gethash tid ticket-map))
                                   (not (forge-cp--ticket-done-or-closed-p
                                         tid board-status-map metadata-map)))
                          (surface-ticket tid))))
                  ;; No PR exists for (repo . branch): synthesize 'not-opened CR if issue-prefixed.
                  (let ((tid (forge-cp-extract-branch-ticket-id
                              (forge-cp-worktree-branch wt)
                              (forge-cp-worktree-repo wt)
                              active-tickets)))
                    (when (and tid
                               (or (gethash tid ticket-map)
                                   (not (forge-cp--ticket-done-or-closed-p
                                         tid board-status-map metadata-map))))
                      (let ((tkt (or (gethash tid ticket-map)
                                     (surface-ticket tid)))
                            (synth-cr
                             (forge-cp-cr-create
                              :forge 'github
                              :ticket-id tid
                              :repo (forge-cp-worktree-repo wt)
                              :number nil
                              :title (forge-cp-worktree-branch wt)
                              :url nil
                              :status 'not-opened
                              :branch (forge-cp-worktree-branch wt)
                              :mergeable nil
                              :review-state nil
                              :ci-status 'none
                              :checks nil
                              :worktree wt
                              :additions (forge-cp-worktree-additions wt)
                              :deletions (forge-cp-worktree-deletions wt)
                              :changed-files (forge-cp-worktree-changed-files wt)
                              :updated-at (forge-cp-worktree-updated-at wt))))
                        (setf (forge-cp-ticket-crs tkt)
                              (append (forge-cp-ticket-crs tkt) (list synth-cr)))))))))))

        ;; 6. Assemble final ordered ticket list with sorted CRs.
        (let* ((ordered-ids (append board-active-order
                                    (nreverse surfaced-order)
                                    board-todo-order))
               (result (mapcar
                        (lambda (tid)
                          (let ((tkt (gethash tid ticket-map)))
                            (setf (forge-cp-ticket-crs tkt)
                                  (forge-cp--sort-crs (forge-cp-ticket-crs tkt)))
                            tkt))
                        ordered-ids)))
          (when unlinked-crs
            (setq result
                  (append result
                          (list (forge-cp-ticket-create
                                 :id "UNLINKED"
                                 :short-id "UNLINKED"
                                 :repo nil
                                 :number nil
                                 :title "Unlinked Pull Requests"
                                 :url nil
                                 :board-status "Unlinked"
                                 :crs (forge-cp--sort-crs (nreverse unlinked-crs)))))))
          result)))))

(provide 'forge-cp-core)
;;; forge-cp-core.el ends here
