---
name: slim-swarm
description: >-
  Master multi-agent parallelization playbook combining `slim-git`,
  `slim-term`, and `slim-browser` on Apple Silicon. Activate when coordinating
  multiple parallel coding, testing, or verification agents to prevent file
  conflicts, eliminate redundant discovery turns, and keep builds instant.
---

# Slim Swarm: Multi-Agent Parallelization Playbook

Combine `slim-git` (zero-byte APFS CoW worktrees), `slim-term` (leases, policies, 1-call orientation, parallel execution), and `slim-browser` (parallel web verification) to run multi-agent swarms cleanly on Apple Silicon.

## 5-Step Swarm Lifecycle

### Step 1: Pre-Warm APFS CoW Worktrees
Before fanning out writers, pre-warm the worktree pool with cached build artifacts (`.build`, `target`, `node_modules`):
- `git_worktree(action: "warm", with_cache: true, count: <N>)`
- If the swarm includes web/UI verification, also call `browser_prewarm`.

### Step 2: Lock Leases & Sandbox Each Worker
Before any worker writes a byte, establish non-overlapping ownership:
- Acquire disjoint `<10 µs` **`file_lease`** locks per worker covering its owned paths.
- Configure **`session_policy`** per worker:
  - `write_roots`: jail the worker to its assigned worktree / directories.
  - `deny_cmds`: block destructive or out-of-scope commands (e.g., `git push`, `rm -rf`).
  - `context_paths`: pin shared specs, architecture docs, or contracts so every worker sees them automatically.
  - `qos`: assign Apple Silicon QoS so background/heavy workers do not starve interactive tasks.

### Step 3: Spawn 1 Isolated CoW Worktree per Writer
Give every editing agent its own APFS `clonefile(2)` worktree (**~450 µs**, **~0 MB extra disk**):
- `git_worktree(action: "spawn", name: "<worker>", with_cache: true)`
- Readers and verifiers can stay on the main workspace; writers always get isolated worktrees.

### Step 4: Orient in 1 Call & Fan Out Parallel Checks
- Each worker starts with a single **`ctx_bundle`** call (`<2 ms`) to ingest repo state + pinned `context_paths` instead of wasting 4–5 discovery turns.
- Inside each worker, prefer native sub-ms primitives (`fs_find`, `fs_grep`, `fs_symbols`, `fs_builtin`, `git_status`, `git_diff`).
- Fan out verification in parallel:
  - Code builds/tests/linters via **`exec_batch`** and event-driven **`proc_wait(until_regex: ...)`** (never `sleep` loops).
  - Multi-page/multi-viewport web checks via **`browser_batch_run`** (1-pass screenshots, `browser_console`, `browser_network`).

### Step 5: Verify Zero Conflicts, Merge, GC & Release
1. Run the `<2 ms` conflict radar: `git_worktree(action: "conflicts")` — confirm **0 conflicts** (resolve any overlap before merging).
2. Inspect and land each worker's changes: `git_worktree(action: "diff", name: ...)` → `git_worktree(action: "merge", name: ...)`.
3. Clean up worktrees: `git_worktree(action: "gc")`.
4. Release all **`file_lease`** locks.

## Guardrails

| Anti-Pattern | Do This Instead |
|---|---|
| Two writers editing the same checkout | 1 APFS CoW worktree per writer + disjoint `file_lease` |
| 5 turns of `ls`/`find`/`cat` per worker | Pin `context_paths` in `session_policy` + 1-call `ctx_bundle` |
| `sleep` polling loops for builds/servers | `proc_wait(until_regex: ...)` + `proc_ctl` |
| Unbounded parallel Cargo/Swift builds | Cap heavy build workers to 2–3 and tune `session_policy(qos: ...)` |
| Risky refactors without rollback | `git_snapshot` before editing, `git_restore` on failure |
