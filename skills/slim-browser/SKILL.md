---
name: slim-browser
description: >-
  Fast, token-efficient web browsing, scraping, UI verification, and workflow
  automation via the `slim` / `slim-browser` MCP server on macOS. Activate when
  fetching pages, inspecting DOM/visual layouts, running multi-step browser
  flows, capturing screenshots/PDFs, or debugging console/network traffic.
---

# Slim Browser (`slim` / `slim-browser` MCP)

Use `slim-browser` for low-latency, low-token web automation with automatic 3-tier routing on macOS.

## 1. 3-Tier Auto-Routing

`slim-browser` escalates automatically (or accepts an explicit `tier` override):

| Tier | Engine | Best For |
|---|---|---|
| **T0** | Native HTTP/3 + ARM64 NEON | Static HTML, docs, APIs, RSS/JSON (fastest, zero JS overhead) |
| **T1** | Lightpanda (headless V8) | JS-rendered pages & SPAs without full GPU/WebKit overhead |
| **T2** | Native `WKWebView` | Full rendering, screenshots, PDFs, authenticated cookies, human takeover |

Start at the default auto-routed tier; only force `T2` when you need rendered pixels, PDFs, or interactive login.

## 2. Token-Saving Workflow

Avoid dumping raw HTML or repeating round-trip click/read loops:

1. **Open**: `browser_open` (single URL) or `browser_batch_open` (fan out multiple URLs in parallel).
2. **Locate cheaply**:
   - `browser_inspect` — compact structural summary of the active page.
   - `browser_find` — targeted lookup using `region`, `color`, or `anyWords` instead of reading the whole DOM.
3. **Execute in 1 call (`browser_run`)**: Chain multi-step actions (navigate, click, type, wait, scroll) in a single MCP round-trip, including:
   - **1-pass screenshots**: capture mobile & desktop views in HEIC, JPEG, or PNG in the same run.
   - **Vector PDFs**: export clean vector `pdf` output.
   - **Authenticated downloads**: `download` using the active session's cookies.
   - **Variable extraction**: `extract` values into `{{var}}` and interpolate them into later steps.
4. **Parallelize (`browser_batch_run`)**: Run scripts concurrently across multiple URLs or tabs in one call.

## 3. Memory, Search & Debugging

- **FTS5 Prose Search (`browser_search`)**: Full-text search across already-fetched/open page prose without re-fetching or flooding context.
- **Agent Workflow Memory (`browser_recipe`)**: Save, match, and replay proven multi-step flows (`save` / `match` / `run`) so recurring site tasks stay deterministic and fast.
- **DevTools (`browser_console`, `browser_network`)**: Inspect console errors, warnings, and network requests/responses directly when verifying web apps or diagnosing failures.

## 4. Human Takeover & Verification Gates

- Call `browser_request_human_intervention` whenever a flow hits **login, 2FA, OAuth consent, or any CAPTCHA / anti-bot verification gate**.
- Never attempt to bypass or solve CAPTCHAs or verification gates programmatically; hand control to the user in the native `SlimBrowser.app` window and resume after they complete it.

## 5. Session Hygiene

- Use `browser_prewarm` before latency-sensitive UI sweeps.
- Manage tabs with `browser_tabs`, `browser_hibernate` (free RAM on idle tabs), `browser_close`, and `browser_stats`.
