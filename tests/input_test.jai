// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Input acquisition and per-frame key state. No compositor: the keymap tests
// play the compositor on the far end of a socketpair.

#import "Basic";
#import "POSIX";
#import "String";
Input   :: #import "Input";
// By NAME, not #import,dir: Input reaches wayland by name through
// Wayland_Support, and a second, directory-imported instance would declare the
// #add_context wayland_session member twice.
Wayland :: #import "wayland";
// By NAME too: the instance Input imports, so its keymap globals are the ones
// the pump handler writes.
WS      :: #import "Wayland_Support";
Socket  :: #import "Socket";

#load "fixtures/xkb_sample_keymap.jai";
#load "fixtures/receive_timeout.jai";
#load "fixtures/write_only_memfd.jai";
#load "fixtures/open_fds.jai";

main :: () {
    print("=== Input Tests ===\n\n");

    test_release_preserves_start_bit();
    test_keyboards_info_parses_keymap_on_arrival();
    test_keyboards_info_no_keymap_is_a_warning();
    test_pump_keymap_change_to_no_keymap_is_a_warning();
    test_pump_keymap_pipe_is_an_error();
    test_pump_keymap_mmap_failure_is_an_error();
    test_pump_keymap_short_file_is_an_error();
    test_keyboards_info_short_keymap_is_an_error();
    test_pump_garbage_keymap_is_an_error();
    test_keyboards_info_valid_garbage_valid_recovers();
    test_pump_keymap_garbage_turns_decode_off_and_recovers();
    test_pump_keymap_one_nul_byte_is_an_error();

    print("\n=== All input tests passed ===\n");
}

// A press and release inside one frame must still read as pressed this frame:
// the release keeps START and swaps DOWN for END. A release with no press this
// frame is a plain END. The tap then clears to NONE on the next frame.
test_release_preserves_start_bit :: () {
    State :: Input.Key_Current_State;

    tap := Input.button_state_after_release(State.START | .DOWN);
    assert(tap == State.START | .END, "release after a same-frame press = %", tap);

    held := Input.button_state_after_release(State.DOWN);
    assert(held == State.END, "release of a key held from an earlier frame = %", held);

    none := Input.button_state_after_release(State.NONE);
    assert(none == State.END, "release of a key not known to be down = %", none);

    // ...and it clears the next frame: the per-frame update takes a tapped
    // key's START | END all the way to NONE, so it does not read as held.
    k := cast(int) #char "A";
    Input.input_button_states[k] = State.START | .END;
    Input.input_per_frame_event_and_flag_update();
    after := Input.input_button_states[k];
    assert(after == State.NONE, "a tapped key's state the next frame = %", after);

    print("  PASS: release_preserves_start_bit\n");
}

// get_keyboards_info must parse the keymap while the KEYMAP event's fd is live,
// close that fd itself, and keep the REPEAT_INFO the compositor sends right
// after it in the same burst.
test_keyboards_info_parses_keymap_on_arrival :: () {
    kbs, received_fd := keyboards_info_from_fake_compositor(.XKB_V1, SAMPLE_KEYMAP, send_repeat_info = true);

    assert(kbs.count == 1, "expected 1 keyboard, got %", kbs.count);
    assert(kbs[0].keyboard.id == KEYBOARD_ID, "keyboard bound as id %", kbs[0].keyboard.id);
    assert(kbs[0].keymap_valid, "the keymap was not parsed on arrival");
    q := Wayland.keymap_get_keysym(*kbs[0].keymap, 16, 0);
    assert(q == #char "q", "AD01 level 0 should decode to q, got 0x%", formatInt(q, base = 16));
    assert(fcntl(received_fd, F_GETFD) == -1, "the keymap fd (%) is still open after get_keyboards_info", received_fd);

    assert(kbs[0].have_repeat_info, "the REPEAT_INFO after KEYMAP was dropped");
    assert(kbs[0].repeat_rate == 30, "repeat_rate = %", kbs[0].repeat_rate);
    assert(kbs[0].repeat_delay == 400, "repeat_delay = %", kbs[0].repeat_delay);

    print("  PASS: keyboards_info_parses_keymap_on_arrival\n");
}

// A no_keymap keymap event (format 0, an empty fd, size 0) is legitimate: the
// compositor offers raw keycodes only. get_keyboards_info must still close the
// fd and say so with a WARNING, but must not log_error, which a release logger
// surfaces to the user as a failure.
test_keyboards_info_no_keymap_is_a_warning :: () {
    rec: Log_Recorder;
    defer free_log_recorder(*rec);

    kbs: [] Wayland.Keyboard_Info;
    received_fd: s32;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        kbs, received_fd = keyboards_info_from_fake_compositor(.NO_KEYMAP, "", send_repeat_info = false);
    }

    assert(kbs.count == 1, "expected 1 keyboard, got %", kbs.count);
    assert(!kbs[0].keymap_valid, "a no_keymap event produced a valid keymap");
    assert(!kbs[0].have_repeat_info, "no REPEAT_INFO was sent, yet have_repeat_info is set");
    assert(fcntl(received_fd, F_GETFD) == -1, "the keymap fd (%) is still open after get_keyboards_info", received_fd);
    assert(rec.errors.count == 0, "no_keymap logged % error(s), first: %", rec.errors.count,
           ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 1, "no_keymap should log exactly one warning, logged %", rec.warnings.count);

    print("  PASS: keyboards_info_no_keymap_is_a_warning\n");
}

// A mid-session wl_keyboard.keymap reaches Wayland_Support's pump handler, not
// get_keyboards_info. A switch to no_keymap (format 0, size 0) is the compositor
// offering raw keycodes only: one warning, no error, logged without
// JAI_WAYLAND_LOG_KEYS, the old keymap no longer used, the fd closed.
test_pump_keymap_change_to_no_keymap_is_a_warning :: () {
    fd := Wayland.memfd_create("input_test_pump".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());

    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.NO_KEYMAP, fd = cast(Wayland.Fd) fd, size = 0 };

    WS.wl_keymap_valid = true;  // a keymap from before the switch
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        WS.wl_handle_keyboard_event(kev);
    }

    assert(rec.errors.count == 0, "no_keymap logged % error(s), first: %", rec.errors.count,
           ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 1, "no_keymap should log exactly one warning, logged %", rec.warnings.count);
    assert(!WS.wl_keymap_valid, "the pre-switch keymap is still marked valid after a switch to no_keymap");
    assert(fcntl(fd, F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", fd);

    print("  PASS: pump_keymap_change_to_no_keymap_is_a_warning\n");
}

// An XKB_V1 keymap on a pipe cannot be mapped: fstat gives a pipe size 0, so it is
// refused as shorter than its advertised size. One error, logged whether or not key
// logging is on, and the old keymap stops being used.
test_pump_keymap_pipe_is_an_error :: () {
    pipe_fds: [2] s32;
    rc := pipe(*pipe_fds);
    assert(rc == 0, "pipe failed, errno=%", errno());
    defer close(pipe_fds[1]);

    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1, fd = cast(Wayland.Fd) pipe_fds[0], size = 4096 };

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        WS.wl_handle_keyboard_event(kev);
    }

    assert(rec.errors.count == 1, "a keymap on a pipe should log exactly one error, logged %", rec.errors.count);
    assert(!WS.wl_keymap_valid, "the pre-switch keymap is still marked valid after a failed re-parse");
    assert(fcntl(pipe_fds[0], F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", pipe_fds[0]);

    print("  PASS: pump_keymap_pipe_is_an_error\n");
}

// An XKB_V1 keymap fd that holds the advertised size but cannot be mapped (a
// directory: fstat reports its size, mmap fails with ENODEV) is one error naming
// the mmap failure, and the old keymap stops being used.
test_pump_keymap_mmap_failure_is_an_error :: () {
    fd := make_write_only_memfd(4096);

    // The advertised size equals the file's, so the size check passes and the mmap fails.
    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1, fd = cast(Wayland.Fd) fd, size = 4096 };

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        WS.wl_handle_keyboard_event(kev);
    }

    assert(rec.errors.count == 1, "a keymap that cannot be mapped should log exactly one error, logged %", rec.errors.count);
    assert(contains(rec.errors[0], "mmap"), "the error should name the mmap failure: %", rec.errors[0]);
    assert(contains(rec.errors[0], tprint("errno=%", EACCES)), "the error should carry EACCES: %", rec.errors[0]);
    assert(!WS.wl_keymap_valid, "the pre-switch keymap is still marked valid after a failed re-parse");
    assert(fcntl(fd, F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", fd);

    print("  PASS: pump_keymap_mmap_failure_is_an_error\n");
}

// A keymap fd shorter than the size its event advertises is refused before it is
// mapped (a mapping past the file's last page is SIGBUS when the parser reaches
// it), logged with both sizes, and the old keymap stops being used.
test_pump_keymap_short_file_is_an_error :: () {
    head := string.{ count = 16, data = SAMPLE_KEYMAP.data };
    fd := Wayland.memfd_create("input_test_short".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    written := write(fd, head.data, cast(u64) head.count);
    assert(written == head.count, "write to memfd returned %", written);

    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1, fd = cast(Wayland.Fd) fd, size = 35933 };

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        WS.wl_handle_keyboard_event(kev);
    }

    assert(rec.errors.count == 1, "a short keymap file should log exactly one error, logged %", rec.errors.count);
    assert(contains(rec.errors[0], "16") && contains(rec.errors[0], "35933"),
           "the error should name both sizes: %", rec.errors[0]);
    assert(!WS.wl_keymap_valid, "the pre-switch keymap is still marked valid after a refused keymap");
    assert(fcntl(fd, F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", fd);

    print("  PASS: pump_keymap_short_file_is_an_error\n");
}

// The same refusal at acquisition: get_keyboards_info marks the keymap unusable,
// logs one error, and still closes the fd.
test_keyboards_info_short_keymap_is_an_error :: () {
    rec: Log_Recorder;
    defer free_log_recorder(*rec);

    head := string.{ count = 16, data = SAMPLE_KEYMAP.data };
    kbs: [] Wayland.Keyboard_Info;
    received_fd: s32;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        kbs, received_fd = keyboards_info_from_fake_compositor(.XKB_V1, head, send_repeat_info = false, advertised_size = 35933);
    }

    assert(kbs.count == 1, "expected 1 keyboard, got %", kbs.count);
    assert(!kbs[0].keymap_valid, "a keymap fd shorter than its advertised size produced a valid keymap");
    assert(rec.errors.count == 1, "a short keymap file should log exactly one error, logged %", rec.errors.count);
    assert(fcntl(received_fd, F_GETFD) == -1, "the keymap fd (%) is still open after get_keyboards_info", received_fd);

    print("  PASS: keyboards_info_short_keymap_is_an_error\n");
}

// A keymap fd of the right size whose bytes are not a keymap (what a desynced fd
// FIFO delivers: here the head of a binary file) is an error quoting those bytes,
// and the old keymap stops being used.
test_pump_garbage_keymap_is_an_error :: () {
    bytes := NewArray(2656, u8,, temp);
    memcpy(bytes.data, "AB4H".data, 4);
    fd := Wayland.memfd_create("input_test_garbage".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    written := write(fd, bytes.data, cast(u64) bytes.count);
    assert(written == bytes.count, "write to memfd returned %", written);

    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1, fd = cast(Wayland.Fd) fd, size = 2656 };

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        WS.wl_handle_keyboard_event(kev);
    }

    assert(rec.errors.count == 1, "a keymap of garbage should log exactly one error, logged %", rec.errors.count);
    assert(contains(rec.errors[0], "AB4H"), "the error should quote the keymap's first bytes: %", rec.errors[0]);
    assert(!WS.wl_keymap_valid, "a keymap of garbage was marked valid");
    assert(fcntl(fd, F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", fd);

    print("  PASS: pump_garbage_keymap_is_an_error\n");
}

// Three keymap events in one acquisition, valid, garbage, valid: the refusal
// logs one error naming the keyboard, and the keymap after it is accepted, so
// the keyboard ends with a usable keymap. Every received fd is closed.
test_keyboards_info_valid_garbage_valid_recovers :: () {
    fd_baseline := count_open_fds();
    garbage := garbage_keymap_bytes();

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    kbs: [] Wayland.Keyboard_Info;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        kbs = keyboards_info_from_fake_compositor(.XKB_V1, SAMPLE_KEYMAP, send_repeat_info = false,
                                                  more_keymaps = .[garbage, SAMPLE_KEYMAP]);
    }

    assert(kbs.count == 1, "expected 1 keyboard, got %", kbs.count);
    assert(kbs[0].keymap_valid, "a valid keymap after a garbage one was refused");
    q := Wayland.keymap_get_keysym(*kbs[0].keymap, 16, 0);
    assert(q == #char "q", "the last keymap does not decode evdev 16 to q, got 0x%", formatInt(q, base = 16));
    assert(rec.errors.count == 1, "valid, garbage, valid logged % error(s)", rec.errors.count);
    assert(contains(rec.errors[0], tprint("wl_keyboard %", KEYBOARD_ID)), "the error does not name the keyboard: %", rec.errors[0]);
    assert(contains(rec.errors[0], "AB4H"), "the error does not quote the garbage's first bytes: %", rec.errors[0]);
    assert(rec.warnings.count == 0, "valid, garbage, valid logged % warning(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds after the acquisition: % -> %", fd_baseline, count_open_fds());

    print("  PASS: keyboards_info_valid_garbage_valid_recovers\n");
}

// Mid-session, through the pump's keyboard handler: a garbage keymap turns
// keysym decoding off (a key decodes to keysym 0 while its keycode still flows),
// and the next valid keymap turns it back on.
test_pump_keymap_garbage_turns_decode_off_and_recovers :: () {
    fd_baseline := count_open_fds();
    garbage := garbage_keymap_bytes();
    garbage_fd := make_keymap_memfd(garbage);
    restore_fd := make_keymap_memfd(SAMPLE_KEYMAP);

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        send_keymap_event(garbage_fd, cast(u32) garbage.count);
        assert(rec.errors.count == 1, "a garbage keymap logged % error(s)", rec.errors.count);
        assert(!WS.wl_keymap_valid, "a garbage keymap left decoding on");
        assert(send_key_and_decode(16) == 0, "a key decoded to a keysym after a garbage keymap");
        assert(WS.provisional_input_events[0].key.keycode == 16, "the raw keycode did not keep flowing");

        send_keymap_event(restore_fd, cast(u32) SAMPLE_KEYMAP.count);
        assert(rec.errors.count == 1, "restoring a valid keymap logged another error");
        assert(WS.wl_keymap_valid, "a valid keymap after a garbage one was refused");
        assert(send_key_and_decode(16) == #char "q", "the restored keymap does not decode evdev 16 to q");
    }
    WS.wl_clear_input_events();

    assert(rec.warnings.count == 0, "the sequence logged % warning(s)", rec.warnings.count);
    assert(fcntl(garbage_fd, F_GETFD) == -1, "the garbage keymap fd (%) is still open", garbage_fd);
    assert(fcntl(restore_fd, F_GETFD) == -1, "the restored keymap fd (%) is still open", restore_fd);
    assert(count_open_fds() == fd_baseline, "open fds after the sequence: % -> %", fd_baseline, count_open_fds());

    print("  PASS: pump_keymap_garbage_turns_decode_off_and_recovers\n");
}

// A keymap fd holding one NUL byte at an advertised size of 1 is empty text once
// the terminator is stripped, which is not a keymap: one error, decoding off,
// the fd closed.
test_pump_keymap_one_nul_byte_is_an_error :: () {
    fd_baseline := count_open_fds();
    nul_byte: [1] u8;
    nul_fd := make_keymap_memfd(string.{ count = 1, data = nul_byte.data });

    WS.wl_keymap_valid = true;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        send_keymap_event(nul_fd, 1);
    }

    assert(rec.errors.count == 1, "a one-NUL-byte keymap logged % error(s)", rec.errors.count);
    assert(rec.warnings.count == 0, "a one-NUL-byte keymap logged % warning(s)", rec.warnings.count);
    assert(!WS.wl_keymap_valid, "a one-NUL-byte keymap left decoding on");
    assert(fcntl(nul_fd, F_GETFD) == -1, "the keymap fd (%) is still open after the pump handled it", nul_fd);
    assert(count_open_fds() == fd_baseline, "open fds after a one-NUL-byte keymap: % -> %", fd_baseline, count_open_fds());

    print("  PASS: pump_keymap_one_nul_byte_is_an_error\n");
}

#scope_file

// 64 bytes that are not a keymap: "AB4H" and then binary, the head of what a
// desynced fd FIFO delivers. Temporary storage.
garbage_keymap_bytes :: () -> string {
    bytes := NewArray(64, u8,, temp);
    memcpy(bytes.data, "AB4H".data, 4);
    for 4..63  bytes[it] = cast,trunc(u8) it;
    return string.{ count = bytes.count, data = bytes.data };
}

// A memfd holding text at its true size. The caller owns the fd.
make_keymap_memfd :: (text: string) -> s32 {
    fd := Wayland.memfd_create("input_test_keymap".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    written := write(fd, text.data, cast(u64) text.count);
    assert(written == text.count, "write to memfd returned %", written);
    return fd;
}

// Hands an XKB_V1 wl_keyboard.keymap event for fd to the pump's keyboard handler.
send_keymap_event :: (fd: s32, size: u32) {
    kev: Wayland.Wl_Keyboard_Event;
    kev.kind   = .KEYMAP;
    kev.keymap = .{ format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1, fd = cast(Wayland.Fd) fd, size = size };
    WS.wl_handle_keyboard_event(kev);
}

// Hands a pressed wl_keyboard.key event for evdev key to the pump's keyboard
// handler and returns the keysym it decoded. The event stays in
// provisional_input_events for the caller to inspect.
send_key_and_decode :: (key: u32) -> u32 {
    kev: Wayland.Wl_Keyboard_Event;
    kev.kind = .KEY;
    kev.key  = .{ serial = 1, time = 100, key = key, state = cast(u32) Wayland.Wl_Keyboard_Key_State.PRESSED };
    WS.wl_clear_input_events();
    WS.wl_handle_keyboard_event(kev);
    assert(WS.provisional_input_events.count == 1, "a key event queued % events", WS.provisional_input_events.count);
    return WS.provisional_input_events[0].key.keysym;
}

KEYBOARD_ID : u32 : 7;
SYNC_ID     : u32 : 8;

// Plays the compositor on the server end of a socketpair and runs
// get_keyboards_info against it, under the caller's context (so a caller's
// logger sees what it logs). The server sends, in order: wl_keyboard.keymap on
// the keyboard (id 7) with `format` and a memfd holding `keymap_text` (size =
// `advertised_size`, or its byte count when that is -1), wl_keyboard.repeat_info
// on the keyboard (rate 30, delay 400) if asked, and wl_callback.done on the sync
// (id 8). Each of `more_keymaps` follows the first keymap as another XKB_V1
// keymap event at its true size, before the repeat_info. get_keyboards_info
// allocates one keyboard id per capable seat and then the sync id, so
// next_id = 7 with one seat gives exactly those two ids. Returns the keyboards
// and the descriptor number the first keymap fd was received on, so the caller
// can check it was closed.
keyboards_info_from_fake_compositor :: (format: Wayland.Wl_Keyboard_Keymap_Format, keymap_text: string,
                                        send_repeat_info: bool, advertised_size: s64 = -1,
                                        more_keymaps: [] string = .[]) -> [] Wayland.Keyboard_Info, s32 {
    keymap_fd := make_keymap_memfd(keymap_text);
    more_fds: [..] s32;
    more_fds.allocator = temp;
    for more_keymaps  array_add(*more_fds, make_keymap_memfd(it));

    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    defer { close(sv[0]); close(sv[1]); }

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    keymap := Wayland.Wl_Keyboard_Keymap_Args.{
        format = cast(u32) format,
        fd     = cast(Wayland.Fd) keymap_fd,
        size   = cast(u32) ifx advertised_size < 0 then keymap_text.count else advertised_size,
    };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_KEYMAP, *keymap);
    for more_fds {
        more := Wayland.Wl_Keyboard_Keymap_Args.{
            format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1,
            fd     = cast(Wayland.Fd) it,
            size   = cast(u32) more_keymaps[it_index].count,
        };
        Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_KEYMAP, *more);
    }
    if send_repeat_info {
        repeat_info := Wayland.Wl_Keyboard_Repeat_Info_Args.{ rate = 30, delay = 400 };
        Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_REPEAT_INFO, *repeat_info);
    }
    sync_done := Wayland.Wl_Callback_Done_Args.{ callback_data = 0 };
    Wayland.marshal(*batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *sync_done);

    sent := Wayland.wayland_send(*server, *batch);
    assert(sent, "wayland_send failed");
    close(keymap_fd);  // the kernel duplicated it into the stream
    for more_fds  close(it);

    // The keymap fd is received onto the lowest free descriptor. Find that number
    // now so the caller can check afterwards that get_keyboards_info closed it.
    received_fd := dup(sv[0]);
    assert(received_fd >= 0, "dup failed, errno=%", errno());
    close(received_fd);

    sess: Wayland.WaylandSession;
    sess.conn.socket_fd = sv[1];
    set_receive_timeout(sv[1], 2);
    sess.conn.next_id   = KEYBOARD_ID;

    seats := Wayland.Seat_Info.[
        .{ seat = .{ id = 5 }, capabilities = cast(u32) Wayland.Wl_Seat_Capability.KEYBOARD },
    ];

    kbs: [] Wayland.Keyboard_Info;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        kbs = Wayland.get_keyboards_info(seats);
    }

    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);
    return kbs, received_fd;
}

// Collects every .ERROR and .WARNING message logged while it is the context
// logger (the Error_Recorder pattern from wire_test, plus warnings, so a test can
// tell a degraded condition from a failure).
Log_Recorder :: struct {
    errors:   [..] string;
    warnings: [..] string;
}

record_log :: (message: string, data: *void, info: Log_Info) {
    rec := cast(*Log_Recorder) data;
    if info.common_flags & .ERROR         array_add(*rec.errors,   copy_string(message));
    else if info.common_flags & .WARNING  array_add(*rec.warnings, copy_string(message));
}

free_log_recorder :: (rec: *Log_Recorder) {
    for rec.errors    free(it);
    for rec.warnings  free(it);
    array_free(rec.errors);
    array_free(rec.warnings);
}
