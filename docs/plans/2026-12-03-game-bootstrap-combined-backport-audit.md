# game-bootstrap → jai-wayland: the combined backport audit

> 2026-12-03, against master `7b4a20d`, for branch `backport/game-bootstrap-combined`.
> **Merged** the same day: master fast-forwarded to `d09053f` and was pushed. The combined
> branch and both source branches were deleted after the merge (A's tip `81b02e9`, B's
> `2cfda49`). Neither source branch was ever pushed, so their commits are unreferenced and
> can be recovered by hash only until a `git gc` prunes them.
> Two agents back-ported game-bootstrap's 2026-11-28 Wayland fixes independently:
> branch A, `worktree-backport-gb-wayland-2` (12 commits, 183 tests in 15 suites, live-checked),
> and branch B, `backport/game-bootstrap-wtype` (8 commits, 198 tests in 15 suites, no live
> checks). Neither is complete. This audit rules, item by item, what the combined branch takes
> from each, and adds what both missed. The plan that executes it is
> `2026-12-03-game-bootstrap-combined-backport-plan.md`.
>
> Sources, all read at the commit: game-bootstrap `15b620b`, `f2ad9fc`, `7b59381`, `3803d84`
> (its design record is `docs/plans/2026-11-28-wtype-keymap-fd-desync-design.md` there),
> `8739ce6`, `ed405c6` and `docs/TODO.md`; both branches' diffs against master; this repo's
> 2026-10-26 audit (its deferred list and V2 invariants). `git log --since=2026-10-26` in
> game-bootstrap shows no other commit touching its Wayland stack or wire module.

## What game-bootstrap fixed

`wtype -k F1` quit the game. Incoming fds ride a FIFO (`ReceiveBuffer.in_fds`) apart from the
message bytes, and only decoding a message pops its fds. A roundtrip that consumed a dmabuf
feedback's `FORMAT_TABLE` without decoding it left that fd at the head of the FIFO, so every
later fd consumer read its predecessor's file: wtype's keymap mapped a format table, and the
restored keymap mapped wtype's and decoded F1 as Escape.

The fixes, in its own numbering: every roundtrip routes what it does not own (W1); a destroyed
object whose events carry fds is a "zombie" until `wl_display.delete_id` (W2); a keymap that
fails turns keysym decode off (W3); an fd shorter than its advertised size is refused before
mapping (W4); the dmabuf modifier's high word (W5); the fd in key traces (W6). Two review rounds
added: every owned keyboard event reaches its handler, the zombie table evicts oldest-first, and
more tests. `3803d84` added the first-bytes quote in the keymap error and a receive timeout in the
test harness. `8739ce6` is the Jai 0.2.032 `NewArray` rename in vendored Vulkan. `ed405c6`, a
comment pass, carried wire fixes: `""` as a real empty string, null only for `allow-null`
arguments, and dead code removed. `docs/TODO.md` records the generator writing every typed
`new_id` first.

## Ledger

One row per bullet of each source commit and per relevant `docs/TODO.md` entry. "Here" is
master `7b4a20d`. Rulings: **A**, **B**, **combined**, **new** (neither branch has it), or
**n/a**.

### `15b620b` (the wtype fix)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| Roundtrips route foreign messages (W1) | done 2026-10-26 (`route_foreign`) | untouched | untouched | n/a: already here |
| Zombies (W2) | missing; the router's comment says so | table in the session; drained in both readers of the session buffer (`for session()` and `wl_pump`) | table in the session; drained in `Wayland_Support`'s router only | combined: A's placement, because the feedback helpers that destroy the object run in bare sessions too (`hello_gl`, `hello_vulkan_dmabuf`) and those have no router; plus four of B's tests |
| A failed keymap turns decode off (W3) | the turn-off exists, the failure is never detected | needs both sections and at least one key with a keysym; the cause is returned to the caller, who logs it with the keyboard id | needs both sections; `parse_keymap_fd` logs | combined: A's code (a keymap that yields no keysym decodes every key as 0, so calling it valid hides the failure; a returned cause is testable without a logger); plus B's recovery tests and a repeatable real-layout test |
| `mmap_fd_readonly` (W4) | missing; `append_feedback_format_table` fails silently | same helper; callers log the three causes apart | same helper; "the fd FIFO may have slipped" wording | combined: A's code; B's write-only memfd for the mmap-failure tests (A's directory fd depends on `/` reporting a nonzero size) |
| Modifier high word (W5) | done 2026-10-26 (`make_drm_modifier`) | untouched | untouched | n/a |
| Key traces print the fd (W6) | done | untouched | untouched | n/a |
| Headless fake-compositor tests, mutation-checked | per-suite socketpair tests | 6 zombie tests, fd and keymap tests | 12 router tests, more fd and keymap tests | combined: see each row |

### `f2ad9fc` (review round 1)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| Feedback roundtrips drain through the session (error logged, ping answered) | done: `collect_dmabuf_feedback` is a `for session()` loop | untouched | untouched | n/a |
| Every owned keyboard event reaches its handler | `repeat_info` kept; `enter`, `modifiers`, `key` dropped during acquisition | not done (missed) | done, through two new callback hooks on `WaylandSession` | new: data-shaped (section "The acquisition burst"); B's tests adapted |
| Tests: fd FIFO drained and open-fd count at baseline | partly | FIFO and EOF asserts | baseline in every fake-session test | combined: new tests assert both |
| Tests: full zombie table; `delete_id` during a feedback roundtrip | none | full table | both | combined: B's `delete_id`-during-roundtrip test is ported |

### `7b59381` (review round 2)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| Retiring a zombie shifts down (slot 0 stays the oldest) | n/a | done, tested | done, tested | A: it comes with A's table |
| `discover_globals` named as the one roundtrip outside the routing rule | it reads into a throwaway buffer | untouched; commit `38100f8` wrongly claims the session buffer is the only reader | documented as the exception | new: fixed instead of documented (section "Missed by both") |
| Tests: feedback events after the sync in the same read; connection lost mid-roundtrip | none | both | both | A: its versions arrive with the zombie commit |

### `3803d84` (bake-off additions)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| Output modes arriving during a roundtrip are applied | n/a: `wl_output_cap` runs its own `get_screens_info` roundtrip | - | - | n/a |
| The keymap error quotes the keymap's first bytes | missing | `keymap_text_start`, in the returned cause | `escape_first_bytes` into a stack buffer, logged | A: same output, and it arrives with A's keymap commit |
| The fake compositor cannot hang the suite (2 s receive timeout) | missing | a shared fixture and a test of it | inline, on both socket ends | A: one fixture file; new tests also set it on the server end when they read requests back, and assert the session did not lose its connection (B's practice) |
| A key held across a keymap change can stick | present | recorded | recorded | out of scope (below) |

### `8739ce6` (Jai 0.2.032)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| Vendored Vulkan passes `NewArray`'s renamed `initialize` | 52 stale calls in `modules/Vulkan`; nothing calls them, so the build is clean | renamed, proven with a probe | not done | A |
| Vendored Simp `bitmap.jai`, same rename | four examples fail to compile | renamed | renamed | A: one commit covers both |
| Version stamp | says 0.2.030 | 0.2.032 in `CLAUDE.md`, `README.md`, `build.sh` | left at 0.2.030 | A's values, written in the docs task |

### `ed405c6` (comment pass, wire-module changes only)

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| By-type `wl_registry_bind` calls the explicit overload | done 2026-10-26 | - | - | n/a |
| `wayland_receive` closes overflowing fds and fails on `MSG_CTRUNC` | done (d18d004) | - | - | n/a |
| `""` is an empty string; null only where the protocol allows it | `""` goes out as null | done: `write_nullable_string`, `@nullable` note, the shim's marshaller | not done | A |
| Guards are `fatal_error`, not `assert` | done differently: logged refusals, no asserts in `modules/wayland` | - | - | n/a |
| `is_fd_type` / `is_fixed_type` compare type identity | shape-and-name checks | left alone | left alone | n/a: hygiene, no defect |
| Dead code: `xkb.jai`, `pick_format*`, `wayland_send_receive` | `xkb.jai` is this repo's keymap parser; the other two are public helpers that take the caller's buffer | kept | kept | n/a: a library keeps its API |
| Dead code: the self-draining feedback collectors | none here | - | - | n/a |
| Dead code: `discover_globals` | used by `init_wayland_session` and `hello_globals` | kept | kept | new: kept and fixed |
| The generator's unreachable untyped-`new_id` branch | present, with the old string rule | deleted | untouched | A: part of the `""` commit |
| The generator stops emitting `// TODO(Phase 4): destroy_proxy(self);` | emitted into 154 generated files; interface structs have carried only an id since Phase 4 | untouched | untouched | new: remove it and regenerate, in its own commit |

### `docs/TODO.md`

| Item | Here | A | B | Ruling |
|---|---|---|---|---|
| A typed `new_id` is always written first | same bug: `wp_presentation.feedback` and `zwp_fullscreen_shell_v1.present_surface_for_mode` are malformed; nothing calls them | a non-leading typed `new_id` rides the args struct at its XML position | not done | A, plus a new task for the two shapes A's code still gets wrong |
| `first.jai` loses a `print` before `exit(1)` | the failing paths here use `log_error` or `compiler_report`; three `print(...workspace creation failed...); return;` paths end the build with exit 0 | - | - | out of scope: not Wayland; noted below |
| HUD rebuild, `slang_support` entries | n/a: no such code here | - | - | n/a |

### Items only one branch raised

| Item | A | B | Ruling |
|---|---|---|---|
| `wayland_send(drain=true)` removed | removed; no test (the compiler rejects a caller) | removed; a test that a send leaves pending traffic; a comment in `hello_window` saying why no drain is needed | combined: A's commit, reworded (its message claims the session buffer is the only reader of the socket, false until `discover_globals` is fixed), with B's comment. B's test is not ported: it pins the absence of code that no longer exists |
| `wl_acquire_input` with no session | crashes after logging (master's behaviour) | logs, acquires nothing, and a later call can acquire | B, adapted, inside the acquisition task |
| Connection-loss tests (one error, drains inert afterwards) | none | three, pinning behaviour that already existed | B: two are ported (`for session()` and `wl_pump`); the receive-error variant repeats `wire_test` |
| `CLAUDE.md` | 105 KB to 112 KB | 105 KB to 131 KB, and it rewrote the "no inversion of control" sentence | neither text is carried over; the docs task writes it once, lean, with that sentence unchanged in meaning |

## The acquisition burst (Jim's decision a)

`get_keyboards_info` consumes its keyboard's `enter`, `modifiers` and `key` events without
acting on them; `get_pointers_info`, `get_touch_info` and `get_data_devices_info` send the
events of the objects they are creating to `route_foreign`, where the router cannot match them
because the object is in no array until the call returns. So keyboard focus can read false
until a refocus, the pointer position is unknown until the first motion, and the selection the
compositor announces during acquisition is lost, so a paste finds nothing until the selection
changes. This is V2 invariant 8 of the October audit.

**Shape: the drain returns its burst as data, and the caller replays it.** Each `get_*_info`
copies every message addressed to an object it created into that object's record
(`Keyboard_Info.burst`, `Pointer_Info.burst`, `Touch_Info.burst`, `Data_Device_Info.burst`), as
a `Captured_Message`: object id, opcode, and an owned copy of the payload. After the call
returns, `wl_acquire_input` stores the records, installs the keymap, and passes each captured
message to `wl_route_message`, the router the pump already uses, which now matches the object
and decodes it through the existing handlers. `foreign_handler` stays the session's only hook.

- **Raw messages, not decoded events.** A decoded event borrows from the receive buffer and
  from temporary storage (strings, arrays, object pointers), so storing one past the drain
  would dangle. A raw copy is decoded at replay time exactly as the pump decodes a live message.
- **No fd is ever captured.** An fd leaves the FIFO when its message is decoded, so an
  fd-bearing event must be decoded inside the drain. The only one in these bursts is
  `wl_keyboard.keymap`, which `get_keyboards_info` already parses and closes on arrival; it is
  not captured. No pointer, touch, data-device or data-offer event carries an fd.
- **The data-offer pitfall.** `wl_data_device.data_offer` introduces a server-allocated
  `wl_data_offer`, whose `offer` (MIME type) events follow in the same burst, before
  `selection`. With replay after the drain, the router does not know the offer during the
  drain and would drop those events. So the data-device drain reads the new id out of every
  `data_offer` it captures, and captures the messages addressed to those offer ids too, into
  the introducing device's burst, in arrival order. Replay then delivers `data_offer`, the
  offer's MIME events and `selection` in the original order, and the handler tracks the offer
  before its MIME events arrive.
- **Keys decode with the keymap.** Replay runs after `wl_acquire_input` installs the keymap,
  so a `key` in the burst gets its keysym. B's hook ran before the keymap existed and decoded
  keysym 0.
- **Touch is included** for the same reason as the pointer, at the cost of a few lines: the
  invariant then holds for all four acquisition drains.

A bare session gets the same records and can decode a captured message with the existing
`get_keyboard_event` family through `captured_header`. The raw examples do not use their bursts
and free them.

**What live checks can show.** A compositor sends `wl_keyboard.enter` and the selection when
the surface gains focus, which for a Simp program is normally after its first commit, later
than the acquisition. Then the burst holds only the keymap and `repeat_info`, and master
already works. The fix matters when input is acquired after the window is mapped and focused.
`wl_acquire_input`'s log line reports how many burst events it replayed, so each live run
records which case it was. The headless tests are the proof of the fix; the live runs prove no
regression.

## Missed by both branches

1. **`discover_globals` discards what it reads.** Both overloads (`modules/wayland/registry.jai`)
   read the socket into a local `ReceiveBuffer` and drop it on return. After the sync's `done`
   the compositor sends `wl_display.delete_id` for the callback, on every connection; a registry
   event can follow too. If a read ends partway through one of those, the rest lands at the head
   of `session.recv` and is parsed as a header. Fix: one implementation that reads into the
   caller's buffer and stops at the sync's `done`, leaving what follows buffered; the session
   overload passes `session.recv`. It also reports a lost connection and a `wl_display.error`
   instead of returning a short list.
2. **The pointer and touch bursts** (above). The October audit names the pointer `enter`.
3. **Generator shapes A's fix still gets wrong.** A destructor with a non-leading typed
   `new_id`, and a request with two `new_id` arguments, would send a struct field that is never
   filled, as 0. No vendored protocol has either. Fix: all three request kinds fill a carried
   `new_id` the same way, which covers the destructor; a request with more than one `new_id`
   cannot be expressed by a signature with one `new_id` parameter, so the generator refuses it
   with an error naming the request, and `generate_main` stops before writing any file.
4. **The libwayland shim strands and leaks fds** (`modules/libwayland_shim/queues.jai`). It only
   backs the unused `hello_vkwl_swapchain` path. Two defects:
   - `demux_buffer` takes an event's fd count from its proxy's interface. For a proxy the ICD
     has destroyed it finds none and assumes 0, so the event's fds stay in `in_fds` and every
     later fd-bearing event gets its predecessor's. Mesa's WSI creates and destroys
     `zwp_linux_dmabuf_feedback_v1` objects, whose `format_table` carries an fd.
   - `decode_and_dispatch` skips an event whose proxy is gone or has no listener and frees the
     fd array without closing the fds.

   Fix, as libwayland does it: destroying a client-allocated proxy whose interface has an
   fd-carrying event leaves a zombie (id and interface) until `wl_display.delete_id`;
   `demux_buffer` uses the zombie's interface to pop the right number of fds and closes them;
   an undelivered event's fds are closed at dispatch. A `delete_id` that arrives while the
   proxy is still live marks it, and destroying a marked proxy leaves no zombie (libwayland's
   `WL_PROXY_FLAG_ID_DELETED`); without that, every such zombie would outlive its id. An event
   for an id with neither a proxy nor a zombie is dropped without an error: only fd-less
   interfaces get there legitimately, as a late `wl_buffer.release` does. Server-allocated ids
   get no zombie: the compositor sends no `delete_id` for them, and no vendored interface
   created by an event carries fds in its own events.
5. **The shim's three test programs are outside `./build.sh`.** They are compiled by hand
   (`jai-linux tests/shim_*_test.jai`). A `shim_test` target puts them in the gate; a probe on
   a scratch worktree showed the three build and pass through `build_and_run_test` unchanged.
6. **`keymap` validity against real layouts is not repeatable.** A checked four `xkbcli`
   layouts by hand with a scratch program. A test that runs `xkbcli compile-keymap` for eleven
   layouts and SKIPs loudly without `xkbcli` keeps the check in `xkb_test`.
7. **`get_default_dmabuf_feedback`'s zombie is untested in A** (its tests use the surface
   variant), so deleting that `note_zombie` call fails nothing. B has the test; it is ported.
8. **The stale destructor TODO** in 154 generated files (ledger, `ed405c6`).
9. **A's comments name arguments in capitals** (`FD`, `SIZE`, `SESSION`), the Emacs Lisp
   convention. This repo's Jai comments name them as declared. The docs task normalises the
   comments the cherry-picks bring in.

A's unrecorded review findings are covered: the false claim in `38100f8` (reworded, and made
true by item 1), the shim (item 4), the generator (item 3), and the ragged comment wrap in
`wl_route_message`'s header (rewrapped in the zombie task).

## Out of scope

Known in both branches and in game-bootstrap, and not requested:

- **A key held across a keymap change can stick.** Press and release each decode through the
  keymap current at the time. The fix (remember the decoded key at press) changes behaviour on
  both backends; game-bootstrap recorded it unfixed too.
- **`collect_dmabuf_feedback` appends a second parameter set** arriving within one roundtrip
  instead of replacing the first. Unlikely for a transient feedback; the fix belongs with V2's
  persistent feedback objects.
- **`create_window_wayland` drops a `close`** for the new window that arrives before its first
  configure. No fd is involved; it is window-lifecycle work.
- **`wl_keyboards[0].keymap` goes stale** after a mid-session `keymap`; only `wl_keymap` is
  updated. Nothing reads the record's copy after acquisition.

Found while auditing, also left alone:

- The raw examples (`hello_window`, `hello_gl`, `hello_vulkan_dmabuf`) run bare sessions whose
  loops skip unowned messages, and `hello_window` / `hello_gl` leak a mid-session keymap fd.
  `CLAUDE.md` documents both. The session-level zombie drain does cover the feedbacks they
  destroy.
- A zombie the full table forgot (32 destroys unanswered), and a destroyed object of a kind the
  table does not record, still strand an fd. V2 invariant 2 (a per-object interface registry)
  remains open.
- `first.jai`'s three "workspace creation failed" paths print and return, so the build exits 0.
- The shim's long-lived batch stays poisoned after one overflow (October deferred list).

## What happens to the branches' own documents

Not carried over: A's audit and plan (`2026-12-03-game-bootstrap-fd-backport-audit.md`,
`...-fd-backports-plan.md`), B's plan and execution record
(`2026-12-02-game-bootstrap-wtype-backports-plan.md`, `...-execution.md`), and the Status
section B appended to the October audit. This audit supersedes them, and the rulings above
record what was taken from each. The October audit gets one short status note (plan, docs
task): which deferred items and which V2 invariants this round closed.

For the record, since the branches will be deleted: A's code was live-checked on 2026-12-03 on
the desktop (RX 7900 GRE, Hyprland 0.56.2): `hello_clipboard` under `strace` through three
rounds of `wtype -k F1`, `wtype a` and `ydotool key 30:1 30:0`, with all 12 mid-session keymaps
valid and each keymap `mmap` using the fd its `recvmsg` had just delivered; clipboard copy and
paste; `hello_window` quit by `ydotool`; `hello_vulkan_dmabuf` for 300 frames; `hello_simp`,
`skeletal_animation` and `getrect_example` rendering and closing. Those checks are repeated on
the combined branch, because the acquisition path they exercise changes.

## Status

To be filled by the executor.

| Plan task | Commit | Proof (tests, mutation checks) |
|---|---|---|
| 1 | `3e7ac0c` `911edaf` `7ca18c8` `febf017` `19f02ef` `098bcd7` `6702bdc` `ab7b339` (A's eight, picked without conflict; `38100f8` reworded) | 15 suites, 181 PASS, all exit 0; `compile_only` `simp_example` `invaders` `hello_vulkan_dmabuf` `hello_shim_registry` exit 0. Mutations: size check removed → `test_mmap_fd_readonly_refuses_short_file`; keysym-less keymap accepted → `test_parse_rejects_keymap_without_keysyms`; iterator zombie drain removed → `test_feedback_zombie_closes_late_format_table`; `new_id_in_args_struct` false, regenerated → `test_generate_request_args_new_id_not_first` and `test_presentation_feedback_wire_order`; `write_string("")` length 0 → `test_marshal_string_empty`; no `initialized =` left in `modules/Vulkan` or `modules/Simp` |
| 2 | `aa75dbd` | A's `81b02e9` applied (tests plus two comments); `tests/fixtures/write_only_memfd.jai` replaces the `/` fd in both tests, which now also assert `errno=13`. `dmabuf_test` 7, `input_test` 9 PASS. Mutation: the mmap-branch `log_error` suppressed → `test_format_table_mmap_failure_is_an_error` (a whole-branch silent return trips the earlier short-file test first) |
| 3 | `96e6923` | No production change needed: `test_keyboards_info_valid_garbage_valid_recovers` (three keymaps in one acquisition), `test_pump_keymap_garbage_turns_decode_off_and_recovers`, `test_pump_keymap_one_nul_byte_is_an_error`, `test_parse_accepts_real_layouts` (all eleven layouts compiled by `xkbcli` 1.13.2 and parsed; no SKIP). `input_test` 12, `xkb_test` 9 PASS. Mutation: a keymap without `xkb_keycodes` accepted → `test_pump_garbage_keymap_is_an_error` fails first; with it and the acquisition test skipped, `test_pump_keymap_garbage_turns_decode_off_and_recovers` fails on its own |
| 4 | `3c44061` | `zombie_test` renamed `session_test`. RED: `test_zombie_format_table_without_fd_is_one_pop_error` (the iterator's drain called `close(-1)`, seen as errno `EBADF`). GREEN: `drain_zombie_message` closes only fds `>= 0`. Added: `test_zombie_nonfd_event_leaves_fifo_alone`, `test_live_keymap_after_zombie_event_gets_own_fd`, `test_zombie_data_source_send_without_fd_is_one_pop_error` (from the fresh review), `test_delete_id_during_feedback_roundtrip` (B's shape: an earlier zombie retired mid-roundtrip), `test_iterator_eof_logged_once_and_idempotent`, `test_pump_eof_logged_once_and_idempotent`, each through the iterator and the pump where both apply; `test_default_feedback_destroy_records_zombie` in `dmabuf_test`. `session_test` 13, `dmabuf_test` 8, `input_test` 12 PASS. Mutations: `DATA_SOURCE` guard reverted → the data-source no-fd test; `note_zombie` dropped from `get_default_dmabuf_feedback` → `test_default_feedback_destroy_records_zombie`; the pump's zombie drain removed → `test_data_source_zombie_closes_late_send` (and, with it skipped, the pump half of the live-keymap test) |
| 5 | `e498a9c` | RED: `test_generate_destructor_new_id_not_first` (the destructor branch skipped its carried `new_id`, so the field stayed 0) and, with that one skipped, `test_request_shape_error_two_new_ids` (a stub refusing nothing). GREEN: one args initializer for every request shape; `request_shape_error` refuses a request with more than one `new_id`, `generate_request` logs it and leaves the request out, and `generate_main` walks every request and stops before writing a file. `./build.sh - generate` changes no file. `gen_test` 41, `compile_test` 11, `marshal_test` 13 PASS. Mutations: a second `new_id` added by hand to `presentation-time.xml` → `generate` exits 1 naming `wp_presentation.feedback`, no file written; the initializer skipping a carried `new_id` → `test_generate_request_new_id_not_first`, `marshal_test`'s new-id-second test, and (the earlier test skipped) the destructor test. The fresh review's four minors were fixed in the task (message wording, `generate_request`'s doc comment, the vendored-shapes test now generating each shape) |
| 6 | `b1d019c` | RED: `registry_test` and `session_test` did not compile (no buffer parameter); binding the old single return for one run, `test_session_discover_globals_keeps_trailing_message` failed ("discovery kept 2 globals": the old loop drained the whole read, so the trailing global became a discovery global). GREEN: one `discover_globals(conn, recv, globals) -> registry_id, ok` that returns on its sync's `done`, leaving every later byte in the caller's buffer, and fails on a closed connection or `wl_display.error`; the session overload passes the session's buffer and globals and marks the connection lost on failure; `init_wayland_session` fails on it; `hello_globals` passes its own buffer; `hello_window`'s plain send carries B's comment. `registry_test` 5, `session_test` 14, `wire_test` 35, `compile_test` 11 PASS; `hello_globals`, `hello_window`, `hello_shim_registry` compile. Mutation: consuming on after `done` until the buffer is empty → `test_discover_globals_leaves_later_bytes_buffered` (the `delete_id` is gone) and the session test (the trailing global seen 0 times) |
| 7 | `4358d6f` | RED: `input_test` did not compile (no `burst`, no `Captured_Message`). GREEN: `Captured_Message`, `capture_message` (payload on the list's allocator), `captured_header`, `free_captured_messages` in `session.jai`; a `burst` on `Keyboard_Info`, `Pointer_Info`, `Touch_Info` and `Data_Device_Info`. The keyboard drain still decodes `keymap` (its fd) and never captures it, and captures every other keyboard event; the pointer and touch drains capture their objects' events; the data-device drain records each `data_offer`'s new id and captures that offer's events into the introducing device's burst. `hello_window`, `hello_gl`, `dump_keymap` free the bursts they do not use. Tests: `test_captured_message_round_trips` (with a counting allocator), `test_keyboards_info_captures_burst`, `test_pointers_info_captures_burst`, `test_touch_info_captures_burst`, `test_data_devices_info_captures_offer_events` (two seats). `input_test` 17, `session_test` 14, `dmabuf_test` 8 PASS; the three examples and `hello_simp` compile. Mutations: `keymap` captured and not decoded → the FIFO-drained assert in the keyboard test; offer ids not recorded → the burst count; the payload on the context's allocator → the counting allocator's live count; every offer event to the first device → the first device's burst count. The fresh review's Important finding (no fd baseline in three tests) and its four minors were fixed in the task |
| 8 | 945437e (and 87a0cd1) | RED: `test_acquire_input_replays_burst` failed at its first burst assert (keyboard focus not applied). GREEN: `wl_acquire_input` installs the keymap, replays each keyboard's burst, then acquires and replays pointers, touch devices and data devices in turn, each burst before the next drain, through the new `wl_replay_burst` (`wl_route_message` per message, an unrouted one a logged error, the burst freed); the direct `wl_set_repeat_info` call goes, since the replayed `repeat_info` reaches it; the closing log counts the replayed events. `wl_install_foreign_router` returns false with no session, and `wl_acquire_input` then returns before setting `wl_input_acquired`, so a later call acquires. Tests (fake compositor, receive timeouts, fd baselines): `test_acquire_input_replays_burst` (focus, a key decoded through the burst's Caps Lock, repeat 30/400, pointer enter, the selection offer with its best mime, a live `modifiers` in the pointer drain and a live `motion` in the data-device drain left as the final state, nine requests in order, `replayed 9`), `test_acquire_input_replaced_and_cleared_selection` (OFFER_B adopted with `UTF8_STRING` and OFFER_A destroyed on the wire; a null selection clears it), `test_acquire_input_without_session_acquires_later`. `input_test` 20, `registry_test` 5, `session_test` 14, `pacing_test` 3, `syncobj_test` 11, `gl_picker_test` 1 PASS; `hello_simp` and `hello_clipboard` compile with no warnings. Mutations: keymap installed after the keyboard replay → the key decodes to keysym 0; data-device replay skipped → offer untracked; every replay after the last drain → the burst's modifiers win; pointer replay after the data-device drain → the enter lands after the motion; `=` for `+=` in the count → `replayed 4`; acquired flag set before the session guard → the no-session test. The fresh review found nothing Critical or Important; its minors were fixed in the task except a multi-seat replay test. Its outside finding, `discover_globals`'s missing-return warning from row 6, is fixed in 87a0cd1 |
| 9 | 0e08ef1 | RED: the generator test's destructor assertion, inverted to `!contains(result, "TODO")`, failed. GREEN: the line emitting `// TODO(Phase 4): destroy_proxy(self);` is gone; `./build.sh - generate` changed 154 files, 156 deletions (one per destructor) and nothing else, the deleted TODO the only distinct line. `gen_test` 41, `compile_test` 11, `marshal_test` 13 PASS |
| 10 | 665d21b | `./build.sh - shim_test` builds and runs `tests/shim_marshal_test.jai`, `shim_list_test.jai` and `shim_dispatch_test.jai` (default import path, `build_tests`), unchanged apart from their headers, which name the target and drop their plan-task tags; `shim_test` joins the unknown-argument list. Three ALL PASS lines, exit 0. A planted `assert(false)` at the top of the first program's `main` exits 1 and stops the build there |
| 11 | 421ae24 | RED: `shim_dispatch_test` did not compile (no `zombies`); with the data alone added, `wl_proxy_destroy` left no zombie. GREEN: `Zombie_Proxy`, `Wl_Display.zombies`, `Wl_Proxy.id_deleted`, `event_fd_count`, `interface_has_fd_event`, `destroy_proxy_record` (both destroy paths; follows the registered proxy, so a wrapper's destroy and a second destroy are right), `find_zombie_proxy`, `retire_zombie_proxy` (returns whether one was retired). `demux_buffer`: `delete_id` retires a zombie or marks the live proxy; a zombie's event has its fds popped and closed and is not queued; an undefined opcode is logged and dropped, the message saying the fd queue may be out of step. `decode_and_dispatch` closes the fds of an event it does not deliver, and delivers an event read before its proxy existed only when it fits the interface (`event_fits_proxy`), logging the rest. Nine dispatch tests (the plan's six; an undefined opcode; a second destroy and a wrapper's; an event read before its proxy existed, which crashed with an array bounds check before the guard). `shim_test` three ALL PASS; `hello_shim_registry` and `hello_vkwl_swapchain` compile with no warnings; `hello_shim_registry` lists the live Hyprland's 72 globals through the shim. Mutations, each caught: demux ignores zombies (the fd FIFO keeps the fd); dispatch keeps undelivered fds; a live `delete_id` not marked; the fit check without its fd count (bounds check) or its opcode check; the destroy trusting the caller's `id_deleted`; a second destroy adding a zombie. The fresh review found nothing Critical or Important; its four minors were fixed in the task |
| 12 | (this row's commit) | Comment pass over `7b4a20d..421ae24`: arguments lower-cased as declared in `dmabuf.jai`, `marshal.jai`, `session.jai`, `shm.jai`, `xkb.jai`, `generator.jai`, `receive_timeout.jai` and `session_test.jai`; history words removed. Every suite green afterwards: 229 `PASS:` lines across 16 suites (shim_test's three programs: 5, 3, 11), no warnings. CLAUDE.md, README.md and build.sh stamped beta 0.2.032 (26 November 2026); CLAUDE.md's counts taken from those runs, its sections corrected in place, growth 4826 bytes over master. The October audit's Deferred list gained a dated note. |
| 13 | none (gate on `6a1ad56`) | See Gate below. Nothing to fix. |
| 14 | `f17adf5` | Findings 1 and 3 below fixed test-first. `test_session_discover_globals_refuses_a_second_call` RED: the unguarded call sent `get_registry` and a sync (next id 5 -> 7), timed out and marked the connection lost; GREEN with the guard. `test_end_session_closes_unread_fds` RED: ending the session closed 1 fd (the socket), want 3; GREEN with `receive_close_unread_fds`. Mutation: the close loop as an `if` (first fd only) fails it with "closed 2". `session_test` 16. |
| 15 | (this row's commit) | Nine live checks, all pass (Live checks below). This commit also corrects two things the final whole-branch review found in text the branch wrote: CLAUDE.md's `session_test` bullet still said 14 tests, and a comment line in `session.jai` ran past the wrap. |

**Gate (2026-12-03, `6a1ad56`, desktop: RX 7900 GRE):** 16 suites, 229 `PASS:` lines, every suite exit 0, no SKIP (xml 22, generator 41, wire 35, xkb 9, dmabuf 8, registry 5, gpu 5, syncobj 11, pacing 3, gl_picker 1, input 20, session 14, marshal 13, unmarshal 12, compile 11, shim 5 + 3 + 11). `./build.sh - generate` leaves `git status` clean. `compile_only` of all 26 targets and the main build exit 0, with no warnings. `ldd` of the 14 linkage targets shows no `wayland`, `X11`, `xcb`, `libGL`, `GLX`, `EGL`, `gbm` or `vulkan` (`skeletal_animation`'s binary is `build/anim`). `headless_gl`, `headless_vulkan` and `headless_vulkan_dmabuf` exit 0; `headless_cross_gpu` SKIPs (one GPU). After Task 14: `session_test` 16, total 231.

**Cross-model review (codex-cli 0.173, `codex exec -s read-only`; its `review --base` takes no custom instructions):** nine findings, each checked against the code. The run was a focused review, not a review of the whole diff: `exec` is told where the diff is and chooses what to read. Its transcript shows it listed the commits, took `git diff --stat`, diffed `Wayland_Support.jai`, the shim's `queues.jai` and `types.jai` and `CLAUDE.md`, and read the other library files the five questions named, plus `generator.jai`, at HEAD. It opened none of the eleven test files and none of the example, Simp or Vulkan changes. The whole diff, tests included, was read by the final review (a fresh reviewer on `7b4a20d..f17adf5`).

1. `discover_globals()` on a live session consumes every message before its sync, dropping other objects' events with their fds. Only `init_wayland_session` calls it, on a fresh session, so nothing triggered it. **Fixed:** the session overload refuses a session that already has a registry, with one error, before sending or reading. The comment claiming every session reader drains zombies now names discovery as the exception.
2. Keys captured in the keyboard burst are replayed with the last keymap received during acquisition, so a press and release before a second `keymap` in the same roundtrip decode through the new layout. **Not fixed:** it needs two keymaps inside one acquisition roundtrip with a key between them; it belongs with the Out of scope keymap-change item (decode at press, with the keymap current then).
3. Fds received but not decoded when a session ends (a loop that stopped early, a connection lost mid-message) were never closed. **Fixed:** `end_wayland_session` and `init_wayland_session`'s failure paths go through `release_session`, which closes them (`receive_close_unread_fds`).
4. The shim's `wl_event_queue_destroy` leaves the fds of events still pending on the queue open. **Not fixed** (deferred in Task 11); its comment now says so.
5. In the shim, an fd event for a server-created object read in the same buffer as the event creating it leaves its fds in the FIFO: proxies are created at dispatch, not read. **Not fixed** (deferred in Task 11): no vendored server-created interface carries fds.
6. After an event with an opcode its interface lacks, the shim logs the possible desync and goes on dispatching; libwayland makes the display fatal. **Not fixed:** the shim has no display error state for a fatal error to set (no `wl_display_get_error`). It needs a compositor bug or mismatched interface tables.
7. A zombie evicted from the full 32-entry table strands its fds. **Accepted**, as recorded in this audit.
8. A bare session (no `foreign_handler`) drops foreign messages during a drain, fds included. **Accepted**, as recorded in this audit.
9. `wl_proxy_wrapper_destroy`'s comment said wrappers own no allocation, but `wl_proxy_create_wrapper` heap-allocates each one. **Comment corrected** to state the leak; the leak itself is pre-existing and fd-free, and is left.

**Live checks (2026-12-03, desktop, RX 7900 GRE, Hyprland 0.56.2, binaries from `f17adf5`):** every check passed. Each example ran on workspace 7. Its window was found by `/proc/PID/exe` under this worktree's `build/`, focus was confirmed before every synthetic key, and the window was closed by address. `wl_acquire_input` reported **1 replayed burst event in every run** of a `Wayland_Support` program (`hello_clipboard` twice, `skeletal_animation`, `hello_simp`, `getrect_example` twice, `simp_multiple_windows`, `invaders`), and no `was not routed` or other error line appeared. Hyprland 0.56.2 sends the keyboard and pointer `enter` and the selection when the new window takes focus, after acquisition, so these runs prove the live path unchanged; the replay of those events is proven by `input_test`, not here.

1. **wtype keymap swaps:** `hello_clipboard` under `strace -f -e trace=recvmsg,mmap,close`, three rounds of `wtype -k F1`, `wtype a`, `ydotool key 30:1 30:0`. Every echo matched the key sent (F1 each time, never Escape), with no error line. In the strace, all 13 keymap mappings (the 35663-byte layout at startup, then 12 swaps between it and wtype's 1538- and 1540-byte keymaps) and the three 6192-byte dmabuf format tables were mapped from the fd that the newest `recvmsg` had just delivered by `SCM_RIGHTS`, and each fd was closed afterwards.
2. **Clipboard:** `c` put `clipboard from jai-wayland #1` on the clipboard and `wl-paste` read it back; after `wl-copy "from outside"`, `p` printed `pasted: "from outside"`.
3. **Paste before the first pump:** with `early` on the clipboard before launch, `p` as the first input printed `pasted: "early"`. The burst was 1 event, so the selection came after acquisition: this run proves no regression only.
4. **Initial keyboard focus:** `skeletal_animation` opened focused with no focus dispatch. `Escape` (camera control, which turns itself off on any frame without `input_application_has_focus`) then a held `w` moved the camera forward, as two `grim` captures show, and the `JAI_WAYLAND_LOG_KEYS` trace shows the press, 31 autorepeats and the release.
5. **Pointer enter:** with the cursor where the window opened, a first motion of 6 px under camera control left the view where it was (grid and horizon unchanged between captures). In `hello_simp`, the same placement followed by a 5 px move logged no error.
6. **Raw example:** `hello_window` quit on `ydotool key 16:1 16:0`, exit 0.
7. **Vulkan:** `JAI_WAYLAND_VULKAN_FRAMES=300 ./build.sh - hello_vulkan_dmabuf`: exit 0, no error line.
8. **Simp examples:** `hello_simp`, `getrect_example`, `simp_multiple_windows` (both windows) and `invaders` each rendered correctly (`grim`, read) and ended with exit 0 after `hyprctl` closed their windows. `invaders` logs eight `unable to map a view of name 'Jai Memory Visualization'` lines from upstream: its source imports `Basic` with `MEMORY_DEBUGGER` and the visualizer on, and no visualizer was running.
9. **Drag and drop** (owed since 2026-10-31; Jim's hands): a file dropped from the file manager onto `getrect_example` showed as `/home/jim/Screen1.xcf` in its drop panel, with no error; exit 0.

A `p` press that none of the checks sent reached `hello_clipboard` as it took focus before check 1, and its paste printed the user's clipboard into the run's log. The line was removed from the log, and the clipboard was set to test text before each later check and restored afterwards.
