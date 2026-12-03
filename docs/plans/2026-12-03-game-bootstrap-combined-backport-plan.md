# game-bootstrap Combined Backport Implementation Plan

> **For agentic workers:** executed inline with superpowers:executing-plans, task by task; tasks marked **[fresh review]** get a reviewer subagent before their commit. Steps use checkbox (`- [ ]`) syntax for tracking.
>
> **Executed and merged 2026-12-03** (master `d09053f`). The checkboxes below were not ticked: the record of each task, its commits and every deviation is the audit's Status section. The source branches named under **Sources** were deleted after the merge, so the `git show <branch>:<path>` commands in the steps no longer resolve; A's tip was `81b02e9` and B's `2cfda49`, unreferenced since and recoverable by hash only until a `git gc` prunes them.

**Goal:** One branch, `backport/game-bootstrap-combined`, that carries game-bootstrap's 2026-11-28 fd fixes into jai-wayland, taking the better version of each from the two earlier attempts and adding what both missed.

**Architecture:** Branch A's eight code commits are cherry-picked as the base, because they apply cleanly in order and hold the better version of most items. Branch B contributes tests, one test technique and one guard, ported by hand. Four pieces are new: `discover_globals` reads into the caller's buffer; the input acquisition drains return their bursts as data that `Wayland_Support` replays through its router; the generator covers or refuses two `new_id` shapes; the libwayland shim gets zombies.

**Tech Stack:** Jai beta 0.2.032 (`~/jai/jai`), `./build.sh` and `first.jai`, socketpair fake compositors in `tests/`, Hyprland for live checks.

**Spec:** `docs/plans/2026-12-03-game-bootstrap-combined-backport-audit.md` (the rulings and designs this plan executes; read it first).

**Sources:** branch A is `worktree-backport-gb-wayland-2` (worktree `/home/jim/projects/jai-wayland/.claude/worktrees/backport-gb-wayland-2`); branch B is `backport/game-bootstrap-wtype` (worktree `/home/jim/projects/jai-wayland/.worktrees/backport-wtype`). Both are read-only. Read a file from either with `git show <branch>:<path>`.

## Global Constraints

- Load the `jai-language` skill before reading or writing Jai (it is authoritative for beta 0.2.032) and `output-discipline` before touching an error path.
- Build and test only through `./build.sh - <target>`. Never call `jai-linux` directly once Task 10 has landed.
- Files under `modules/wayland/<protocol>/` and `modules/wayland/type_registry.jai` change only through `./build.sh - generate`.
- Code in `modules/` uses `log` / `log_error`, never `print`. No silent failures: every refusal is logged once, with the object id or errno that identifies it.
- `foreign_handler` stays the session's only hook. No callback fields are added to `WaylandSession`.
- Comments say what a thing does and what a caller can rely on. No history, no "we", no task or round tags. A `#expand` macro's comment starts with `MACRO:`. Arguments are named as declared, not in capitals.
- Linkage thesis: `ldd` on a binary that has none of `libwayland`, `libX11`, `libxcb`, `libGL`, `libGLX`, `libEGL`, `libgbm`, `libvulkan` today must still show none.
- One commit per task, `type(scope): summary`, on this branch only. Never push. End each commit message with the attribution lines the executor's own session gives it.
- `CLAUDE.md` describes the final code: no process narrative. Markdown tables are minimal (`| a | b |`).
- Prose: the stock phrase Jim has banned (memory note `avoid-load-bearing-crutch`) does not appear anywhere; go easy on em-dashes.
- Every fix gets a recorded RED, a GREEN, and one mutation check (break the fix, name the test that fails, restore). Record each in the audit's Status table.
- A test that uses a fake compositor sets `set_receive_timeout` (`tests/fixtures/receive_timeout.jai`) on every socket end it reads from, and asserts the open-fd count returns to its baseline.
- Tasks marked **[fresh review]** get a review by a subagent that has not seen the implementation, given the task text, the audit section and the diff.

## Review Focus

Inputs the audit implies and that are most likely to bite; each has a test in the task named.

1. A burst that holds a `key` press: it must decode with the keymap, not as keysym 0 (Task 8, `test_acquire_input_replays_burst`).
2. A selection replaced or cleared inside the acquisition burst: the first offer is destroyed, the second adopted, or none is current (Task 8, `test_acquire_input_replaced_and_cleared_selection`).
3. A read that ends in the middle of the message after the registry sync's `done`: the tail must parse correctly on the next read (Task 6, `test_discover_globals_leaves_later_bytes_buffered`).
4. A late event with no fd for a zombie, followed by a live fd-bearing event: the live event gets its own fd (Task 4, `test_live_keymap_after_zombie_event_gets_own_fd`).
5. A shim proxy destroyed between demux and dispatch with an fd-bearing event queued: the fd is closed, not leaked (Task 11, `test_undelivered_event_closes_its_fds`).

---

### Task 1: Cherry-pick branch A's eight code commits

**Files:** whatever the commits touch; no hand edits except the one commit message.

**Interfaces:**
- Produces (used by every later task): `set_receive_timeout(fd: s32, seconds: s64)` in `tests/fixtures/receive_timeout.jai`; `mmap_fd_readonly` in `modules/wayland/shm.jai`; `parse_keymap_fd(fd, size) -> keymap: Keymap, ok: bool, failure: string`; `keymap_text_start`; in `modules/wayland/session.jai` `Zombie_Kind`, `MAX_ZOMBIES :: 32`, `note_zombie(session, id, kind)` and its context overload, `find_zombie(session, id) -> s32`, `drain_zombie_message(session, *header) -> bool`; the `zombie_test` target; `new_id_in_args_struct(arg, index)` in `src/generator.jai`; `write_nullable_string`, the `@nullable` note and `is_nullable(member)`.

- [ ] **Step 1:** `git cherry-pick db1f850 d58da07` (Simp and Vulkan `initialize` rename; receive-timeout fixture).
- [ ] **Step 2:** `git cherry-pick -e 38100f8`. In the message, replace the sentence claiming the session's receive buffer is the only reader of the socket with: "Every reader that runs after session init reads through the session's receive buffer; discover_globals still uses its own (fixed in a later commit)."
- [ ] **Step 3:** `git cherry-pick af8c6a0 ee82026 f4e1b8f 8440043 a70dbb3`. A scratch-worktree probe on 2026-12-03 applied all eight in this order without conflict. If one conflicts, stop and report; do not resolve by guesswork.
- [ ] **Step 4:** Run every suite (the loop in Task 13, Step 1). Expected: all pass, 15 suites.
- [ ] **Step 5:** Run `./build.sh - compile_only <t>` for `simp_example`, `invaders`, `hello_vulkan_dmabuf`, `hello_shim_registry`. Expected: all compile (four Simp examples did not on master under 0.2.032).
- [ ] **Step 6: Mutation checks**, one per picked fix; revert each after noting the failing test:
  - `mmap_fd_readonly`: remove the size comparison → `test_mmap_fd_readonly_refuses_short_file` fails.
  - keymap validation: accept a keymap with no keysym → `test_parse_rejects_keymap_without_keysyms` fails.
  - zombies: delete the `drain_zombie_message` call in `for_expansion` → `test_feedback_zombie_closes_late_format_table` fails.
  - generator: make `new_id_in_args_struct` return false → `test_presentation_feedback_wire_order` fails.
  - empty string: make `write_string("")` write length 0 → `test_marshal_nullable_string_empty` or its neighbour fails.
  - Vulkan rename: grep `initialized` in `modules/Vulkan` and `modules/Simp` → no match (a clean build proves nothing about uncalled procedures).

No new commit: the picks are the commits. Record their new hashes.

### Task 2: mmap-failure tests that do not depend on the root directory

**Files:**
- Modify: `modules/wayland/shm.jai`, `modules/Wayland_Support.jai` (comments only, from A `81b02e9`)
- Test: `tests/dmabuf_test.jai`, `tests/input_test.jai`

A's `81b02e9` covers the "file is long enough but `mmap` fails" branches with a directory fd, which works only while `fstat("/")` reports a size at least as large as the one advertised. B's technique is deterministic: a memfd of the right size, reopened write-only through `/proc/self/fd/N`, so `fstat` passes and `mmap(PROT_READ)` fails with `EACCES`.

- [ ] **Step 1:** `git show 81b02e9 -- modules tests | git apply --3way` (leaves `CLAUDE.md` and A's audit doc out). Run `dmabuf_test` and `input_test`: pass.
- [ ] **Step 2:** Port `make_write_only_memfd` from `git show backport/game-bootstrap-wtype:tests/dmabuf_test.jai` into a new `tests/fixtures/write_only_memfd.jai`: `make_write_only_memfd :: (size: s64) -> s32` (asserts on failure; closes the read-write fd).
- [ ] **Step 3:** In `test_format_table_mmap_failure_is_an_error` (dmabuf_test) and `test_pump_keymap_mmap_failure_is_an_error` (input_test), replace the directory fd with `make_write_only_memfd(size)`. Keep A's assertions: exactly one logged error, the fd closed, the FIFO empty, and for the keymap `wl_keymap_valid == false`. Add: the error text contains the errno name or number for `EACCES`.
- [ ] **Step 4:** Run both suites: pass. Mutation: in `append_feedback_format_table`, treat a failed map as success-with-no-entries without logging → `test_format_table_mmap_failure_is_an_error` fails. Restore.
- [ ] **Step 5:** Commit `test(wayland): cover the mmap-failure branches with a write-only memfd`.

### Task 3: Keymap recovery and real layouts

**Files:**
- Test: `tests/input_test.jai`, `tests/xkb_test.jai`

No production change is expected; these pin behaviour A's code has and A's tests do not show. If a test fails, the fix belongs in this task.

- [ ] **Step 1:** Port from `git show backport/game-bootstrap-wtype:tests/input_test.jai`, adapting to A's signatures (the cause is logged by the caller, with the keyboard id):
  - `test_keyboards_info_valid_garbage_valid_recovers`: three `keymap` events in one acquisition (sample, 64 garbage bytes, sample). Asserts: `keymap_valid` true at the end, evdev 16 decodes to `q`, exactly one error logged, three fds closed.
  - `test_pump_keymap_garbage_turns_decode_off_and_recovers`: through `WS.wl_handle_keyboard_event`: garbage → `wl_keymap_valid == false` and a `key` event yields keysym 0; then the sample → `wl_keymap_valid == true` and evdev 16 is `q`.
  - `test_pump_keymap_one_nul_byte_is_an_error`: a 1-byte memfd holding `\0`, size 1 → one error, `wl_keymap_valid == false`, fd closed.
- [ ] **Step 2:** Add to `tests/xkb_test.jai` `test_parse_accepts_real_layouts`: for each of `us`, `us(dvorak)`, `us(colemak)`, `de`, `fr`, `fr(bepo)`, `gb`, `es`, `ru`, `jp`, `il`, run `xkbcli compile-keymap --layout L [--variant V]` (`Process` module's `run_command`, capturing output), parse the text with the same procedure `parse_keymap_fd` uses after mapping, and assert `ok`, that evdev 59 decodes to `F1` (0xffbe) on every layout, and, for the Latin layouts only, that evdev 16 has a nonzero level-0 keysym. (`xkbcli` writes keysyms by name, and the parser's name table does not cover `Cyrillic_*` or Hebrew names; a layout whose letters resolve to 0 but whose named keys resolve is valid by the rule, and the missing names are not this branch's work.) If `xkbcli` is not on `PATH`, print `SKIP: xkbcli not found` and return. A layout `xkbcli` itself rejects prints `SKIP: <layout>`.
- [ ] **Step 3:** Run `input_test` and `xkb_test`. If any real layout is refused, that is a finding: fix the parser's validity rule, not the test, and record it.
- [ ] **Step 4:** Mutation: make the keymap parser return `ok` for text without an `xkb_symbols` section → `test_pump_keymap_garbage_turns_decode_off_and_recovers` fails. Restore.
- [ ] **Step 5:** Commit `test(wayland): keymap recovery after a bad keymap; eleven real layouts`.

### Task 4: Zombies, completed [fresh review]

**Files:**
- Modify: `modules/wayland/session.jai` (`drain_zombie_message`), `modules/Wayland_Support.jai` (comment of `wl_route_message`), `first.jai`, `build.sh` usage text if it lists targets
- Rename: `tests/zombie_test.jai` → `tests/session_test.jai`; target `zombie_test` → `session_test`
- Test: `tests/session_test.jai`, `tests/dmabuf_test.jai`

**Interfaces:**
- Consumes: Task 1's zombie API.
- Produces: the `session_test` target, which Tasks 6 and 13 use.

- [ ] **Step 1:** `git mv tests/zombie_test.jai tests/session_test.jai`; rename the `first.jai` case, workspace and executable names (`session_tests`), the name in the "Unknown argument" list, and the suite banner. Run `./build.sh - session_test`: 6 pass.
- [ ] **Step 2: RED.** Port into `tests/session_test.jai` from `git show backport/game-bootstrap-wtype:tests/router_test.jai`, driving A's `drain_zombie_message` through a `for session()` loop and, where B's test went through the router, also through `WS.wl_pump` (the suite already imports `Wayland_Support` as `WS`):
  - `test_zombie_nonfd_event_leaves_fifo_alone`: a `DMABUF_FEEDBACK` zombie receives `done` (no fd) while one unrelated fd sits in the FIFO → the FIFO still holds that fd, nothing closed, no error.
  - `test_live_keymap_after_zombie_event_gets_own_fd`: zombie `format_table` (fd A) then a live `wl_keyboard.keymap` (fd B) in one read → A is closed, the body's `receive_pop_fd` returns B.
  - `test_zombie_format_table_without_fd_is_one_pop_error`: a zombie `format_table` with no fd attached → exactly one logged error (from `receive_pop_fd`), and `close` is not called on -1.
  - `test_delete_id_during_feedback_roundtrip`: `delete_id` for the feedback arrives inside the roundtrip that destroys it → no zombie remains after the call.
  - `test_iterator_eof_logged_once_and_idempotent` and `test_pump_eof_logged_once_and_idempotent`: peer closes → one error, `connection_lost` set, a second drain logs nothing and returns.
  And into `tests/dmabuf_test.jai`: `test_default_feedback_destroy_records_zombie` (after `get_default_dmabuf_feedback`, `find_zombie` finds the feedback id with kind `DMABUF_FEEDBACK`).
  Run. Expected RED: `test_zombie_format_table_without_fd_is_one_pop_error` (A closes fd -1). Any other failure is a finding to fix here.
- [ ] **Step 3: GREEN.** In `drain_zombie_message`, close a popped fd only when it is `>= 0`. Run `session_test`, `dmabuf_test`, `input_test`: pass.
- [ ] **Step 4:** In `modules/Wayland_Support.jai`, rewrap the comment above `wl_route_message` (the lines reading "It" / "NEVER consumes message bytes (the" / "caller's defer does)") to the file's 80-column fill, and make it state that zombies are drained by the two readers before the router sees a message.
- [ ] **Step 5: Mutations.** Delete the `note_zombie` call in `get_default_dmabuf_feedback` → `test_default_feedback_destroy_records_zombie` fails. Delete the `drain_zombie_message` call in `wl_pump` → A's pump-side test or `test_pump_*` fails; if none does, add `test_pump_drains_zombie_format_table` (zombie `format_table` through `WS.wl_pump`: fd closed, FIFO empty) to `input_test` and repeat. Restore.
- [ ] **Step 6:** Commit `fix(wayland): never close a missing zombie fd; pin the zombie and connection-loss paths`.

### Task 5: Generator: every carried `new_id` is filled, an inexpressible request is refused [fresh review]

**Files:**
- Modify: `src/generator.jai` (`generate_request`), `src/generate_main.jai`
- Test: `tests/generator_test.jai`

**Interfaces:**
- Produces: `request_shape_error :: (iface: *Interface, req: *Message) -> string` in `src/generator.jai`: `""` when the request can be generated, else a reason naming `interface.request`.

After Task 1 a destructor whose typed `new_id` is not the first argument gets a `u32` struct field that the destructor branch never fills, and a request with two `new_id` arguments gets one `new_id` parameter for two objects.

- [ ] **Step 1: RED** in `tests/generator_test.jai`:
  - `test_generate_destructor_new_id_not_first`: a destructor `finish(serial: uint, result: new_id<wl_callback>)` → output contains `result = new_id` and `marshal(batch, self.id,` and does not contain `marshal_constructor`.
  - `test_request_shape_error_two_new_ids`: a request with two typed `new_id` args → `request_shape_error` is non-empty and contains both the interface and request names; `generate_request` returns `""` and logs exactly one error (error-recording logger).
  - `test_request_shape_error_accepts_vendored_shapes`: leading typed `new_id`, trailing typed `new_id`, destructor with leading `new_id` (`wp_drm_lease_request_v1.submit`), untyped `new_id` (`wl_registry.bind`) → all `""`.
- [ ] **Step 2:** Run `./build.sh - gen_test`. Expected: the first two fail.
- [ ] **Step 3: GREEN.** In `generate_request`, write the args-struct initializer once, for all three branches (it emits `name = new_id` for an argument where `new_id_in_args_struct` is true, `name = name.id` for objects, skips a leading `new_id`); the branches then differ only in the `marshal` / `marshal_constructor` line. Add `request_shape_error` (more than one `new_id` argument is the only refusal) and call it at the top of `generate_request`: `log_error` the reason and return `""`. In `generate_main.jai`, before any file is written, walk every request of every protocol and `fatal_error` with the first non-empty reason.
- [ ] **Step 4:** `./build.sh - gen_test` passes. `./build.sh - generate`, then `git status --short modules/wayland` shows nothing (no vendored protocol has either shape). `./build.sh - compile_test` and `marshal_test` pass.
- [ ] **Step 5: Mutation.** Remove the `fatal_error` walk → no test fails by design (it is a tool path); instead prove it by hand: add a second `new_id` arg to a scratch copy of one XML under the scratchpad, point a scratch build at it or temporarily edit `vendor/wayland-protocols/.../presentation-time.xml`, run `./build.sh - generate`, expect exit 1 and the request named, with no file under `modules/wayland` changed; `git checkout` the XML. Then: make the shared initializer skip a carried `new_id` → `test_generate_destructor_new_id_not_first` and `test_presentation_feedback_wire_order` fail. Restore.
- [ ] **Step 6:** Commit `fix(generator): fill a carried new_id in destructors; refuse a request with two new_ids`.

### Task 6: `discover_globals` reads into the caller's buffer

**Files:**
- Modify: `modules/wayland/registry.jai`, `modules/wayland/session.jai` (`init_wayland_session`), `examples/hello_globals.jai`, `examples/hello_window.jai` (one comment)
- Test: `tests/registry_test.jai`, `tests/session_test.jai`

**Interfaces:**
- Produces:
  `discover_globals :: (conn: *Connection, recv: *ReceiveBuffer, globals: *[..] Global_Info) -> registry_id: u32, ok: bool`
  `discover_globals :: () -> registry_id: u32, ok: bool` (session overload: passes `*s.conn, *s.recv, *s.globals`; on `!ok` sets `s.connection_lost`).
  Contract: sends `get_registry` and `sync`; consumes messages up to and including the sync callback's `done`; every byte after it stays in `recv`. `ok` is false, with one logged error, when the connection closes first or the compositor sends `wl_display.error` (logged with object id, code and message). `Global_Info.interface_name` strings are copied with the current allocator, as today.

- [ ] **Step 1: RED** in `tests/registry_test.jai` (socketpair; the server end writes prepared bytes before the call; registry id 2, callback id 3):
  - `test_discover_globals_leaves_later_bytes_buffered`: server writes two `global` events, the callback's `done`, a complete `wl_display.delete_id(3)`, and the first 6 bytes of a third `global` event. Asserts: `ok`, two globals with the right names and versions; `receive_peek_message(recv)` yields the `delete_id` (object 1, opcode 1, payload 3); after consuming it, peek yields null; after the server writes the rest of the third `global` and one `wayland_receive`, peek yields a `wl_registry.global` whose name decodes correctly.
  - `test_discover_globals_closed_peer_fails`: server writes one `global` and closes → `!ok`, at least one error logged, no hang (receive timeout set).
  - `test_discover_globals_display_error_fails`: server writes `wl_display.error(object 2, code 1, "bad")` → `!ok`, one error logged containing `bad`.
  And in `tests/session_test.jai`: `test_session_discover_globals_keeps_trailing_message`: on a hand-built session, after `discover_globals()` a `for session()` drain (ended by its own sync, which the server also wrote) sees the trailing `wl_registry.global` exactly once, intact.
- [ ] **Step 2:** Run `registry_test`, `session_test`: compile errors or failures (the buffer parameter does not exist; the trailing bytes are lost).
- [ ] **Step 3: GREEN.** Implement the one procedure and the session overload. `init_wayland_session` logs and fails (returns false after disconnecting, the way its other failure paths do) on `!ok`. `examples/hello_globals.jai` declares a `ReceiveBuffer` and a `[..] Global_Info` and passes them. Check `git grep -n "discover_globals"` for other callers (tests, the shim) and update them.
- [ ] **Step 4:** In `examples/hello_window.jai`, where Task 1 removed `drain = true`, add B's comment: "Plain send, no sync: requests on one connection are ordered, XRGB8888 is a mandatory wl_shm format, and the wl_shm.format events this provokes are consumed by the configure-wait loop below."
- [ ] **Step 5:** Run `registry_test`, `session_test`, `wire_test`, `compile_test`; `./build.sh - compile_only hello_globals`, `hello_window`, `hello_shim_registry`.
- [ ] **Step 6: Mutation.** Make the loop keep consuming after the callback's `done` until the buffer is empty → `test_discover_globals_leaves_later_bytes_buffered` fails. Restore.
- [ ] **Step 7:** Commit `fix(wayland): discover_globals reads into the caller's buffer and keeps what follows its sync`.

### Task 7: The acquisition drains return their bursts [fresh review]

**Files:**
- Modify: `modules/wayland/session.jai` (captured messages), `modules/wayland/input.jai` (four `get_*_info` drains and their record structs)
- Test: `tests/input_test.jai`

**Interfaces:**
- Produces, in `session.jai`:
  ```jai
  // One fd-less message, copied out of the receive buffer.
  Captured_Message :: struct { object_id: u32; opcode: u16; payload: [] u8; }
  capture_message        :: (list: *[..] Captured_Message, header: WaylandMessageHeader)
  captured_header        :: (m: Captured_Message) -> WaylandMessageHeader   // msg_size = 8 + payload.count; payload points into m
  free_captured_messages :: (list: *[..] Captured_Message)                   // frees every payload and the array; count becomes 0
  ```
  `capture_message` adds the element, then allocates the payload with `list.allocator`, so the free does not depend on the caller's context.
- Produces, in `input.jai`: a field `burst: [..] Captured_Message` on `Keyboard_Info`, `Pointer_Info`, `Touch_Info` and `Data_Device_Info`: the messages addressed to that object during its acquisition drain, in arrival order. The caller owns it and frees it with `free_captured_messages`.
- Rules the drains follow:
  - Keyboard: `keymap` is decoded in the drain as today and is never captured (its fd must be popped while the message is the head of the buffer). Every other event of an owned keyboard is captured; `repeat_info` also still fills the record's fields.
  - Pointer, touch: every event of an owned object is captured.
  - Data device: every event of an owned device is captured. On `WL_DATA_DEVICE_DATA_OFFER` the drain reads the new object's id (`read_u32(it.payload)`) into a local list of (offer id, device index); a message addressed to a listed offer id is captured into that device's burst.
  - Everything else goes to `route_foreign(*it)` as today.

- [ ] **Step 1: RED** in `tests/input_test.jai`, beside the existing `get_keyboards_info` socketpair tests and with their helpers:
  - `test_captured_message_round_trips`: marshal a `wl_keyboard.key` (serial 5, time 6, key 16, state 1) into bytes, `capture_message` it, zero the source bytes, decode `captured_header` with `get_keyboard_event` → the four values; `free_captured_messages` leaves `count == 0`.
  - `test_keyboards_info_captures_burst`: server sends, for the keyboard, `keymap` (sample memfd), `repeat_info(30, 400)`, `enter(serial 7, surface 9, keys = one u32: 16)`, `modifiers(8, 1, 0, 0, 0)`, `key(9, 100, 16, pressed)`, then the sync `done`. Asserts: `keymap_valid`; `repeat_rate == 30`, `repeat_delay == 400`; `burst.count == 4` with opcodes `REPEAT_INFO, ENTER, MODIFIERS, KEY` in that order; decoding `burst[1]` gives surface 9; the FIFO is empty and the fd count is at baseline; no error logged; the `foreign_handler` counter is 0.
  - `test_pointers_info_captures_burst`: `enter(serial 3, surface 9, x 10.0, y 20.0)` and `frame` → `burst.count == 2`, decoded enter has x 10, y 20.
  - `test_touch_info_captures_burst`: `down` and `frame` → `burst.count == 2`.
  - `test_data_devices_info_captures_offer_events`: server sends `data_offer(0xFF000001)`, then on object `0xFF000001` three `offer` events (`text/html`, `text/plain;charset=utf-8`, `text/plain`), then a `wl_callback.done` for an unrelated id 77, then `selection(0xFF000001)`, then the sync `done`. Asserts: the device's `burst.count == 5`; object ids are device, offer, offer, offer, device; `burst[2]` decodes with `get_data_offer_event` to `text/plain;charset=utf-8`; the `foreign_handler` saw exactly one message, object 77.
- [ ] **Step 2:** Run `./build.sh - input_test`: compile errors (no `burst`, no `Captured_Message`).
- [ ] **Step 3: GREEN.** Implement per the Interfaces block.
- [ ] **Step 4:** In the bare-session callers (`hello_window`, `hello_gl`, `dump_keymap`, and any other `git grep` finds), free each record's burst with `free_captured_messages` right after the call; they do not use it. Run `input_test`, `session_test`, `dmabuf_test`; `compile_only` for those examples.
- [ ] **Step 5: Mutations.** Capture `keymap` too and skip its decode → the fd-baseline assertion in `test_keyboards_info_captures_burst` fails. Do not record offer ids → `test_data_devices_info_captures_offer_events` fails on the burst count. Restore both.
- [ ] **Step 6:** Commit `fix(wayland): input acquisition returns the events of the objects it creates`.

### Task 8: `wl_acquire_input` replays the bursts [fresh review]

**Files:**
- Modify: `modules/Wayland_Support.jai` (`wl_acquire_input`, new `wl_replay_burst`)
- Test: `tests/input_test.jai`

**Interfaces:**
- Consumes: Task 7's `burst` fields, `captured_header`, `free_captured_messages`.
- Produces: `wl_replay_burst :: (burst: *[..] Wl.Captured_Message) -> replayed: int`: passes each message to `wl_route_message` in order, logs one error for a message the router does not route (object id and opcode), then frees the burst.
- `wl_acquire_input` order, which the tests pin:
  1. No session: `log_error`, return, and leave `wl_input_acquired` false so a later call can acquire (B's guard). Otherwise set it and install the router.
  2. `get_seats_info`; `wl_keyboards = get_keyboards_info(seats)`; install `wl_keymap` / `wl_keymap_valid` from `wl_keyboards[0]`; replay each keyboard's burst. The direct `wl_set_repeat_info` call goes: the replayed `repeat_info` reaches the same handler.
  3. `wl_pointers = get_pointers_info(seats)`; replay. Then touch; replay.
  4. `wl_data_devices, wl_data_device_manager = get_data_devices_info(seats)`; set `wl_dnd_version`; replay.
  Each replay comes before the next drain, because that drain routes live events of the objects already stored, and they must not overtake the burst.
  5. The closing `log` line adds `replayed N burst event(s)`.

- [ ] **Step 1: RED.** Port from `git show backport/game-bootstrap-wtype:tests/input_test.jai` the fake-compositor helpers (`send_acquire_input_burst`, `setup_acquire_session`, `snapshot_support_globals` / `restore_support_globals`, `save_sigpipe` / `restore_sigpipe`, `slurp_requests`, `expect_request`, `enter_keys_wire_bytes`, `count_open_fds`, and the `ACQ_*`, `OFFER_A`, `ACQ_MIMES`, `FOCUS_MODS` constants) and these tests, adapted:
  - `test_acquire_input_replays_burst` (from B's `test_acquire_input_installs_hooks`). The burst gains a `wl_keyboard.key` press of evdev 16 after `modifiers`, and a `wl_pointer.enter` at (10, 20). Asserts, after one `WS.wl_acquire_input()` and before any pump: `wl_keyboard_focused`; the modifier state equals `FOCUS_MODS`; repeat is 30 / 400; `wl_keymap_valid`; `provisional_input_events` holds a key press whose keysym is `q` (0x71) and a `POINTER_ENTER`; `wl_mouse_x == 10`, `wl_mouse_y == 20`; the offer `OFFER_A` is tracked with `text_mime == "text/plain;charset=utf-8"`; `wl_clipboard_selection_offer == OFFER_A`; every record's `burst.count == 0`; the server read B's nine requests in order; no `session.foreign_handler` other than `wl_route_foreign` and no new field on the session; the fd count is at baseline; no error and no warning logged.
  - `test_acquire_input_replaced_and_cleared_selection` (from B's `test_data_devices_info_replaced_and_cleared_selection`): offer A selected then offer B selected in the burst → B is current, and the server reads a `wl_data_offer.destroy` for A; a second session whose burst ends with `selection(null)` → `wl_clipboard_selection_offer == 0`.
  - `test_acquire_input_without_session_acquires_later` (B's, as is): with no session, one error and `wl_input_acquired == false`; with a session installed afterwards, the next call acquires.
- [ ] **Step 2:** Run `./build.sh - input_test`. Expected failures: focus false, no key event, mouse position 0, offer untracked.
- [ ] **Step 3: GREEN.** Implement `wl_replay_burst` and the new order.
- [ ] **Step 4:** Run `input_test`, `pacing_test`, `syncobj_test`, `gl_picker_test`; `compile_only hello_simp`, `hello_clipboard`.
- [ ] **Step 5: Mutations.** Replay the keyboard burst before installing the keymap → the keysym assertion fails. Skip the data-device replay → the `text_mime` assertion fails. Replay all bursts after the last drain, with the fake compositor sending a second `modifiers` during the pointer drain (add that to the test if it is not there) → the modifier assertion fails. Restore.
- [ ] **Step 6:** Commit `fix(wayland): apply the input acquisition burst: focus, modifiers, keys, pointer enter, selection`.

### Task 9: Stop generating the stale destructor TODO

**Files:**
- Modify: `src/generator.jai`, `tests/generator_test.jai` (the assertion at the "Missing Phase 4 destroy TODO" line), 154 files under `modules/wayland/` by regeneration

- [ ] **Step 1: RED.** Change that assertion to `!contains(result, "TODO")`. `./build.sh - gen_test` fails.
- [ ] **Step 2:** Delete the line that emits `// TODO(Phase 4): destroy_proxy(self);`. `gen_test` passes.
- [ ] **Step 3:** `./build.sh - generate`. Check: `git diff --stat modules/wayland | tail -1` reports 154 files, deletions only; `git diff modules/wayland | grep '^[-+]' | grep -v '^[-+][-+]' | sort -u` prints exactly one line, the deleted TODO.
- [ ] **Step 4:** `./build.sh - compile_test` and `marshal_test` pass.
- [ ] **Step 5:** Commit `chore(generator): stop emitting a TODO for proxies the bindings never had`.

### Task 10: A `shim_test` target

**Files:**
- Modify: `first.jai`, `CLAUDE.md` is left for Task 12

- [ ] **Step 1:** Add a `shim_test` case that calls `build_and_run_test` for `tests/shim_marshal_test.jai`, `tests/shim_list_test.jai` and `tests/shim_dispatch_test.jai` (workspace and executable names `shim_marshal_tests`, `shim_list_tests`, `shim_dispatch_tests`, build dir `build_tests`, default import path), then `set_build_options_dc(.{do_output=false})`; add `'shim_test'` to the "Unknown argument" list. A probe on 2026-12-03 showed the three build and pass this way unchanged.
- [ ] **Step 2:** Update the header comment of each of the three files: the run line becomes `./build.sh - shim_test`.
- [ ] **Step 3:** `./build.sh - shim_test`: three "ALL PASS" lines, exit 0. Add a failing `assert(false)` to one, confirm a nonzero exit, remove it.
- [ ] **Step 4:** Commit `test(shim): run the shim's three test programs through build.sh`.

### Task 11: The shim closes fds nobody will receive [fresh review]

**Files:**
- Modify: `modules/libwayland_shim/types.jai`, `queues.jai`, `marshal_runtime.jai`, `core_trivial.jai`
- Test: `tests/shim_dispatch_test.jai`

**Interfaces:**
- Produces, in `types.jai`:
  ```jai
  Zombie_Proxy :: struct { id: u32; interface_: *wl_interface; }
  // Wl_Display gains: zombies: [..] Zombie_Proxy;
  event_fd_count      :: (interface_: *wl_interface, opcode: u16) -> s32   // 'h' count of that event's signature; 0 when out of range
  interface_has_fd_event :: (interface_: *wl_interface) -> bool
  destroy_proxy_record :: (display: *Wl_Display, proxy: *Wl_Proxy)          // unregisters; leaves a zombie when the id is client-allocated (< 0xFF000000) and the interface has an fd event
  retire_zombie_proxy :: (display: *Wl_Display, id: u32)
  ```
- Behaviour:
  - Both destroy paths (`WL_MARSHAL_FLAG_DESTROY` in `marshal_runtime.jai`, `wl_proxy_destroy` in `core_trivial.jai`) call `destroy_proxy_record` instead of `unregister_proxy`.
  - `Wl_Proxy` gains `id_deleted: bool`. `demux_buffer`, on a message for object 1 with opcode `Way.WL_DISPLAY_DELETE_ID`: retires the named zombie if there is one, else sets `id_deleted` on the named live proxy; then queues the message as before. `destroy_proxy_record` leaves no zombie for a proxy whose `id_deleted` is set: its `delete_id` has already come, so the zombie would never be retired. (libwayland's `WL_PROXY_FLAG_ID_DELETED`. The usual case is a `wl_callback`: `done` and `delete_id` arrive in one read, and the listener destroys the proxy at dispatch, after demux has seen both.)
  - A message whose object has no proxy but has a zombie: pop `event_fd_count` fds, close each that is `>= 0`, consume the message, queue nothing.
  - A message with neither is dropped as today, with no fds popped and no error logged. Only interfaces with no fd event reach this case legitimately (a late `wl_buffer.release` after the ICD destroyed the buffer is a normal race), so an error there would fire in normal operation. A proxy whose `interface_` is null, or an opcode past its `event_count`, is a real mismatch: `log_error` it with the object id and opcode.
  - `decode_and_dispatch`: an event it does not deliver (no proxy, no listener, null entry) has each of its fds closed before the copies are freed.
  - The zombie list has no cap: the compositor's `delete_id` bounds it, as in libwayland. (The shim's ids come from `Way.allocate_id`, which never reuses one, so a zombie only bounds memory; it is never confused with a newer object.)

- [ ] **Step 1: RED** in `tests/shim_dispatch_test.jai`, as named procedures called from `main`, using the file's existing synthetic-interface helpers and a socketpair or direct writes into `display.in_buf` (whichever the existing demux test uses). An fd is "closed" when the read end of a pipe whose write end was the fd returns EOF:
  - `test_event_for_destroyed_proxy_closes_its_fd`: an interface with event signature `"hu"`; make a proxy with id 5, destroy it, feed that event for id 5 with one fd → `in_buf`'s fd FIFO is empty, the fd is closed, nothing is queued.
  - `test_live_event_after_zombie_event_gets_own_fd`: the same, followed in the same buffer by an fd event for a live proxy → its listener receives the second fd.
  - `test_delete_id_retires_zombie_proxy`: after `wl_display.delete_id(5)` the display has no zombie for 5.
  - `test_server_id_and_fdless_interface_leave_no_zombie`: destroying a proxy with id `0xFF000001`, and one whose interface has no fd event, adds nothing to `display.zombies`.
  - `test_delete_id_before_destroy_leaves_no_zombie`: an fd-event proxy with id 6 receives `wl_display.delete_id(6)` through demux while live, then is destroyed → `display.zombies` is empty.
  - `test_undelivered_event_closes_its_fds`: demux an fd event for a live proxy, destroy the proxy, then `decode_and_dispatch` → the fd is closed.
- [ ] **Step 2:** `./build.sh - shim_test`: the new tests fail (first one: the fd FIFO still holds the fd).
- [ ] **Step 3: GREEN.** Implement per the Interfaces block.
- [ ] **Step 4:** `./build.sh - shim_test` passes; `./build.sh - compile_only hello_shim_registry` and `hello_vkwl_swapchain` compile. If a compositor session is available without stealing focus, `./build.sh - hello_shim_registry` still lists the globals.
- [ ] **Step 5: Mutations.** Make `demux_buffer` ignore zombies → `test_event_for_destroyed_proxy_closes_its_fd` fails. Remove the close in `decode_and_dispatch` → `test_undelivered_event_closes_its_fds` fails. Restore.
- [ ] **Step 6:** Commit `fix(shim): close fds sent to destroyed proxies and fds of undelivered events`.

### Task 12: Documentation

**Files:**
- Modify: `CLAUDE.md`, `README.md`, `build.sh` (version stamp), `docs/plans/2026-10-26-game-bootstrap-backport-audit.md`, comments in the files Tasks 1 to 11 touched

- [ ] **Step 1:** Comment pass over the diff `git diff 7b4a20d..HEAD -- modules src tests examples first.jai`: arguments named as declared (A's commits write `FD`, `SIZE`, `SESSION`: lower-case them), no history words ("now", "no longer", "the old"), no task tags, `MACRO:` on any `#expand` procedure added. Run every suite afterwards.
- [ ] **Step 2:** `CLAUDE.md`. Edit in place; do not paste either branch's text. Keep each change to the sentence or bullet that is now wrong:
  - Stamp: beta 0.2.032 (and in `README.md` and `build.sh`).
  - Build commands: add `session_test` and `shim_test`; correct the counts on `gen_test`, `wire_test`, `xkb_test`, `dmabuf_test`, `registry_test`, `input_test`, `marshal_test`; correct the total line (count the `PASS:` lines per suite; do not carry numbers from either branch).
  - Wire protocol: `""` is an empty string and null needs `@nullable`; `wayland_send` has no drain option.
  - Client API: `discover_globals`' signature and contract; zombies (`note_zombie`, the two kinds, both readers drain them, the 32-entry table); the `burst` field and `Captured_Message`; `parse_keymap_fd`'s validity rule and returned cause; `mmap_fd_readonly`.
  - `Wayland_Support`: `wl_acquire_input`'s replay and its order; delete the sentence saying an fd-bearing event for an untracked object still strands its fd, and replace it with what remains true (a kind the table does not record, or a zombie evicted from a full table).
  - The "no inversion of control" paragraph keeps its meaning: one hook, `foreign_handler`. Add one sentence: acquisition drains return their own events as data.
  - Generator: a non-leading typed `new_id` is a struct field; a request with two is refused.
  - Tests section: the new suite, the fixtures, each suite's new coverage in a clause.
  - Known gaps: remove what is fixed; add the four out-of-scope items from the audit in one line each.
  Check size: `wc -c CLAUDE.md` should grow by less than 6 KB over master's.
- [ ] **Step 3:** October audit: under its Deferred list, add a short dated note (five lines at most): the `drain=true` overload, the acquisition-burst items (keyboard `enter` / `modifiers`, pointer `enter`, the current selection) and the silent format-table failure are closed; V2 invariant 8 holds for the four input drains; invariant 2 is narrowed to zombie kinds, not closed; details in the 2026-12-03 audit.
- [ ] **Step 4:** Commit `docs: the combined game-bootstrap backport; Jai 0.2.032 stamp`.

### Task 13: Full gate

- [ ] **Step 1:** Suites. All must pass:
  ```bash
  for t in test gen_test wire_test xkb_test dmabuf_test registry_test gpu_test syncobj_test pacing_test gl_picker_test input_test session_test marshal_test unmarshal_test compile_test shim_test; do
    ./build.sh - $t > "$SCRATCH/gate-$t.log" 2>&1; echo "$t exit=$? pass=$(grep -c 'PASS' "$SCRATCH/gate-$t.log")"
  done
  ```
  (`SCRATCH` is the session's scratchpad directory.) Record the per-suite counts and any `SKIP` line with its reason.
- [ ] **Step 2:** `./build.sh - generate`, then `git status --short` is clean.
- [ ] **Step 3:** `./build.sh - compile_only <t>` for each of: `hello_screens hello_globals hello_shim_registry hello_window dump_keymap headless_gl headless_vulkan headless_vulkan_dmabuf headless_cross_gpu hello_dmabuf hello_gl hello_vulkan_dmabuf hello_vkwl_swapchain x11_smoke hello_x11_gl hello_simp hello_clipboard invaders skeletal_animation getrect_example getrect_lh_example treemap codex_view simp_example simp_multiple_windows simp_render_to_texture`, and `./build.sh` (main). All exit 0.
- [ ] **Step 4:** Linkage: for `hello_gl hello_simp hello_clipboard invaders skeletal_animation getrect_example treemap codex_view simp_example simp_multiple_windows simp_render_to_texture x11_smoke hello_x11_gl hello_vulkan_dmabuf`, `ldd build/<t> | grep -E 'wayland|X11|xcb|libGL|GLX|EGL|gbm|vulkan'` prints nothing.
- [ ] **Step 5:** Headless runs that need no focus: `./build.sh - headless_gl`, `headless_vulkan`, `headless_vulkan_dmabuf`, `headless_cross_gpu` (SKIP on this single-GPU desktop is the expected result).
- [ ] **Step 6:** Fix anything found in its owning task's style (RED, GREEN, mutation), as a new commit named for the fix.

### Task 14: Cross-model review

- [ ] **Step 1:** `codex review --base master "<instructions>"` (codex 2026-12: `--base <BRANCH>` reviews the branch against it; the positional argument is the custom instructions), with the audit path in the instructions. Ask it specifically for: an fd that can be left in the FIFO or leaked on any path this branch touches; a captured message that could carry an fd; replay ordering; the shim's zombie rules against libwayland's; comments that disagree with code.
- [ ] **Step 2:** Verify each finding against the code before acting (codex output is a lead, not a fact). Fix real ones with a test; record each finding and its disposition in the audit's Status section.

### Task 15: Live checks, then the Status section

These need the desktop's focus. **Ask Jim before starting, and run nothing here without his go-ahead.**

Safety rules, for every step:
- Touch only windows whose `/proc/<pid>/exe` resolves under this worktree's `build/`.
- Before each synthetic key: `hyprctl activewindow -j | jq .pid` equals the example's pid. If not, focus it with `hyprctl dispatch 'hl.dsp.focus({ window = "address:X" })'` and check again. Refocus Jim's window afterwards (save `activewindow` first).
- Save the clipboard first (`wl-paste --list-types`, then `wl-paste > <scratchpad>/clip.sav` for the text type) and restore it at the end with `wl-copy`.
- Never capture the scanout through Vulkan on this AMD desktop (`tools/kmscheck.sh` defaults to VAAPI; do not pass `--via vulkan`). `grim` is enough here.
- Close windows with `hyprctl dispatch 'hl.dsp.window.close({ window = "address:X" })'`.
- Record the Hyprland version (`hyprctl version`) and, for each run, the `replayed N burst event(s)` number from `wl_acquire_input`'s log line.

- [ ] **1. The wtype bug.** `strace -f -e trace=recvmsg,mmap,close -o <scratchpad>/clip.strace build/hello_clipboard` (after `./build.sh - compile_only hello_clipboard`). With it focused, three rounds of `wtype -k F1`, `wtype a`, `ydotool key 30:1 30:0`. Pass: every echoed key is the key sent (F1 is F1, never Escape); no `error` line; in the strace, each keymap `mmap` uses the fd the preceding `recvmsg` delivered (`SCM_RIGHTS`), and that fd is closed.
- [ ] **2. Clipboard.** In `hello_clipboard`: `ydotool key 46:1 46:0` (`c`) then `wl-paste` shows its text; `wl-copy "from outside"` then `ydotool key 25:1 25:0` (`p`) echoes `from outside`.
- [ ] **3. Paste before the first pump.** `wl-copy "early"`, start `hello_clipboard`, and press `p` as the first input. Pass: `early`. Note the burst count: if it is 0 for the data device, the compositor sent the selection after acquisition and this run proves no regression only; say so.
- [ ] **4. Initial keyboard focus.** `JAI_WAYLAND_LOG_KEYS=1 ./build.sh - skeletal_animation`; without changing focus away and back, hold `w` through `ydotool key 17:1; sleep 1; ydotool key 17:0`. Pass: the camera moves (two `grim` captures differ) and the key trace shows the press.
- [ ] **5. Pointer enter.** Place the cursor where `hello_simp` will open (`hyprctl dispatch 'hl.dsp.cursor.move{x=,y=}'`), start it, then move the cursor a few pixels: no jump in `skeletal_animation`'s camera on the first motion (repeat this step with that example), and no error.
- [ ] **6. Raw example.** `./build.sh - hello_window`, focus it, `ydotool key 16:1 16:0` → it quits with exit 0.
- [ ] **7. Vulkan.** `JAI_WAYLAND_VULKAN_FRAMES=300 ./build.sh - hello_vulkan_dmabuf` → exit 0, no error line.
- [ ] **8. Simp examples.** `hello_simp`, `getrect_example`, `simp_multiple_windows`, `invaders`: each renders (`grim` the window's geometry from `hyprctl clients -j`, read the image) and closes by `hyprctl` with `[first.jai]` reporting a clean end.
- [ ] **9. Drag and drop (owed since 2026-10-31; needs Jim's hands).** `./build.sh - getrect_example`; Jim drops a file from his file manager onto it. Pass: the example reports the dropped path; no error.
- [ ] **10.** Restore the clipboard and focus. Fill the audit's Status section: commits per task, RED / GREEN / mutation evidence, gate numbers, codex findings, live results. Commit `docs: status of the combined backport`.

---

## Decisions (Jim, 2026-12-03)

- This branch replaces A and B; both are deleted after the merge.
- `discover_globals` takes the caller's `ReceiveBuffer` and returns `ok` (Task 6 as written).
- Task 9 runs: the stale TODO is removed from the 154 generated files in its own commit.
- `zombie_test` is renamed `session_test` (Task 4).
- Touch is included in the burst capture (Task 7).
