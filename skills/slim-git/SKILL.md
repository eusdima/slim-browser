---
name: slim-git
description: >-
  Sub-millisecond native Git inspection, zero-pollution safety snapshots,
  zero-byte APFS clonefile(2) worktrees, and zero-push machine-to-machine
  shadow sync via `slim-git` MCP on macOS. Activate for Git status/log/diff,
  pre-refactor checkpoints, parallel worktrees, or peer syncing.
---

# Slim Git (`slim-git` MCP)

Use `slim-git` for native, sub-millisecond Git operations without spawning `git` subprocesses or duplicating gigabytes of build caches.

## 1. Sub-Millisecond Repo Inspection

Prefer native `slim-git` reads over shelling out to `git`:

| Tool | Typical Latency | Purpose |
|---|---|---|
| `git_head` | ~87 µs | Current branch, commit OID, detached state |
| `git_log` | ~115 µs | Recent commit history |
| `git_status` | ~934 µs | Dirty, staged, and untracked files |
| `git_diff` | Sub-ms | Working tree / staged diffs |
| `git_branch` / `git_commit` | Native | `list`/`create`/`switch` branches and commit changes |

## 2. Zero-Pollution Safety Checkpoints

Before risky refactors, automated codemods, or speculative edits:
1. Call `git_snapshot` to record an instant checkpoint without touching `git stash`, branches, or commit history.
2. Make edits and run tests.
3. If anything goes wrong, call `git_restore` to roll back cleanly.

## 3. Zero-Byte APFS `clonefile(2)` Worktrees (`git_worktree`)

On macOS APFS, `git_worktree` clones repositories and build caches in **~450 µs** with **~0 MB extra disk** via Copy-on-Write (`clonefile(2)`):

- **Pre-warm pool**: `git_worktree(action: "warm", with_cache: true, count: N)` — prepares ready-to-claim worktrees including `.build`, `target`, and `node_modules`.
- **Spawn isolated writer**: `git_worktree(action: "spawn", name: "<worker>", with_cache: true)` — instant isolated working copy with warm incremental builds.
- **Conflict radar (<2 ms)**: `git_worktree(action: "conflicts")` — detect overlapping file edits across active worktrees before merging.
- **Inspect & land**: `git_worktree(action: "diff", name: ...)` → `git_worktree(action: "merge", name: ...)` → `git_worktree(action: "rm", name: ...)` or `git_worktree(action: "gc")`.

## 4. Zero-Push Machine-to-Machine Shadow Sync (`git_sync`)

Sync uncommitted/WIP state directly between Macs (LAN, Tailscale, or SSH) without pushing noisy WIP branches to origin:

- Start a listener on the peer machine: `slim-git sync serve`
- Register/inspect peers: `git_sync(action: "add_peer", peer: ..., addr: ...)` / `git_sync(action: "peers")`
- Transfer & review shadow state: `git_sync(action: "push" | "pull" | "diff_peer" | "apply_peer", peer: ...)`
