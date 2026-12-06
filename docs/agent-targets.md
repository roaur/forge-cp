# Agent Targets — Backend Contract

How dispatch backends ("targets") plug into the ticket dispatch
pipeline described in [ticket-workflow.md](ticket-workflow.md).

Registered targets:

| Target id | Backend | Transport | Status source |
|---|---|---|---|
| `antigravity` | `forge-cp-agy.el` | `*.req.json` spool → `forge-cp-bridge` sidecar (Antigravity Desktop) | hook-written JSON in `forge-cp-antigravity-state-dir` |
| `opencode` *(planned)* | `forge-cp-opencode.el` | OpenCode service HTTP API (`POST /api/session`, `POST /api/session/{id}/prompt`) | session status via API (poll, later SSE) |

Per [ADR 0001](decisions/0001-agent-target-abstraction.md), the generic
orchestration currently living in `forge-cp-agy.el` moves to
`forge-cp-agent.el`; `forge-cp-agy.el` becomes the Antigravity backend
plus compatibility aliases.

## Pipeline

```mermaid
flowchart LR
  UI["*forge-control-plane*<br/>A / c"] --> Menu["Dispatch Transient<br/>(target, mode, model, worktree)"]
  Menu --> Core["forge-cp-agent.el<br/>worktree → issue details → brief"]
  Core --> A["antigravity<br/>spool + bridge"]
  Core --> O["opencode<br/>service HTTP API"]
  A --> CB["callback (OK-P, result)"]
  O --> CB
  CB --> Post["auto-transition<br/>+ state poll + badges"]
```

The UI never requires a backend module directly: it calls
`forge-cp-ui-agy-dispatch-fn`-style callback variables that the agent
core binds at load time (the established anti-circular-dependency
pattern — see `AGENTS.md` §3).

## Responsibility split

| Stage | Owner | Notes |
|---|---|---|
| Session build (ticket, repo, worktree discovery, branch) | core | `forge-cp-agy--build-session` / `--find-existing-worktree` today |
| Worktree creation | core | `forge-cp-git-create-worktree-async` |
| Issue body/labels/comments fetch | core | `forge-cp-github-fetch-issue-details-async` |
| **Brief assembly** | core | target-neutral Markdown (below) |
| Prompt formatting | target | wraps the brief; may not drop sections |
| Transport / dispatch | target | async, must invoke callback exactly once |
| Availability check | target | used for pre-send warnings & menus |
| Models, modes-as-realized | target | see mode intents below |
| **Status by workspace path** | target | `states-fn` contract below |
| Auto-transition, refresh, badges, ack | core/UI | shared machinery |

## Target API

A target is a `forge-cp-agent-target` struct registered at load time:

```elisp
(cl-defstruct forge-cp-agent-target
  id                 ; symbol, unique, e.g. 'antigravity, 'opencode
  label              ; human name for menus, e.g. "Antigravity Desktop"
  badge              ; short badge prefix, e.g. "agy", "oc"
  available-p        ; (fn) -> plist | nil — is this target usable right now
  dispatch-fn        ; (fn session callback) -> nil, async
                     ;   callback invoked exactly once as (OK-P RESULT-PLIST)
                     ;   success plist: (:session-id ... :note ...)
  states-fn          ; (fn) -> ((PATH-KEY . PLIST) ...) — live status, see below
  models-fn          ; (fn) -> alist of (LABEL . MODEL) for the model picker
  format-prompt-fn   ; (fn BRIEF MODE SESSION) -> final prompt string
  modes-fn           ; (fn) -> capability-filtered mode specs for the menu
  capabilities)      ; plist, e.g. (:worktree t :batch t :view t :permissions nil)
```

`forge-cp-agent-register-target` adds it to the registry; the dispatch
session plist carries `:target-id`, defaulting from
`forge-cp-agent-default-target`.

## The brief

`forge-cp-agent-build-brief` (extracted from
`forge-cp-agy-build-prompt`) emits target-neutral Markdown:

- `## Issue: <id>` — title, URL, labels
- `## Workspace & Git Instructions` — worktree/base paths (both WSL and
  Windows forms when applicable), branch, exclusivity, tests, no-push
  rules
- `## Description` — issue body
- `## Issue Comments (n)` — when included

Targets wrap the brief (slash lead, agent framing, per-mode
instructions) but must not drop sections — the brief is the workflow
contract of [ticket-workflow.md](ticket-workflow.md) §4.

## Mode intents

Intents are `forge-cp` concepts; each target *realizes* them natively.
A target never receives another target's slash commands.

| Intent | Semantics | Antigravity realization | OpenCode realization *(planned)* |
|---|---|---|---|
| `plan` | plan before edits | `/plan` lead | `plan` agent |
| `grill` | interview the human first | `/grill-me` lead | `plan` agent + interview instructions |
| `boost` | deep plan & verify | `/boost` lead | `build` agent |
| `goal` | autonomous end-to-end | `/goal` lead | `build` agent |
| `refine` | read-only spec pass, comment on the issue | no slash, explicit read-only instructions, no worktree | `plan` agent, read-only |
| `implement` | direct implementation | no slash | `build` agent |
| `context` | load context, wait for instructions | no slash | `plan` agent, no edits |

A target may not support an intent: its `modes-fn` simply omits it.

## Status & badges

`states-fn` returns `((NORMALIZED-PATH-KEY . PLIST) ...)` where PLIST
has:

- `:status` — `running` | `waiting` | `error`
- `:session-id` — target-external ID (conversation / session)
- `:updated-at` — epoch seconds, for staleness & precedence

Rules shared by the core/UI:

- Path keys are normalized like `forge-cp-ui--normalize-path-key`;
  a worktree matches its key or any descendant.
- Precedence when several sessions match: newest `:updated-at` wins;
  attention ordering is `waiting > error > running`.
- Ack (visit-to-triage) is keyed `((TARGET-ID . SESSION-ID))` so
  acknowledging one target's alert never silences another's.
- Staleness/decay: per-target defcustoms, mirroring
  `forge-cp-antigravity-stale-seconds` /
  `forge-cp-antigravity-running-timeout-seconds`.
- Poll cadence: file-based targets stay on the 3-second timer; HTTP
  targets poll on a slower cadence or (later) subscribe to the event
  stream. Either way, only *changed* state triggers re-render.

## Adding a target — checklist

1. New `forge-cp-<id>.el` in the repo root, `(require 'forge-cp-agent)`,
   registering the struct at load.
2. Implement the API above; reuse core worktree/brief/orchestration.
3. ERT suite `test/forge-cp-<id>-test.el` with a fake transport
   (follow the `forge-cp-agy-*-fn` seam pattern); pin request shapes.
4. Update all 5 locations from `AGENTS.md` §5: `Makefile` `SRCS`,
   `.github/workflows/test.yml` byte-compile list, `forge-cp.el`
   requires + `forge-cp-reload` module list, `AGENTS.md` tables,
   `README.md` Mermaid graph.
5. Add the target's row to the table at the top of this doc, plus its
   mode-intents column.

## Compatibility policy

Public `forge-cp-agy-*` command names and the `A` / `c` keybindings
remain stable through the extraction; internal renames are fair game.
Existing `forge-cp-antigravity-*` defcustoms keep working unchanged.

## Stability notes

The OpenCode HTTP API is currently marked **experimental**. Backends
must isolate endpoint knowledge in one section, and tests must pin the
few request shapes we rely on (session create, prompt, status) so API
drift surfaces as test failures, not silent breakage.
