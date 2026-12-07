# AGENTS.md — `forge-cp` Codebase Index

Contributor and agent orientation guide for `forge-cp` (Doom Emacs Git Control Plane, Emacs 30.1+). Use `;;;; Section Heading` anchors to navigate files cleanly without reading entire multi-thousand-line modules.

Workflow references live in `docs/`: the ticket lifecycle contract ([docs/ticket-workflow.md](docs/ticket-workflow.md)), the agent dispatch backend contract ([docs/agent-targets.md](docs/agent-targets.md)), and accepted architecture decisions ([docs/decisions/0001-agent-target-abstraction.md](docs/decisions/0001-agent-target-abstraction.md)).

## 1. Repository Architecture & Module Map

Modules are listed in strict topological dependency order (flat in repo root):

| File | Layer | Internal `require`s | External `require`s | Primary Responsibilities |
|---|---|---|---|---|
| `forge-cp-core.el` | Core Model | — | `cl-lib`, `iso8601`, `seq`, `subr-x` | `defcustom` options, `cl-defstruct` models (`forge-cp-ticket`, `forge-cp-cr`, `forge-cp-worktree`), pure ticket/branch/checklist/timestamp helpers, pure ticket/PR/worktree joiner (`forge-cp-build-tickets`) |
| `forge-cp-git.el` | Local Git Adapter | `forge-cp-core` | `cl-lib`, `subr-x` | Non-blocking `make-process` runner, git worktree/status/remote porcelain parsers, repo discovery, worktree creation |
| `forge-cp-github.el` | GitHub Adapter | `forge-cp-core` | `cl-lib`, `subr-x` | `gh` CLI async runner, `ControlPlaneSync` GraphQL query & normalization, Tier-2 PR/Actions log fetchers, Project v2 & issue/PR write mutations |
| `forge-cp-pane.el` | Pane & Ghostel | `forge-cp-core`, `forge-cp-git` | `cl-lib`, `subr-x` | Reusable ~50% right split manager (`forge-cp--display-in-right-pane`), 3-layer per-worktree `ghostel` shell/agent lifecycle, agent activity/waiting status radar |
| `forge-cp-compose.el` | Compose Buffer | `forge-cp-core`, `forge-cp-pane` | `subr-x` | Reusable Magit-style `*forge-cp-compose*` Markdown minor mode (`C-c C-c` / `C-c C-k`), right-pane and `'global` bottom-split window restoration |
| `forge-cp-agy-state.el` | Hook State | `forge-cp-core` | `cl-lib`, `json`, `subr-x` | Antigravity Desktop hook state reader (`forge-cp-agy-state-read`), path normalization, alert acknowledgement, poller, and `forge-cp-agy-state-change-hook` |
| `forge-cp-triage.el` | Issue Triage | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-compose` | `cl-lib`, `subr-x` | Unified Project v2 status transitions, auto-transition on dispatch, add-to-project (`P`), and in-place issue body (`e`), label (`L`), close/reopen (`X`), & checklist mutations |
| `forge-cp-ui.el` | Board Renderer | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-pane`, `forge-cp-agy-state`, `forge-cp-triage` | `cl-lib`, `eieio`, `magit-section`, `subr-x` | `*forge-control-plane*` `magit-section` rendering, faces, KPI pills & filters, Tier-2 CR detail cache, section context helpers, Todo mark state |
| `forge-cp-inspect.el` | Inspector | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-pane`, `forge-cp-compose`, `forge-cp-agy-state`, `forge-cp-triage`, `forge-cp-ui` | `cl-lib`, `eieio`, `magit-section`, `subr-x`, `transient` | `*forge-cp-inspect*` right-pane Story/PR views, follow-cursor mode (`I`), PR reviews/replies, checklist-at-point detection |
| `forge-cp-agy.el` | Agent Dispatch | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-agy-state`, `forge-cp-triage`, `forge-cp-ui`, `forge-cp-inspect` | `cl-lib`, `subr-x`, `transient`, `url-util` | WSL/Windows path mapping, prompt assembly, sidecar spool transport, dispatch Transient menu, `*`/`A` batch fleet kickoff, cross-repo issue picker & quick-create |
| `forge-cp-capture.el` | Contextual Capture | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-compose`, `forge-cp-triage`, `forge-cp-ui` | `cl-lib`, `eieio`, `magit-section`, `subr-x` | Global contextual issue capture (`SPC g n` / `n`), `hl-todo` detection & `TODO(#N):` rewrite, Magit hunk/log/region extractors, cold-start Project v2 auto-add |
| `forge-cp-doom.el` | Doom Ergonomics | `forge-cp-core`, `forge-cp-agy-state`, `forge-cp-triage`, `forge-cp-ui` | `cl-lib`, `subr-x` | Feature-guarded modeline attention radar, Doom dashboard widget, Marginalia annotator & Embark issue action map, per-Story `persp-mode` workspace jump (`W`) |
| `forge-cp-commands.el` | Commands & Mode | `forge-cp-core`, `forge-cp-git`, `forge-cp-github`, `forge-cp-pane`, `forge-cp-agy-state`, `forge-cp-triage`, `forge-cp-ui`, `forge-cp-inspect`, `forge-cp-agy`, `forge-cp-capture`, `forge-cp-doom` | `ansi-color`, `cl-lib`, `compile`, `magit-section`, `subr-x`, `transient` | Interactive board commands, `*`/`u`/`U` Todo marks, composable `/` filter & `?` Transient help menus, `forge-control-plane-mode`, keymaps, Evil bindings |
| `forge-cp.el` | Entry & Orchestrator | All 13 `forge-cp-*` modules | `cl-lib`, `subr-x` | Raw sync cache (`forge-cp--cache`), concurrent git+GitHub refresh & backfill, 3-trigger sync (focus, 60s timer, manual), `forge-control-plane`, `forge-cp-reload`, UI/Doom callback wiring |
| `test/forge-cp-test.el` | ERT Manifest | `forge-cp-{core,git,github,pane,compose,agy-state,triage,ui,inspect,agy,capture,doom,commands}-test` | — | Thin suite loader requiring all 13 per-module ERT test files |
| `contrib/antigravity/` | Desktop Companion | — | Python stdlib | `bridge.py` (`agy-queue/*.req.json` → Antigravity Connect LS), `forge-cp-agy-hook.py` (`PreInvocation`/`Stop` → `agy/*.json`), `hooks.json.example`, `sidecar.json.example` |

### Per-Module ERT Test Map

Each production module has a standalone ERT suite under `test/` (runnable individually or via `test/forge-cp-test.el`):

| Production Module | Test Suite | Scope Covered |
|---|---|---|
| `forge-cp-core.el` (+ sync cache) | `test/forge-cp-core-test.el` | Remote URL parsing, ticket ID extraction, branch formatting, pure joiner, checklists, timestamps, `forge-cp--update-cache-from-sync` (`:ok`-gated cache preservation on errors and scope/empty/no-project read failures, first-run failures) |
| `forge-cp-git.el` | `test/forge-cp-git-test.el` | Git worktree, status, diffstat, and commit porcelain parsers |
| `forge-cp-github.el` | `test/forge-cp-github-test.el` | GraphQL normalization (`:ok` success contract, empty/malformed & no-project read failures, `fetch-async` failure branches), partial scope errors, backfill cache, Tier-2 PR parsers, open issues, issue creation, Project v2 payloads |
| `forge-cp-pane.el` | `test/forge-cp-pane-test.el` | Right-pane discovery/display, `ghostel` shell/agent role separation, agent status radar, focus waiting-clear, `on-start` callback |
| `forge-cp-compose.el` | `test/forge-cp-compose-test.el` | `*forge-cp-compose*` submit/cancel, empty-body guard, right-pane vs `'global` window restoration, `forge-cp-inspect--open-compose` alias |
| `forge-cp-agy-state.el` | `test/forge-cp-agy-state-test.el` | Antigravity hook JSON reader, `/mnt/` case normalization, alert acking, change hook & poll |
| `forge-cp-triage.el` | `test/forge-cp-triage-test.el` | Project v2 status transitions, default status resolution, auto-add, label diff, body/labels/state/checklist mutations |
| `forge-cp-ui.el` | `test/forge-cp-ui-test.el` | `magit-section` rendering, fold/cursor preservation, KPI pills & formatting, Tier-2 cache, Antigravity badge formatting, section context helpers |
| `forge-cp-inspect.el` | `test/forge-cp-inspect-test.el` | Right-pane Story/PR Inspector rendering, follow-cursor mode, Todo KPI slice + follow integration, interactive checklist toggling |
| `forge-cp-agy.el` | `test/forge-cp-agy-test.el` | Antigravity path/project resolution, prompt builder, spool dispatch, worktree scoping, auto-transition, batch fleet |
| `forge-cp-capture.el` | `test/forge-cp-capture-test.el` | Contextual capture (code, region, Magit hunk, compilation), `hl-todo` annotation, cold-start auto-add (standalone without `forge-cp-inspect`) |
| `forge-cp-doom.el` | `test/forge-cp-doom-test.el` | Modeline attention radar, Doom dashboard widget, Marginalia/Embark issue picker, Story workspace jump (`W`) |
| `forge-cp-commands.el` | `test/forge-cp-commands-test.el` | Composable filters & Transients, Evil/snipe keybinding invariants, `]]`/`[[` & `]!`/`[` navigation, dedicated workspace open/quit |

## 2. "Where to Make Changes" Routing Table

Jump directly to `;;;; Section Heading` anchors instead of scanning whole files:

| Task / Feature Area | Target File | `;;;; Section Heading` Anchor(s) |
|---|---|---|
| `defcustom` options, structs, checklist/timestamp helpers, pure joiner | `forge-cp-core.el` | `;;;; Customization`, `;;;; Data Structures`, `;;;; Pure Helpers`, `;;;; Pure Joiner` |
| Local git/worktree discovery, porcelain parsing, worktree creation | `forge-cp-git.el` | `;;;; Non-Blocking Process Runner`, `;;;; Pure Git Output Parsers`, `;;;; Base Repository Discovery`, `;;;; Base Repo Index & Worktree Creation` |
| GraphQL sync query, Tier-2 PR fetches, Actions logs, issue/Project v2 writes | `forge-cp-github.el` | `;;;; GraphQL Query`, `;;;; JSON Normalization Helpers`, `;;;; Public Async API`, `;;;; GitHub Actions Run / Job Log Fetcher`, `;;;; Tier-2 Lazy Detail Parsers & Fetchers`, `;;;; User-Initiated Review & Comment Mutations`, `;;;; Cross-Repo Open Issues & Issue Creation`, `;;;; Project v2 & Issue Write Mutations` |
| Ghostel terminal/agent splits & right-pane management | `forge-cp-pane.el` | `;;;; 3-Layer Per-Worktree Ghostel Integration`, `;;;; Hidden-Until-Needed Reusable Right Split` |
| Reusable `*forge-cp-compose*` Markdown compose buffer | `forge-cp-compose.el` | `;;;; Magit-Style Markdown Compose Mode` |
| Antigravity hook-state reader, ack & polling | `forge-cp-agy-state.el`, `forge-cp.el` | `forge-cp-agy-state.el`: `;;;; Hook State Reader, Acknowledgement & Poller`; `forge-cp.el`: `;;;; Three-Trigger Sync Wiring (Focus, Visibility Timer, Manual)` |
| Project v2 status transitions, add-to-project & issue triage (`s`, `P`, `e`, `L`, `X`) | `forge-cp-triage.el` | `;;;; Project v2 Status Transitions & Board Triage`, `;;;; In-Place GitHub Issue Triage (Body, Labels, State, Checklists)` |
| Board faces, KPI pills, composable filters, repo grouping, rendering | `forge-cp-ui.el` | `;;;; Faces`, `;;;; Formatting & Section Rendering`, `;;;; Tier-2 Lazy CR Details Cache & Fetcher`, `;;;; Section Rendering`, `;;;; Section Context Helpers` |
| Board keymaps, Evil bindings, Todo marks (`*`/`u`/`U`), Transient help | `forge-cp-commands.el` | `;;;; Interactive Commands`, `;;;; Todo Row Marking (* / u / U)`, `;;;; Issue Triage Commands`, `;;;; Transient Help Menu`, `;;;; Major Mode & Keymaps` |
| Right-pane Inspector rendering, follow-mode (`I`), PR reviews, checklists | `forge-cp-inspect.el` | `;;;; Rendering Story & PR Inspector Views`, `;;;; Opening & Follow-Cursor Mode`, `;;;; Mutation Follow-Up & Compose Callers`, `;;;; In-Place Issue Triage & Interactive Checklists`, `;;;; Inspector Major Mode & Keymaps` |
| Antigravity dispatch menu, prompt assembly, spool, batch fleet, cross-repo picker | `forge-cp-agy.el` | `;;;; Path & Antigravity Project Resolution`, `;;;; Model & Prompt Assembly (Agent-Agnostic Brief + Antigravity Formatting)`, `;;;; Sidecar Spool Transport`, `;;;; Dispatch Execution Pipeline`, `;;;; Dispatch Transient Menu`, `;;;; Batch / Parallel Fleet Kickoff`, `;;;; Quick-Create Issue & Cross-Repo Issue Picker` |
| Global contextual capture (`SPC g n` / `n`) & `hl-todo` annotation | `forge-cp-capture.el` | `;;;; `hl-todo' Detection & Annotation`, `;;;; Contextual Extractors (Magit Hunk, Compilation/CI Log, Region, Code)`, `;;;; Markdown Formatting`, `;;;; Cold-Start Project v2 Auto-Add & Submission`, `;;;; Interactive Entry Points` |
| Doom modeline radar, dashboard widget, Marginalia/Embark, Story workspace (`W`) | `forge-cp-doom.el` | `;;;; Global Modeline Attention Radar`, `;;;; Doom Dashboard Integration`, `;;;; Vertico + Marginalia + Embark Issue Picker Integration`, `;;;; Embark Action Map for Issue Pickers`, `;;;; Per-Story Workspace Jump (W)` |
| Cache assembly, 3-trigger sync, `forge-control-plane`, `forge-cp-reload` | `forge-cp.el` | `;;;; Orchestrator State`, `;;;; Cache Assembly & Rendering`, `;;;; Async Refresh Orchestration`, `;;;; Three-Trigger Sync Wiring (Focus, Visibility Timer, Manual)`, `;;;; Entry Point` |

## 3. Callback & Hook Wiring Table

`forge-cp-triage.el`, `forge-cp-ui.el`, `forge-cp-agy-state.el`, and `forge-cp-doom.el` avoid circular `require`s via `defvar *-fn` callbacks and hooks bound at load time (or overridden with `cl-letf`/`let` in tests).

### `forge-cp-pane-*-fn` (declared in `forge-cp-pane.el`)

| Variable | Bound By (Load Time) | Target / Default Behavior | Purpose |
|---|---|---|---|
| `forge-cp-pane-rerender-fn` | `forge-cp-ui.el` | `forge-cp-ui--rerender-cached` | Re-render `*forge-control-plane*` on Ghostel badge/toggle updates |
| `forge-cp-pane-on-agent-start-fn` | `forge-cp-ui.el` | `forge-cp-triage-maybe-auto-transition-ticket` | Auto-transition `Todo` Story when a fresh agent session starts |

### `forge-cp-agy-state` & `forge-cp-triage` Callbacks & Hooks

| Symbol | Declared In | Bound / Subscribed By | Target / Purpose |
|---|---|---|---|
| `forge-cp-agy-state-change-hook` | `forge-cp-agy-state.el` | `forge-cp-ui.el`, `forge-cp-doom.el` | Re-render `*forge-control-plane*` & refresh modeline when Antigravity states change |
| `forge-cp-ui-project-meta-fn` | `forge-cp-triage.el` | `forge-cp.el` (`forge-cp--project-meta`) | Read cached Project v2 IDs and status options |
| `forge-cp-ui-store-project-meta-fn` | `forge-cp-triage.el` | `forge-cp.el` (`forge-cp--store-project-meta`) | Persist fetched Project v2 metadata in cache |
| `forge-cp-ui-set-notice-fn` | `forge-cp-triage.el` | `forge-cp.el` (`forge-cp--set-notice`) | Display non-fatal header notice and re-render |
| `forge-cp-ui-update-ticket-fn` | `forge-cp-triage.el` | `forge-cp.el` (`forge-cp--optimistically-update-ticket`) | Optimistically patch cached ticket & Inspector |
| `forge-cp-ui-refresh-fn` | `forge-cp-triage.el` | `forge-cp.el` (`forge-cp-refresh`) | Trigger full async GitHub + git sync |
| `forge-cp-ui-read-issue-fn` | `forge-cp-triage.el` | `forge-cp-doom.el` (`forge-cp-doom-read-issue`) | Marginalia/Embark-enriched issue completion reader |
| `forge-cp-triage-fallback-meta-fn` | `forge-cp-triage.el` | `forge-cp-ui.el` (`forge-cp-ui--fallback-project-meta`) | Read buffer-local Project v2 metadata when orchestrator callback is nil |
| `forge-cp-triage-fallback-notice-fn` | `forge-cp-triage.el` | `forge-cp-ui.el` (`forge-cp-ui--fallback-surface-notice`) | Surface header notice in UI buffer when orchestrator callback is nil |
| `forge-cp-triage-cached-detail-fn` | `forge-cp-triage.el` | `forge-cp-inspect.el` (`forge-cp-inspect--cached-ticket-details`) | Supply cached Inspector detail plist for issue edits |
| `forge-cp-triage-after-mutation-hook` | `forge-cp-triage.el` | `forge-cp-inspect.el` (`forge-cp-inspect--on-triage-mutation`) | Invalidate & reload `*forge-cp-inspect*` after issue triage mutation |
| `forge-cp-ui-add-project-item-fn` | `forge-cp-triage.el` | *Test-only seam* | Defaults to `forge-cp-github-add-project-item-async` |
| `forge-cp-ui-update-project-status-fn` | `forge-cp-triage.el` | *Test-only seam* | Defaults to `forge-cp-github-update-project-status-async` |
| `forge-cp-ui-fetch-issue-node-id-fn` | `forge-cp-triage.el` | *Test-only seam* | Defaults to `forge-cp-github-fetch-issue-node-id-async` |
| `forge-cp-ui-fetch-open-issues-fn` | `forge-cp-triage.el` | *Test-only seam* | Defaults to `forge-cp-github-fetch-open-issues-async` |

### `forge-cp-ui-*-fn` (declared in `forge-cp-ui.el`)

Only orchestrator cache hooks (bound by `forge-cp.el`) and the Tier-2 test seam remain; upward feature callbacks were eliminated when `forge-cp-commands.el` moved above `inspect`, `agy`, `capture`, and `doom`:

| Variable | Bound By (Load Time) | Target / Default Behavior | Purpose |
|---|---|---|---|
| `forge-cp-ui-rebuild-fn` | `forge-cp.el` | `forge-cp--rebuild-from-cache` | Re-join & re-render board from cached data |
| `forge-cp-ui-add-worktree-fn` | `forge-cp.el` | `forge-cp--optimistically-add-worktree` | Register newly created worktree in cache |
| `forge-cp-ui-fetch-cr-details-fn` | *Test-only seam* | Defaults to `forge-cp-ui--default-fetch-cr-details` | Override Tier-2 lazy CR details fetch in tests |

### `forge-cp-doom-*-fn` (all 3 declared in `forge-cp-doom.el`) & Module-Local Test Seams

| Variable | Declared In | Bound By | Purpose |
|---|---|---|---|
| `forge-cp-doom-tickets-fn` | `forge-cp-doom.el` | `forge-cp.el` (`forge-cp--cached-tickets`) | Supply assembled tickets to modeline/dashboard |
| `forge-cp-doom-board-tickets-fn` | `forge-cp-doom.el` | `forge-cp.el` (`forge-cp--cached-board-tickets`) | Supply raw Project v2 board tickets to pickers/widgets |
| `forge-cp-doom-worktrees-fn` | `forge-cp-doom.el` | `forge-cp.el` (`forge-cp--cached-worktrees`) | Supply cached worktrees to modeline/dashboard |

Module-local test seams (unbound in production, bound via `let` in ERT tests): `forge-cp-triage-*-fn` (4 vars in `forge-cp-triage.el`, aliased as `forge-cp-inspect-{fetch-issue,edit-issue,set-issue-state,fetch-labels}-fn`), `forge-cp-inspect-*-fn` (5 PR/thread vars in `forge-cp-inspect.el`), `forge-cp-agy-*-fn` (6 vars in `forge-cp-agy.el`), `forge-cp-capture-*-fn` (4 vars in `forge-cp-capture.el`).

## 4. Invariants & Conventions

- **Emacs & Lexical Binding**: Target Emacs **30.1+**; every `.el` file must begin with `-*- lexical-binding: t; -*-`.
- **Flat Repo Layout**: Keep all production `forge-cp-*.el` files in the repository root so Doom Emacs's default `straight.el` `:files` recipe packages every module without custom recipes.
- **Non-Blocking UI Thread**: Never invoke blocking subprocesses on the UI thread; use async `make-process` helpers in `forge-cp-git.el` and `forge-cp-github.el` (only `forge-cp-capture--run-git-sync` on user-triggered capture is synchronous).
- **Doom/Evil Safety & Vanilla Portability**:
  - Strictly feature-guard all optional integrations (`evil`, `evil-snipe`, `persp-mode`, `doom-modeline`, `marginalia`, `embark`, `ghostel`, `nerd-icons`) with `boundp`/`fboundp`/`with-eval-after-load` and `declare-function`/`defvar` so vanilla `emacs -Q` `make compile && make test` passes cleanly.
  - Suppress `evil-snipe-local-mode` and `evil-snipe-override-local-mode` (and add to `evil-snipe-disabled-modes`) in `forge-control-plane-mode` and `forge-cp-inspect-mode` so `s`/`S` bindings are not hijacked.
  - Preserve global Evil `[`/`]` prefixes: bind attention cycling to `]!` / `[!`, never bare `[` or `]`.
- **Board Status Classification**: `forge-cp-ticket-todo-p` (`forge-cp-core.el`) treats both `"todo"` and `"backlog"` (case-insensitive) as the `[todo]` KPI slice.
- **Sync Success Contract**: normalized `ControlPlaneSync` responses (`forge-cp-github-parse-response` / `forge-cp-github-fetch-async`) carry an explicit `:ok`.  `forge-cp--update-cache-from-sync` replaces board/PR/issue/project data **only** when `:ok` is non-nil.  Scope errors, empty/malformed data, no-project, and process/parse failures are read failures (`:ok` nil): the last good board, metadata, and last successful sync timestamp are preserved, local `:worktrees` still refresh, and a notice/error is surfaced (a fresh failure supersedes any stale header notice).  A resolved Project v2 node with zero items is a legitimate empty board (`:ok` t).

## 5. Checklist for Adding or Renaming a `.el` Module

Update all 5 locations in strict topological dependency order:
1. `Makefile` — update `SRCS`
2. `.github/workflows/test.yml` — update `batch-byte-compile` file list to match `SRCS`
3. `forge-cp.el` — update top-level `(require ...)` statements **and** the `modules` list in `forge-cp-reload`
4. `AGENTS.md` — update Module Map and Routing / Callback tables
5. `README.md` — update the Mermaid Module Dependency Graph if architecture changed

## 6. Build, Compile & Targeted Test Commands

On WSL with Doom Emacs, `Makefile` auto-detects `DOOM_STRAIGHT_BUILD` (`~/.config/emacs/.local/straight/build-*`) and adds `compat`, `cond-let`, `llama`, `magit-section`, and `transient` from `DEPS_DIRS` into `LOAD_FLAGS` (`-L . -L ...`). Override `EMACS`, `DOOM_STRAIGHT_BUILD`, or `DEPS_DIRS` if packages live elsewhere (e.g., `.ci-elpa` in GitHub Actions).

```bash
make compile                                   # Byte-compile all modules in topological order
make test                                      # Run full ERT test suite (TEST_FILE=test/forge-cp-test.el)
make test TEST_FILE=test/forge-cp-ui-test.el   # Run a single per-module ERT suite standalone
make test ERT_SELECTOR="parse-github"          # Run only ERT tests matching regex
make clean                                     # Remove *.elc and test/*.elc artifacts
```

Live-reload inside a running Emacs session after editing a feature worktree:

```elisp
(add-to-list 'load-path "/path/to/worktree")
(forge-cp-reload)
```

## 7. Worktree Conventions

One managed worktree per ticket; never edit the base clone while a ticket is
in flight.  The dispatch workflow ([docs/ticket-workflow.md](docs/ticket-workflow.md)
§4) and the global environment notes (`~/.config/opencode/AGENTS.md`) are the
authoritative sources; this section is the repo-level summary.

- **Start every ticket in `In progress`**: the first thing an agent does
  when it picks up a ticket — before creating the worktree or touching code —
  is move that ticket's Project v2 Status to `In progress`, e.g.
  `gh project item-edit --project-id PVT_kwHOAIe27s4Buxyh --id <ITEM-ID>
  --field-id PVTSSF_lAHOAIe27s4Buxyhzhs0oPs --single-select-option-id 47fc9ee4`
  (or `s` in the board).  Never leave a ticket you are actively working on
  sitting in `Backlog`/`Ready`; the board must reflect active work.  This is
  mandatory for every agent (including one working directly from a brief),
  not just tickets dispatched through `A`/`c`.  The IDs above are for the
  `Control Plane` project; `47fc9ee4` is its `In progress` option.
- **Branch**: `gh-<N>/<slug>` (e.g. `gh-42/fix-cache-preserve-last-good-board`).
  Other feature branches (`feat/…`, `fix/…`) follow the same one-ticket rule.
- **Directory**: `C:\Users\roman\git\worktrees\<repo>\gh-<N>-<slug>`
  (WSL: `/mnt/c/Users/roman/git/worktrees/<repo>/gh-<N>-<slug>`), i.e. the
  sibling `worktrees/` pool next to the base clone (`…/git/worktrees/` vs
  `…/git/<repo>/`), matching `forge-cp-worktree-root` (`~/git/worktrees`).
  Slashes in the branch name become dashes in the directory name.
- **Base**: always `origin/main`, refreshed first (`git fetch origin main`).
  The base clone often carries unrelated uncommitted work, so do not branch
  from its checked-out HEAD.
- **Project board**: link the ticket branch with
  `gh issue develop <N> --repo roaur/forge-cp --name <branch> --base main`;
  this creates the remote branch and attaches it as a linked branch in the
  Project v2 item's Development section.  From a Windows-created worktree
  the command prints a benign `failed to run git: not a git repository` local
  error (WSL cannot resolve the Windows `.git` path) but the remote branch
  and link are still created — verify with `gh issue develop --list <N>`.
  Move status with `gh project item-edit` (options: `Backlog`, `Ready`,
  `In progress`, `In review`, `Done`).
- **Push / PR**: agents keep commits local and never push or open a PR unless
  asked (ticket workflow §4 "Brief rules").  The human reviews in `forge-cp`
  and decides when to push from Magit / the worktree.
- **Windows + WSL gotchas**:
  - A worktree created by Windows Git has a `.git` file containing a Windows
    path (`C:/…`); WSL `git` cannot resolve it.  Run `git` commands from
    Windows PowerShell; `gh` (HTTPS) works from WSL for API/board operations.
  - If the 1Password SSH agent is locked, SSH fetch/push fails with
    `sign_and_send_pubkey: signing failed …`.  Unlock 1Password, or push over
    HTTPS with a `gh auth token` (`x-access-token`) fallback.
  - Git for Windows has `core.autocrlf=true`; WSL sees whole-file diffs for
    CRLF checkouts.  Normalize carried-over files to LF before committing
    from WSL.
- **Cleanup**: `git worktree remove <path>` when landed; `git worktree prune`
  clears stale/prunable administrative entries.
