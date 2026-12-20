---
name: slim-term
description: >-
  Sub-millisecond codebase orientation, indexed search, zero-fork file
  builtins, parallel command execution, event-driven process waiting, session
  sandboxing, and file leases via `slim-term` MCP on macOS Apple Silicon.
  Activate for repo exploration, builds, tests, background processes, and
  multi-agent coordination.
---

# Slim Term (`slim-term` MCP)

Use `slim-term` to collapse multi-turn repo discovery into single millisecond calls and run safe, parallel shell workloads on Apple Silicon.

## 1. One-Call Orientation (`ctx_bundle`)

Replace 4–5 sequential discovery turns (`ls`, `git status`, `find`, `cat README`) with **one `ctx_bundle` call** (`<2 ms`):
- Returns repo layout, key metadata, and automatically injects pinned `context_paths` configured in `session_policy`.
- Always start unfamiliar tasks with `ctx_bundle` before issuing separate searches.

## 2. Sub-Millisecond Native Primitives

Skip shell forks and Python probes when a native `slim-term` primitive answers directly:

| Tool | Mechanism | Typical Latency | Use For |
|---|---|---|---|
| `fs_find` | `frizbee` fuzzy path index | ~51 µs | Finding files by partial/fuzzy name |
| `fs_grep` | Trigram content index | ~167 µs | Regex/literal code search across repo |
| `fs_symbols` | Indexed symbol table | ~94 µs | Jumping straight to symbol definitions |
| `fs_builtin` | Tier 0 zero-fork (`ls`/`cat`/`wc`/`stat`) | ~100 µs | Quick reads & metadata without spawning a shell |

## 3. Parallel Execution & Event-Driven Waiting

- **Parallel commands (`exec_batch`)**: Run independent build, lint, test, or inspection commands concurrently in a single call instead of chaining serially through `exec_run`.
- **No `sleep` polling (`proc_wait`)**: For dev servers, watchers, or long builds, start in background and wait with `proc_wait(until_regex: ...)` so you wake immediately when the ready pattern or error appears.
- **Job control (`proc_ctl`)**: Inspect or manage background jobs via `status`, `stdin`, `signal`, `kill`, or `tail` (with cursor).

## 4. Guardrails, QoS & Multi-Agent Leases

- **Session sandboxing (`session_policy`)**:
  - Restrict writable paths with `write_roots` (folder jails).
  - Block destructive or unwanted commands with `deny_cmds`.
  - Pin always-relevant docs/specs in `context_paths` so `ctx_bundle` injects them automatically.
  - Tune Apple Silicon scheduling via `qos` (keep heavy background jobs off interactive P-cores when needed).
- **Concurrent edit safety (`file_lease`)**:
  - Acquire disjoint `file_lease` locks (`<10 µs`) before parallel agents edit files, and release them immediately after merging/finishing.
