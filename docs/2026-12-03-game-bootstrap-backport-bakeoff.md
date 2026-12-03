# `game-bootstrap` Wayland Backport Bake-Off Assessment

> **Date:** 2026-12-03  
> **Base commit:** `master` at `7b4a20d`  
> **Synthesis branch:** `backport/game-bootstrap-combined` (supersedes both bake-off branches; see [plans/2026-12-03-game-bootstrap-combined-backport-audit.md](plans/2026-12-03-game-bootstrap-combined-backport-audit.md))

## Overview

Two agent harnesses and model sets were given the same starting prompt against `master` (`7b4a20d`): inspect `~/projects/game-bootstrap` for recent Wayland fixes and backport what applies to `jai-wayland` in an isolated branch and worktree, loading the `jai-language` skill before reading or writing Jai code.

| Participant | Harness & Models | Branch (Tip) | Output Summary |
|---|---|---|---|
| **OpenCode** | `opencode-go/glm-5.3` (initial plan), `openai/gpt-6.1-sol` (coordinator/reviewer), `opencode/glm-5.3` and `openrouter/z-ai/glm-5.4` (7 task subagents) | `backport/game-bootstrap-wtype` (`2cfda49`) | 8 commits, 198 tests across 15 suites, headless verification only |
| **Claude** | `claude-opus-5-5` (inline executor + 1 fresh-context `claude-opus-5-5` reviewer; `claude-haiku-5-5` auxiliary) | `worktree-backport-gb-wayland-2` (`81b02e9`) | 11 commits, 183 tests across 15 suites, headless + live Hyprland `strace`/`wtype`/`ydotool` checks |

**Verdict:** **Claude (`Opus 5.5`)** won clearly on discovery breadth, architectural fit, signal-to-noise ratio, and wall-clock/turn efficiency. Its eight code commits were clean enough to cherry-pick directly as the foundation of `backport/game-bootstrap-combined`. **OpenCode's coordinator (`GPT-6.1 Sol`)** rescued a flawed initial plan produced by `GLM-5.3` and caught the input-acquisition burst gap that Claude missed, while `GLM-5.3`/`5.4` contributed two strong test techniques (`make_write_only_memfd` and valid-to-garbage-to-valid keymap recovery) alongside heavy test and documentation bloat.

---

## 1. Quality of Plans

### Claude — Strong (`A-`)

Claude split its upfront analysis into two focused documents: a 231-line evidence audit (`2026-12-03-game-bootstrap-fd-backport-audit.md`) and a 396-line 9-task implementation plan (`2026-12-03-game-bootstrap-fd-backports-plan.md`), matching the structure of the October 2026 backport round.

- **Ordering:** Put the Jai `0.2.032` `NewArray` build unblocker first (Task 1) and socketpair `SO_RCVTIMEO` hang protection second (Task 2), before touching wire or fd logic.
- **Interface design:** Specified clean, testable signatures up front. Having `parse_keymap_fd` and `parse_xkb_keymap` return `(keymap: Keymap, ok: bool, failure: string)` in `temp` storage kept logging in the two callers (which know the `wl_keyboard` id and whether the parse is initial acquisition or mid-session re-parse) and made failure messages directly assertable in unit tests.
- **Verification gates:** Planned real-keymap validation via `xkbcli compile-keymap` across four layouts (`us`, `de`, `fr(bepo)`, `us(dvorak)`) and explicit live `strace` checks on Hyprland gated on user approval before stealing focus.

### OpenCode — Flawed `GLM-5.3` Draft, Salvaged by `GPT-6.1 Sol` (`B-`)

`GLM-5.3` (`agent=plan`) wrote a single 436-line plan (`e913075`, `2026-12-02-game-bootstrap-wtype-backports-plan.md`) without a separate audit, had to be reminded mid-turn to load `jai-language`, and baked four technical errors into the task specs:

1. **False "soft RED" premise (Task 1):** Claimed tests for `mmap_fd_readonly` might pass before the fix because a short `memfd` maps as zeros within a page, overlooking that mapping zeros causes `append_feedback_format_table` to append 256 bogus entries and `parse_keymap_fd` (without Task 2) to mark the keymap valid.
2. **Broken `wl_data_device` hook assumption (Task 4):** Proposed firing a `data_device_event_handler` without noticing that `get_data_devices_info` never matched or decoded owned `wl_data_device` events at all; it passed every non-sync message raw to `route_foreign`.
3. **Duplicate EOF error logging (Task 5):** Instructed workers to add `log_error` on `wayland_receive <= 0` inside `for_expansion` and `wl_pump`, missing that `wayland_receive` (`connection.jai`) already logs EOF and socket errors once.
4. **Missed toolchain break:** Did not check example compilation on the installed Jai `0.2.032` compiler, hitting the `Simp/bitmap.jai` `initialized` rename only after Task 1 started.

When the session switched to `GPT-6.1 Sol` as build coordinator, Sol audited the plan against the repository before dispatching Task 1, caught these defects, and inserted an *"Approved execution strategy and clarifications"* override section into the plan so subagents had accurate contracts.

---

## 2. Interpretation of Assignment & `~/projects/game-bootstrap`

The prompt asked for *"recent fixes related to wayland functionality"* from `~/projects/game-bootstrap`. Since the `2026-10-26` audit, `game-bootstrap` contained three relevant Wayland sources:

1. **The `2026-11-28` `wtype` fd-desync cluster:** commits `15b620b`, `f2ad9fc`, `7b59381`, `3803d84` and `docs/plans/2026-11-28-wtype-keymap-fd-desync-design.md`.
2. **The `2026-12-01` comment and wire-hygiene pass:** commit `ed405c6` and `docs/TODO.md`.
3. **The `2026-11-27` Jai `0.2.032` update:** commit `8739ce6` (`NewArray` `initialized` → `initialize` in vendored Vulkan bindings).

OpenCode read only source (1) plus this repo's `2026-10-26` audit. Claude surveyed all three sources and scanned `jai-wayland`'s vendored protocol XML to verify which generator bugs manifested here.

| Source Item | OpenCode (`GLM` + `Sol`) | Claude (`Opus 5.5`) | Assessment |
|---|---|---|---|
| **W2 (`15b620b`, `7b59381`):** Zombies for destroyed fd-capable objects | Stored table on `WaylandSession`, but drained zombies only in `Wayland_Support.wl_route_message`; bare `for session()` loops (`hello_gl`, `hello_vulkan_dmabuf`) never drained or retired them | Stored table on `WaylandSession` and drained in both `for_expansion` and `wl_pump` | **Claude** |
| **W3/W6 (`15b620b`, `3803d84`):** Reject invalid keymaps & quote first bytes | Required `xkb_keycodes` and `xkb_symbols` sections only; empty sections still returned `valid = true` (all keys decoding to `0`) | Required both sections plus at least one key with a keysym; verified against 4 `xkbcli` layouts | **Claude** |
| **W4 (`15b620b`):** `mmap_fd_readonly` short-file refusal | Ported cleanly; caught `close(fd)` clobbering `errno()` in review | Ported cleanly (`defer close(fd)` kept `errno()` intact) | **Tie** |
| **Round 1 (`f2ad9fc`):** Owned events during input acquisition | **Caught it** (linked to Oct audit V2 invariant 8), though implemented via session callbacks | **Missed it**; saw `repeat_info` was already saved and overlooked `enter`, `modifiers`, and initial `selection` offers | **OpenCode** |
| **`ed405c6`:** `""` sent as empty string (`len=1`), null only on `@nullable` (`allow-null`), incl. `libwayland_shim` + dead untyped-`new_id` removal | **Missed** (did not inspect `ed405c6`) | **Found and ported** across `wire.jai`, `marshal.jai`, `generator.jai`, and `libwayland_shim` | **Claude** |
| **`docs/TODO.md`:** Typed `new_id` not at argument position 0 (`wp_presentation.feedback`) | **Missed** (did not inspect `docs/TODO.md`) | **Found and fixed**; verified regeneration touched only `wp_presentation.jai` and `zwp_fullscreen_shell_v1.jai` | **Claude** |
| **`8739ce6` + `jai-language` skill:** Jai `0.2.032` `initialize` rename in uncalled `Vulkan` procedures | Patched `Simp/bitmap.jai` after compile failure; **missed 52 uncalled `modules/Vulkan` sites** despite `jai-language` warning that lazy typechecking hides them | Patched `Simp/bitmap.jai`, `Vulkan/generate.jai`, and all 52 `modules/Vulkan` sites; verified with a calling probe | **Claude** |
| **Live desktop verification** | Left *"live checks pending"* despite confirming a Wayland socket and desktop tools existed | Requested user go-ahead, saved/restored clipboard, checked window PID/focus, proved 12 keymap swaps under `strace` | **Claude** |

*(Items missed by both branches and added in `backport/game-bootstrap-combined`: `discover_globals` reading into a throwaway `ReceiveBuffer`, `libwayland_shim` proxy zombies and `shim_test` build integration, pointer/touch acquisition bursts, and removing the generator's stale `// TODO(Phase 4)` destructor comment from `ed405c6`.)*

---

## 3. Quality of Work Products

### Production Jai Code

- **Claude (`A`):** Compact, idiomatic Jai (+245/-115 net hand-written lines across `modules/`, `src/`, `examples/`, and `first.jai`).
  - Keeping `drain_zombie_message` inside `modules/wayland/session.jai` preserved the layering between the GPU-free wire module and `Wayland_Support`.
  - Using `@nullable` struct-member notes emitted by `src/generator.jai` and queried at compile time via `Type_Info_Struct_Member.notes` in `modules/wayland/marshal.jai` fit the existing `#expand` / `#insert #run` marshaller cleanly without changing request call sites (`wl_data_offer_accept(..., "")` continued to send wire null).
  - **Bugs / nits found later:**
    1. `drain_zombie_message` called `close(cast(s32) event.format_table.fd)` without checking `>= 0`; a malformed fd-less zombie event pops `-1` and calls `close(-1)` (`EBADF`). OpenCode guarded `if fd >= 0 close(fd);`.
    2. `src/generator.jai` handled non-leading `new_id` on ordinary requests, but its destructor branch still skipped `new_id` fields, and requests with multiple `new_id` args were not rejected.
    3. Doc comments capitalized argument names (`FD`, `SIZE`, `SESSION`) rather than matching declared identifiers per `jai-language` conventions.

- **OpenCode (`B`):** Sound low-level defensive details (`if fd >= 0` before `close`, zero-allocation `escape_first_bytes` into `[KEYMAP_QUOTE_BUF] u8`, and leaving `wl_input_acquired = false` when `wl_acquire_input` is called with `context.wayland_session == null`), undercut by two architectural missteps:
  1. **Callback hooks on `WaylandSession`:** Adding `keyboard_event_handler` and `data_device_event_handler` broke the single-hook (`foreign_handler`) design, ignored `wl_pointer` and `wl_touch` bursts, and ran `keyboard_event_handler` *before* `wl_acquire_input` installed `kb.keymap` into `wl_keymap` (so any `KEY` event inside the acquisition burst still decoded to keysym `0`). The combined branch replaced this with data-shaped `Captured_Message` bursts replayed after keymap installation.
  2. **Misplaced zombie drain:** Implementing `wl_drain_zombie_event` in `Wayland_Support.jai` meant `dmabuf.jai` recorded zombies on `WaylandSession` that bare `wayland` sessions never drained or retired.

### Tests & Documentation

| Artifact | OpenCode (`backport/game-bootstrap-wtype`) | Claude (`worktree-backport-gb-wayland-2`) |
|---|---|---|
| Production diff (`modules/`, `src/`, `examples/`, `first.jai`, excl. generated files) | +381 / -62 lines | +245 / -115 lines |
| Test diff (`tests/`) | **+3,516 lines** (`input_test` +1,731, `router_test` +1,378) | **+891 lines** across 8 suites (`zombie_test` +332, `input_test` +154) |
| Plan / audit / execution docs | **+2,487 lines** (incl. 1,838-line / 112 KB execution log) | **+627 lines** (audit + plan) |
| `CLAUDE.md` size change (from `105,248` B on `master`) | **`130,693` B (+25.4 KB)** | **`111,824` B (+6.6 KB)** |

- **OpenCode's bloat vs. bright spots:** `GLM-5.3` and `GLM-5.4` wrote exhaustive multi-hundred-line harnesses, appended a 112 KB turn-by-turn TDD diary (`2026-12-02-game-bootstrap-wtype-backports-execution.md`), and expanded `CLAUDE.md`'s single-line architecture paragraphs by 25.4 KB. Inside that volume, however, were genuinely good tests ported into the combined branch:
  - `make_write_only_memfd` (reopening a sized `memfd` `O_WRONLY` via `/proc/self/fd/N` so `fstat` passes and `mmap(PROT_READ)` deterministically fails with `EACCES`), improving on Claude's `open("/")` directory-fd trick (which relied on the root directory's `st_size` exceeding the advertised size).
  - Keymap valid → garbage → valid recovery tests, `delete_id` arriving mid-feedback-roundtrip, and open-fd baseline checks on every fake-compositor test.

---

## 4. Cost & Time Efficiency

Metrics below are extracted directly from OpenCode's SQLite state (`~/.local/share/opencode/opencode.db`, parent session `ses_dc6a30acaffeXtPOA827DhZyO9` and its 7 child sessions) and Claude Code's session transcript (`~/.claude/projects/-home-jim-projects-jai-wayland/4b0225ae-994b-459b-85f7-d294b35addfa.jsonl`, `cost-state` delta across the bake-off window plus subagent `agent-a8e4c31c9a3a4c7df`).

### Head-to-Head Summary

| Metric | OpenCode (`GLM-5.3` + `GLM-5.4` + `GPT-6.1 Sol`) | Claude (`Opus 5.5` + `Haiku 5.5`) | OpenCode / Claude |
|---|---|---|---|
| **Total wall-clock** | **4h 59m** (`19:45` → `00:44`, incl. 2h 33m credit stall) | **1h 00m** (`08:55` → `09:55`, incl. branch closeout) | **5.0x** |
| **Active wall-clock** (excl. credit outage & 10m browser tangent) | **~2h 16m** (~136 min) | **~55m** (first prompt to final commit `81b02e9`) | **2.5x** |
| **Summed LLM inference time** | **138.7 min** (`8,323 s`) | **57.9 min** (`3,472 s`, incl. parallel review) | **2.4x** |
| **LLM API calls** | **1,087** (`167` coordinator + `920` across 7 workers) | **409** (`332` main + `77` in 1 reviewer subagent) | **2.7x** |
| **Tool calls** | **1,247** | **404** | **3.1x** |
| **Uncached input + cache-write tokens** | `2.01M` in (`0` explicit cache-write) | `0.05M` in + `1.54M` cache-write | **1.3x** |
| **Cached input tokens read** | **`203.88M`** | **`109.66M`** | **1.9x** |
| **Generated tokens (output + reasoning)** | **`920.3K`** (`449.4K` output + `471.0K` reasoning) | **`387.5K`** (incl. `164.5K` thinking) | **2.4x** |
| **Metered / API-equivalent cost** | **`$30.54` metered** + subscription legs (**`~$36–$39` API-equiv**) | Subscription / **`$40.95` API-equiv** (`cost-state` ledger) | **~0.9x–0.95x** |
| **Human steering touchpoints** | **~8–10** (skill reminder, subagent setup, local Simp approval, credit exhaustion rescue, provider swap back, branch reminder) | **3** (confirm audit+plan, approve live Hyprland focus check, keep branch) | **~3x** |

### OpenCode Per-Session Breakdown

| Role / Session | Model (`provider/id`) | Active LLM Time | Calls | Tools | Cached Read | Output + Reas. | Billed Cost |
|---|---|---|---|---|---|---|---|
| Initial Plan (`ses_dc6a30ac`) | `opencode-go/glm-5.3 [high]` | 9.6m (`575s`) | 30 | — | 2.42M | 54.0K | `$0.00` *(sub; ~$0.46 API)* |
| Coordinator (`ses_dc6a30ac`) | `openai/gpt-6.1-sol [high]` | 27.6m (`1,654s`) | 137 | 201 | 25.08M | 36.5K | `$0.00` *(sub; ~$5–$8 API)* |
| Task 1: `mmap_fd_readonly` (`ses_dc68841f`) | `opencode/glm-5.3` | 19.2m (`1,149s`) | 168 | 183 | 28.12M | 107.8K | `$3.22` |
| Task 2: keymap parse (`ses_dc671952`) | `opencode/glm-5.3` | 18.0m (`1,081s`) | 125 | 139 | 20.37M | 99.6K | `$2.43` |
| Task 3a: zombies pt. 1 (`ses_dc65efc7`) | `opencode/glm-5.3` | 18.6m (`1,115s`) | 192 | 201 | 39.82M | 101.2K | `$4.43` *(hit credit cap)* |
| Task 3b: zombies pt. 2 (`ses_dc5c201c`) | `openrouter/z-ai/glm-5.4` | 5.8m (`346s`) | 86 | 117 | 14.89M | 83.7K | `$4.44` |
| Task 4: acquisition (`ses_dc5baa88`) | `openrouter/z-ai/glm-5.4` | 14.3m (`858s`) | 156 | 183 | 40.62M | **302.5K** | **`$12.15`** |
| Task 5: `drain=true` (`ses_dc5ab183`) | `opencode/glm-5.3` | 17.1m (`1,024s`) | 153 | 160 | 26.15M | 85.4K | `$3.03` |
| Task 6: docs closeout (`ses_dc59a3d4`) | `opencode/glm-5.3` | 8.7m (`522s`) | 40 | 63 | 6.40M | 49.8K | `$0.85` |
| **Total** | | **138.7m** | **1,087** | **1,247** | **203.88M** | **920.3K** | **`$30.54` metered** |

### Efficiency Takeaways

1. **Lower per-token rates were erased by multi-agent churn and verbosity:** `GLM-5.3` (`~$0.60/$1.88` per MTok, `$0.11` cache read) and OpenRouter `GLM-5.4` (`$1.40/$4.40` per MTok, `$0.26` cache read) are far cheaper per token than `Opus 5.5`, yet OpenCode ended up within ~10% of Claude's total API-equivalent cost (`~$36–$39` vs `$40.95`) while taking **2.5x the active time** and **2.7x the turns**. Each worker re-loaded skills, re-read large files (`Wayland_Support.jai`, `CLAUDE.md`), wrote multi-hundred-line execution logs, and went through coordinator review/revision loops.
2. **Single-task runaway on `GLM-5.4`:** Task 4 (`ses_dc5baa88`) generated `205.1K` output tokens and `97.4K` reasoning tokens (`$12.15` in 14.3 minutes, ~30% of Claude's entire run cost) to produce 1,391 lines of `input_test.jai` and 458 lines of execution-record prose for a callback design that the synthesis branch replaced.
3. **Inline execution + single end-of-branch review scaled better for sequential wire work:** `Opus 5.5` kept warm prompt cache across all nine tasks in one worktree (compacting cleanly 3 times), overlapped its single fresh-context reviewer subagent (`77` calls) with live Hyprland verification, required minimal human steering, and delivered wider coverage in under an hour.
