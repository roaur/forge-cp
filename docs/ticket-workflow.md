# Ticket Workflow

How a ticket (a GitHub issue on the Project v2 board) travels from first
notice to landed code in `forge-cp`. This is the canonical workflow for
both humans and dispatched agents: the dispatch brief embeds these rules,
and this document is the human-readable contract behind them.

Keybindings live in the [README](../README.md); this doc describes the
*workflow*, not the keys.

## Lifecycle

```mermaid
flowchart LR
  C["Capture<br/>SPC g n / n"] --> T["Triage<br/>Backlog ⇄ Todo"]
  T --> R["Refine / Spec<br/>(read-only agent pass)"]
  R --> D["Dispatch<br/>A / c → target"]
  D --> S["Supervise<br/>badges & attention radar"]
  S --> V["Review & land<br/>diff, Inspector, PR"]
  V -. "new problems noticed<br/>along the way" .-> C
```

The loop closes: problems noticed while reviewing are captured as new
tickets (`SPC g n` from any buffer) rather than fixed silently.

## 1. Capture — write tickets where you notice them

- `SPC g n` from any Doom buffer, or `n` on the board.
- Sources: code buffer / active region, `hl-todo` comment, Magit diff
  hunk, compilation or CI log. Context is extracted automatically:
  `file:line`, branch@SHA, and a fenced snippet.
- `C-c C-c` in `*forge-cp-compose*` creates the issue via `gh`, restores
  the previous buffer/window, and auto-adds the issue to Project v2 as
  `Backlog`/`Todo` (works even on cold start, when Project metadata is
  fetched on demand).
- Optionally, a captured `hl-todo` comment is rewritten in place:
  `TODO:` → `TODO(#N):`, so the code points back at the ticket.

### Definition of Ready

A ticket is dispatchable when:

- [ ] **Title** is imperative and scoped ("Fix X in Y", not
      "Improvements").
- [ ] **Body** contains a *Problem*, *Context* (the captured
      `file:line` / snippet suffices), and *Acceptance criteria* as a
      `- [ ]` checklist.
- [ ] **Labels** applied (`bug` / `feature` / … from
      `forge-cp-capture-issue-types`).
- [ ] Anything non-trivial has had a **Refine pass** (stage 3). Trivia
      may go straight to Dispatch.

`forge-cp` does not enforce a template — the Definition of Ready is
this convention, and the Refine stage exists to satisfy it.

## 2. Triage — the board

- The `[todo]` KPI slice (`f` / `5`) shows `Todo` **and** `Backlog`
  rows (`forge-cp-ticket-todo-p` treats both as todo).
- `s` transitions Project v2 status; `P` adds an off-board issue to the
  Project; `e` / `L` / `X` edit body / labels / state.
- `R` / `S` filter by repo and toggle `Repo` vs `Story` grouping.
- Mark rows with `*` to prepare a batch (used by stages 3 and 4).

## 3. Refine / Spec — make it ready

Dispatch mode `refine`: a **read-only** agent pass over the base clone
(no worktree is created, no status transition happens). The agent
inspects the codebase and posts a structured spec — affected files,
acceptance criteria as a `- [ ]` checklist, and open questions — as a
comment on the issue (`gh issue comment`).

- Single: `A` on the Story → mode `Refine / Spec (read-only)`.
- Batch: mark `Todo` rows (`*`) → `A` → preset `r`.

The human answers open questions in follow-up comments. Issue comments
ride along in every later dispatch brief (the dispatch menu's
*Include comments* toggle), so refinement flows into implementation.

## 4. Dispatch — hand the ticket to an agent target

`A` on a Story (or `c` to pick/create a cross-repo issue) opens the
dispatch Transient: *target*, *mode*, *model*, *worktree*, *branch*,
*comments*. On send:

1. A managed worktree `gh-<N>/<slug>` is created (or reused) under
   `forge-cp-worktree-root`.
2. Issue body, labels, and comments are fetched.
3. A **target-neutral brief** is assembled (see
   [agent-targets.md](agent-targets.md)).
4. The configured target formats and receives the brief; on success the
   Story auto-transitions `Todo → In Progress`
   (`forge-cp-auto-transition-on-dispatch`).

### Brief rules — the agent's Definition of Done

Every target inherits these instructions verbatim:

- Work **exclusively** inside the worktree; never touch the base clone.
- Run the relevant test suite when implementing.
- Keep all commits local; **never push or open a PR unless asked**.
- Review happens in `forge-cp`, by a human.

### Fleet

Mark `Todo` rows (`*`) → `A` → preset `g` (autonomous) or `b`
(deep plan & verify) fans out parallel isolated worktrees, one ticket
per agent session.

## 5. Supervise — the attention radar

- Per-worktree badges: `[agy:run]` / `[agy:wait!]` / `[agy:err!]`
  (Antigravity), `[oc:…]` (OpenCode). `wait!` means the agent needs
  *you*.
- State is polled on a lightweight timer; badges feed the KPI pills,
  the global modeline radar, and `]!` / `[!` attention cycling.
- A waiting badge is acknowledged (until the next update) by visiting
  the CR or moving over the row — acknowledgement is deliberate
  triage, not dismissal.

## 6. Review & land

- Unfold the CR (`TAB`) for changed files and commits (Tier-2 lazy
  fetch), `d` diff vs merge-base, `m` Magit in the worktree, `gd` jump
  to file.
- Inspector (`i` / `I`): toggle Markdown checklists (`x`), post
  comments/reviews (`c` / `r` / `R`), resolve threads, jump to
  `file:line`.
- CI: `!` next attention item, `l` Actions log.
- **The human decides when to push**: from Magit in the worktree (or
  the per-Story workspace, `W`). Agents never open PRs unasked.

### Definition of Done

- [ ] Acceptance checklist in the issue is fully checked.
- [ ] Relevant tests pass locally in the worktree.
- [ ] Review comments resolved; CI green.
- [ ] Changes landed via a PR the human opened; Project status moved.
