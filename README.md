# forge-cp

A Mission Control **Git Control Plane** for Doom Emacs (`*forge-control-plane*`), built on `magit-section` and `transient`, for supervising GitHub Projects v2 stories, pull requests, local git worktrees, and coding agents across repositories.

## Features

- **Unified Story / PR / Worktree Board**: Joins GitHub Projects v2 items, open PRs, CI check status, and local git worktrees into a single foldable `magit-section` view.
- **KPI Filters & Lazy Tier-2 Details**: Filter by `attention`, `ci-fail`, `ready`, `active`, or `todo` (Backlog); unfold any CR with `TAB` to lazily inspect changed files and commits.
- **Global Contextual Issue Capture (`SPC g n` / `n`)**: Capture bugs, features, and problems from any Doom buffer (code, active region, `hl-todo` comment, Magit diff hunk, or compilation/CI log) with pre-filled `file:line`, git ref/SHA, and snippet; auto-adds to Project v2 Backlog/Todo and optionally annotates `hl-todo` comments (`TODO:` → `TODO(#N):`).
- **Right-Pane Inspector (`*forge-cp-inspect*`)**: Inspect issue/PR descriptions, interactive Markdown task checklists (`x`/`RET`), unresolved review threads with diff hunks, in-place issue triage (`s`/`e`/`L`/`X`), and post comments/reviews.
- **Worktree & Terminal Workflow**: Create managed git worktrees (`w`), jump into Magit (`m`), diff against merge-base (`d`), toggle per-worktree `ghostel` shells (`t`) or coding agents (`a`).
- **Cross-Repo Issue Picker & Antigravity Desktop Dispatch**: Pick or create GitHub issues across discovered repos (`c`) and dispatch stories to Antigravity Desktop (`A`).
- **Dedicated Doom Workspace**: Automatically opens and stays isolated in a dedicated `forge-cp` workspace (`persp-mode`).

## Requirements

- Emacs 30.1+
- `magit-section` (4.0+) and `transient` (0.7+)
- GitHub CLI (`gh`), authenticated with `repo` and `read:project` scopes (add `project` via `gh auth refresh -s project` for Project v2 board status writes)
- Optional: `ghostel` (for integrated terminal/agent splits), Antigravity Desktop + `contrib/antigravity/` scripts (for Antigravity status badges and dispatch)

## Installation (Doom Emacs)

### Standard install (`packages.el`)

Add to `$DOOMDIR/packages.el`:

```elisp
(package! forge-cp
  :recipe (:host github :repo "roaur/forge-cp"))
```

*(Optional: add `(unpin! forge-cp)` if you want `doom sync -u` to track `main` without pinning a commit SHA.)*

Then configure in `$DOOMDIR/config.el`:

```elisp
(use-package! forge-cp
  :commands (forge-control-plane forge-cp-refresh forge-cp-reload
             forge-cp-capture-issue forge-cp-capture-hl-todo)
  :init
  (map! :leader
        (:prefix "g"
         :desc "Git Control Plane" "p" #'forge-control-plane
         :desc "Capture GitHub issue" "n" #'forge-cp-capture-issue))
  :config
  (set-popup-rule! "^\\*forge-control-plane\\*$" :ignore t)
  (setq forge-cp-repo-directories '("~/git")
        forge-cp-worktree-root "~/git/worktrees"))
```

On WSL with Windows Antigravity Desktop, also set your Windows-side paths in `:config`:

```elisp
(setq forge-cp-repo-directories '("/mnt/c/Users/<you>/git" "~/git")
      forge-cp-worktree-root "/mnt/c/Users/<you>/git/worktrees"
      forge-cp-antigravity-state-dir "/mnt/c/Users/<you>/.cache/forge-cp/agy"
      forge-cp-antigravity-queue-dir "/mnt/c/Users/<you>/.cache/forge-cp/agy-queue"
      forge-cp-antigravity-projects-dir "/mnt/c/Users/<you>/.gemini/config/projects")
```

Run `doom sync` and restart Emacs.

### Updating after merging features

```bash
doom sync -u
```

### Antigravity Desktop companion scripts (optional)

Canonical copies of the Antigravity Desktop lifecycle hook and sidecar bridge live in `contrib/antigravity/`:
- `forge-cp-agy-hook.py` → `~/.gemini/config/scripts/forge-cp-agy-hook.py` (wired via `hooks.json.example`)
- `bridge.py` + `sidecar.json.example` → `~/.gemini/config/sidecars/forge-cp-bridge/`

## Development & Testing

```bash
make compile   # Byte-compile all modules
make test      # Run the ERT test suite
make clean     # Remove *.elc artifacts
```

To live-preview a feature worktree inside a running Emacs before merging, evaluate:

```elisp
(add-to-list 'load-path "/path/to/worktree")
(forge-cp-reload)
```
