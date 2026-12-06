# forge-cp

A Mission Control **Git Control Plane** for Doom Emacs (`*forge-control-plane*`), built on `magit-section` and `transient`, for supervising GitHub Projects v2 stories, pull requests, local git worktrees, and coding agents across repositories.

## Features

- **Repo-First Unified Board (`Repo → Issue → Worktrees`)**: Joins GitHub Projects v2 items, open PRs, CI check status, and local git worktrees into a foldable `magit-section` view (toggle between `Repo` and `Story` grouping with `S`, filter by repo with `R`).
- **KPI Filters & Lazy Tier-2 Details**: Composable filtering by `attention`, `ci-fail`, `ready`, `active`, `todo`, and repository via the `/` Transient filter menu, 1-press board shortcuts (`1`–`5`, `R`, `0`/`\`), or clickable header pills (zero-count clutter stays hidden); unfold any CR with `TAB` to lazily inspect changed files and commits.
- **Global Contextual Issue Capture (`SPC g n` / `n`)**: Capture bugs, features, and problems from any Doom buffer (code, active region, `hl-todo` comment, Magit diff hunk, or compilation/CI log) with pre-filled `file:line`, git branch/SHA, and snippet; auto-adds to Project v2 (`Backlog`/`Todo`) without forcing dispatch and optionally annotates `hl-todo` comments (`TODO:` → `TODO(#N):`).
- **Right-Pane Inspector (`*forge-cp-inspect*`) & Follow-Mode (`I`)**: Inspect issue/PR descriptions, toggle Markdown task checklists (`RET` / `x`), review unresolved PR threads with diff hunks, jump to `file:line`, and post comments/reviews (`c`/`r`/`R`).
- **In-Place Project v2 Triage**: Transition Story status (`s`), add off-board issues to Project v2 (`P`), edit issue body (`e`) or labels (`L`), and close/reopen issues (`X`).
- **Worktree & Terminal Workflow**: Create managed git worktrees (`w`), jump into Magit (`m`), diff against merge-base (`d`), view GitHub Actions logs (`l`), or toggle per-worktree `ghostel` shells (`t`) and coding agents (`a`).
- **Cross-Repo Issue Picker (`vertico` / `marginalia` / `embark`) & Antigravity Dispatch**: Pick or create GitHub issues across discovered repos (`c`) with rich Marginalia annotations (repo, board status, labels, `[wt]` badge) and an Embark action map (`Inspect`, `Refine`, `Dispatch`, `Move Status`, `Browse`, `Copy #N`).
- **Batch / Parallel Fleet Kickoff (`*` / `u` / `U` + `A`)**: Magit/Dired-style marking on `Todo` Story rows to fan out parallel **Refine/Spec** passes or parallel isolated worktrees with `/goal` or `/boost`.
- **Doom Emacs Ergonomics**: Event-driven global modeline attention radar (`forge-cp-modeline-mode` / `doom-modeline` segment), optional Doom dashboard button & status widget (`forge-cp-dashboard-setup`), per-Story `persp-mode` workspace jump (`W`), and Evil navigation (`K`, `gd`, `gj`/`gk`, `]]`/`[[`, `]!`/`[!`).
- **Dedicated Doom Workspace**: Automatically opens and stays isolated in a dedicated `forge-cp` workspace (`persp-mode`).

---

## Documentation

- [Ticket Workflow](docs/ticket-workflow.md) — ticket lifecycle from capture to landing, Definition of Ready / Done, and the brief rules every dispatched agent inherits.
- [Agent Targets](docs/agent-targets.md) — the backend contract for registering dispatch targets (`forge-cp-agent-target`), mode intents, status/badge/ack rules, and an "adding a target" checklist.
- [ADR 0001: Multi-target agent dispatch](docs/decisions/0001-agent-target-abstraction.md) — accepted decisions and the M0–M6 milestones for Antigravity + OpenCode dispatch.
- [AGENTS.md](AGENTS.md) — contributor/agent codebase index: module map, routing table, callback wiring, invariants, and build/test commands.

---

## Architecture & Operational Diagrams

### Module Dependency Graph

```mermaid
flowchart LR
  Core["forge-cp-core.el<br/>(structs, joiner, helpers)"]
  Git["forge-cp-git.el<br/>(async git & worktree ops)"]
  GH["forge-cp-github.el<br/>(GraphQL & gh CLI adapter)"]
  Pane["forge-cp-pane.el<br/>(right split & ghostel integration)"]
  Compose["forge-cp-compose.el<br/>(*forge-cp-compose* Markdown mode)"]
  AgyState["forge-cp-agy-state.el<br/>(Antigravity hook state & poller)"]
  Triage["forge-cp-triage.el<br/>(Project v2 & issue triage)"]
  UI["forge-cp-ui.el<br/>(renderer, faces, KPIs, marks)"]
  Inspect["forge-cp-inspect.el<br/>(*forge-cp-inspect* Story/PR views)"]
  Agy["forge-cp-agy.el<br/>(issue picker & Antigravity dispatch)"]
  Capture["forge-cp-capture.el<br/>(global contextual capture & hl-todo)"]
  Doom["forge-cp-doom.el<br/>(modeline, dashboard, Marginalia/Embark, workspaces)"]
  Commands["forge-cp-commands.el<br/>(keymaps, Evil, Transients, mode)"]
  Entry["forge-cp.el<br/>(3-trigger sync & cache)"]

  Core --> Git
  Core --> GH
  Core --> Pane
  Git --> Pane
  Core --> Compose
  Pane --> Compose
  Core --> AgyState
  Git --> Triage
  GH --> Triage
  Compose --> Triage
  Pane --> UI
  AgyState --> UI
  Triage --> UI
  Compose --> Inspect
  AgyState --> Inspect
  Triage --> Inspect
  UI --> Inspect
  AgyState --> Agy
  Triage --> Agy
  Inspect --> Agy
  Compose --> Capture
  Triage --> Capture
  UI --> Capture
  AgyState --> Doom
  Triage --> Doom
  UI --> Doom
  Inspect --> Commands
  Agy --> Commands
  Capture --> Commands
  Doom --> Commands
  Commands --> Entry
```

### Three-Trigger Sync & Board Assembly

```mermaid
flowchart TD
  T1["Focus / Window Change<br/>(debounced)"] --> Orch["forge-cp-refresh"]
  T2["Visibility Timer<br/>(every 60s when visible)"] --> Orch
  T3["Manual Refresh<br/>(gr)"] --> Orch

  Orch --> GH["gh api graphql<br/>ControlPlaneSync"]
  Orch --> Local["git worktree & status scan<br/>across forge-cp-repo-directories"]

  GH --> Join["forge-cp-build-tickets<br/>(Board + PRs + Worktrees)"]
  Local --> Join

  Join --> Render["*forge-control-plane*<br/>(Repo / Story sections + KPI strip)"]
  Render -. "TAB on CR" .-> Tier2["Lazy Tier-2 Fetch<br/>(files & commits)"]
  Render -. "i / I follow-mode" .-> Insp["*forge-cp-inspect*<br/>(body, checklist, threads)"]
```

### Global Contextual Issue Capture & Backlog Review

```mermaid
flowchart LR
  subgraph Sources["Any Doom Buffer (SPC g n / n)"]
    S1["Code buffer / Region"]
    S2["hl-todo comment"]
    S3["Magit / diff hunk"]
    S4["Compilation / CI log"]
  end

  Sources --> Extract["forge-cp-capture-extract-context<br/>(file:line, branch@SHA, snippet)"]
  Extract --> Compose["*forge-cp-compose*<br/>(Markdown + optional labels)"]
  Compose -- "C-c C-c" --> Create["gh issue create"]
  Compose -- "C-c C-k" --> Restore["Restore prior buffer & window"]

  Create --> Restore
  Create --> Meta["Project v2 Metadata<br/>(cached or cold-start fetch)"]
  Meta --> Add["addProjectV2ItemById +<br/>set Status (Backlog / Todo)"]
  Create -. "optional / forge-cp-capture-hl-todo" .-> Rewrite["Rewrite comment:<br/>TODO: → TODO(#N):"]
  Add --> Review["Review in *forge-control-plane*<br/>[todo] KPI slice + Inspector (I)"]
```

### Agent & Antigravity Dispatch Pipeline

```mermaid
flowchart LR
  Pick["Pick Story / Issue<br/>(A, c, or from [todo] slice)"] --> Menu["forge-cp-agy-dispatch-menu<br/>(mode, model, worktree, branch)"]
  Menu -- "RET / s" --> WT["Create/reuse worktree<br/>(gh-N/slug)"]
  Menu -- "RET / s" --> Trans["Auto-transition Story<br/>Todo → In Progress"]
  WT --> Spool["Write *.req.json to<br/>forge-cp-antigravity-queue-dir"]
  Spool --> Bridge["forge-cp-bridge sidecar<br/>(Antigravity Desktop)"]
  Bridge --> Hooks["forge-cp-agy-hook.py<br/>([agy:run] / [agy:wait!])"]
  Hooks --> Board["Live badge update in<br/>*forge-control-plane*"]
```

---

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
        forge-cp-worktree-root "~/git/worktrees")
  ;; Optional Doom niceties:
  ;; (forge-cp-modeline-mode 1)       ; Global modeline attention radar (zero polling)
  ;; (forge-cp-dashboard-setup)       ; Add button + live attention/Todo count to Doom splash
)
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

---

## Keybindings

### Global (Doom Leader)

| Key | Command | Description |
|---|---|---|
| `SPC g p` | `forge-control-plane` | Open/switch to dedicated `forge-cp` workspace & board |
| `SPC g n` | `forge-cp-capture-issue` | Contextual issue capture from current buffer (returns in place) |
| `M-x forge-cp-capture-hl-todo` | `forge-cp-capture-hl-todo` | Capture `hl-todo` comment at point and rewrite `TODO:` → `TODO(#N):` |

### `*forge-control-plane*`

| Key | Action |
|---|---|
| `TAB` / `S-TAB` | Fold/unfold section (lazily loads CR files & commits) / cycle global |
| `RET` | Context action: toggle KPI/Repo pill, diff file, show commit, open Magit/URL |
| `i` / `K` / `I` | Open `*forge-cp-inspect*` in right split / toggle follow-cursor mode |
| `gd` | Context jump: visit changed file or open worktree/repo directory |
| `gj` / `gk` | Jump to next / previous Story heading |
| `]]` / `[[` | Skip forward / backward through sections or items at the same level |
| `]!` / `[!` | Cycle forward / backward through attention items (preserves `[`/`]` prefixes) |
| `*` / `u` / `U` | Mark / unmark / clear-all `Todo` Story rows for batch fleet dispatch |
| `W` | Open/switch to dedicated Doom workspace (`<repo>#<N>`) at CR's worktree |
| `n` | Capture new GitHub issue to Project v2 (`Backlog`/`Todo`) without dispatching |
| `c` | Pick or create repo issue (with Marginalia & Embark actions) → Antigravity |
| `A` | Dispatch Story/Issue at point, or batch-dispatch marked `Todo` fleet (`C-u A` picker) |
| `s` / `P` | Set Story Project v2 status / add off-board issue to Project v2 |
| `e` / `L` / `X` | Edit Story body / edit Story labels / close or reopen Story |
| `w` / `m` / `d` / `v` | New worktree / Magit status / diff vs merge-base / visit changed file |
| `t` / `a` | Toggle per-worktree `ghostel` shell / coding agent (`C-u a` restarts) |
| `l` / `!` / `o` | View GitHub Actions log / jump to next attention item / open in browser |
| `/` / `1`–`5` / `0` / `\` | Open composable Filter menu / toggle Attention, CI, Ready, Active, Todo / clear all filters |
| `R` / `S` / `f` | Filter repo / toggle `Repo` vs `Story` grouping / toggle Todo |
| `gr` / `?` / `q` | Force refresh / detailed Transient help menu / leave `forge-cp` workspace |

### `*forge-cp-inspect*` & `*forge-cp-compose*`

- **Inspector**: `RET` visit `file:line`, `]]`/`[[` skip sections/Markdown headings at same level, `r` reply to thread, `c` comment, `x` toggle resolve/checkbox, `R` submit PR review, `s`/`e`/`L`/`X` triage issue, `A` dispatch to Antigravity, `I` toggle follow-mode, `?` detailed help menu, `gr` reload, `q` close.
- **Compose**: `C-c C-c` submit, `C-c C-k` cancel and restore previous buffer/window.

---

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
