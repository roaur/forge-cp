# ADR 0001: Multi-target agent dispatch (Antigravity + OpenCode)

- **Status:** Accepted — 2026-12-06
- **Context:** Ticket dispatch (`A` / `c` / batch fleet) is hardwired to
  Antigravity Desktop. We want desktop OpenCode as a second target for
  completing tickets. The code already contains seams (an
  "Agent-Agnostic Brief" in `forge-cp-agy-build-prompt`, the
  `forge-cp-agy-dispatch-fn` transport override, UI callback variables),
  but no target abstraction. There was also no written ticket workflow
  (addressed by [ticket-workflow.md](../ticket-workflow.md)).

## Decisions

| # | Decision | Chosen | Rationale / Rejected alternatives |
|---|---|---|---|
| 1 | OpenCode transport | **Direct HTTP (spike first)** | The OpenCode service HTTP API (`POST /api/session` — idempotent by client id, `POST /api/session/{id}/prompt`, `…/view`, filterable SSE `/api/event`) is the intended integration surface, and the desktop app is a client of the same shared service. *Rejected:* companion spool mirroring `forge-cp-bridge` (more moving parts, no live events) — remains the **fallback** if the spike fails; CLI headless (`opencode run`) — not the desktop app. |
| 2 | Refactor shape | **Strangler: new `forge-cp-agent.el`** | Extract generic orchestration into a new module; `forge-cp-agy.el` shrinks to the Antigravity backend + compatibility aliases; UI states/badges generalized to per-target. *Rejected:* one-shot full rename (large diff, breaks references before anything new works); `:target` case-split inside `agy` (no real abstraction, fastest but worst long-term). |
| 3 | First OpenCode milestone | **Single dispatch + badges** | Prove the target contract end-to-end on one ticket (dispatch → session in the worktree → confirmation → `[oc:run]`/`[oc:wait!]` badges → auto-transition) before widening. Batch fleet, permission-asks, and SSE events follow. |
| 4 | Sequencing | **Docs first (M0)** | The backend contract in [agent-targets.md](../agent-targets.md) is what makes targets interchangeable; writing it first also closes the missing-workflow-doc gap. |

## Milestones

| # | Deliverable | Exit criteria |
|---|---|---|
| M0 | Docs & contract | `docs/ticket-workflow.md`, `docs/agent-targets.md`, this ADR. |
| M1 | Seam extraction | `forge-cp-agent.el` owns registry/brief/orchestration/menus; `agy` registers `antigravity`; existing ERT suite green (renames only); byte-compile clean; Antigravity behavior unchanged. |
| M2 | Prove the seam | Mock target in tests: registry, per-target models/modes, badge precedence, ack isolation. |
| M3 | OpenCode spike | From WSL: reach the Windows service, pair/auth, create a session rooted at a worktree, deliver a brief, session visible in the desktop app, `/view` works. Go/no-go recorded here. |
| M4 | OpenCode backend v1 | `forge-cp-opencode.el`: single dispatch + confirmation + polling badges + `T` target switch + default-target defcustom + auto-transition. |
| M5 | Batch & polish | Batch fleet per target, permission-ask → waiting badge, jump-to-desktop binding, README/AGENTS updates, §5 module checklist. |
| M6 | Optional | SSE event stream, session resume/attach, answering permission asks from the board. |

## Consequences

**Positive**

- A second (and third…) target costs one backend file + tests, not a UI
  refactor.
- Ticket workflow and backend contract are now written down; agents and
  humans share one Definition of Ready/Done.
- Antigravity users see no behavior or keybinding change.

**Negative / accepted risks**

- One-time churn in `forge-cp-agy.el` (1270 lines → backend +
  extracted core); mitigated by aliases and test-first extraction.
- OpenCode HTTP API is experimental; contained in one backend section
  with pinned request shapes in tests.
- WSL → Windows service reachability/auth is unproven until M3; the
  Antigravity-style companion is the documented fallback.
- Two targets in one worktree show two badges; precedence and ack are
  per `(target, session)` so they never mask each other.
