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
    sigpipe_at_start = save_sigpipe();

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
    test_captured_message_round_trips();
    test_keyboards_info_captures_burst();
    test_pointers_info_captures_burst();
    test_touch_info_captures_burst();
    test_data_devices_info_captures_offer_events();
    test_acquire_input_replays_burst();
    test_acquire_input_replaced_and_cleared_selection();
    test_acquire_input_without_session_acquires_later();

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
// logging is on, and the previous keymap stops being used.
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
// the mmap failure, and the previous keymap stops being used.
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
// it), logged with both sizes, and the previous keymap stops being used.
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
// and the previous keymap stops being used.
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

// A captured message owns a copy of its payload: it decodes after the bytes it
// was copied from are gone, and the free empties the list.
test_captured_message_round_trips :: () {
    batch: Wayland.MessageBuilder;
    key := Wayland.Wl_Keyboard_Key_Args.{ serial = 5, time = 6, key = 16, state = 1 };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_KEY, *key);
    header: Wayland.WaylandMessageHeader;
    header.object_id, header.opcode, header.msg_size = Wayland.unpack_header(batch.out_buf.data);
    header.payload = batch.out_buf.data + Wayland.HEADER_SIZE;

    counter := Counting_Allocator.{ parent = context.allocator };
    list: [..] Wayland.Captured_Message;
    list.allocator = .{ proc = counting_allocator_proc, data = *counter };
    Wayland.capture_message(*list, header);
    assert(counter.live == 2, "% live allocations through the list's allocator, want the list and the payload", counter.live);
    memset(batch.out_buf.data, 0, batch.out_used);

    kb: Wayland.Keyboard_Info;
    kb.keyboard.id = KEYBOARD_ID;
    keyboards := [] Wayland.Keyboard_Info.{ count = 1, data = *kb };
    recv: Wayland.ReceiveBuffer;
    event, matched := Wayland.get_keyboard_event(Wayland.captured_header(list[0]), keyboards, *recv);
    assert(matched, "the captured message's object id no longer matches its keyboard");
    assert(event.kind == .KEY, "the captured message decoded as %", event.kind);
    assert(event.key.serial == 5 && event.key.time == 6 && event.key.key == 16 && event.key.state == 1,
           "the captured key decoded as serial % time % key % state %", event.key.serial, event.key.time, event.key.key, event.key.state);

    Wayland.free_captured_messages(*list);
    assert(list.count == 0, "% captured messages left after the free", list.count);
    assert(counter.live == 0, "% allocations through the list's allocator survive the free", counter.live);

    print("  PASS: captured_message_round_trips\n");
}

// The keyboard's acquisition drain decodes its keymap (and closes the fd) and
// hands back every other event the keyboard got during it, in order.
test_keyboards_info_captures_burst :: () {
    fd_baseline := count_open_fds();
    keymap_fd := make_keymap_memfd(SAMPLE_KEYMAP);

    batch: Wayland.MessageBuilder;
    keymap := Wayland.Wl_Keyboard_Keymap_Args.{
        format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1,
        fd     = cast(Wayland.Fd) keymap_fd,
        size   = cast(u32) SAMPLE_KEYMAP.count,
    };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_KEYMAP, *keymap);
    repeat_info := Wayland.Wl_Keyboard_Repeat_Info_Args.{ rate = 30, delay = 400 };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_REPEAT_INFO, *repeat_info);
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    held_keys: [1] u32 = .[16];
    enter := Wayland.Wl_Keyboard_Enter_Args.{ serial = 7, surface = *surface, keys = .{ count = 4, data = cast(*u8) held_keys.data } };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_ENTER, *enter);
    modifiers := Wayland.Wl_Keyboard_Modifiers_Args.{ serial = 8, mods_depressed = 1 };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_MODIFIERS, *modifiers);
    key := Wayland.Wl_Keyboard_Key_Args.{ serial = 9, time = 100, key = 16, state = cast(u32) Wayland.Wl_Keyboard_Key_State.PRESSED };
    Wayland.marshal(*batch, KEYBOARD_ID, Wayland.WL_KEYBOARD_KEY, *key);
    marshal_sync_done(*batch);

    sess: Wayland.WaylandSession;
    sv := connect_fake_compositor(*sess, *batch, KEYBOARD_ID);
    close(keymap_fd);  // the kernel duplicated it into the stream

    seats := Wayland.Seat_Info.[ .{ seat = .{ id = 5 }, capabilities = cast(u32) Wayland.Wl_Seat_Capability.KEYBOARD } ];
    kbs: [] Wayland.Keyboard_Info;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        kbs = Wayland.get_keyboards_info(seats);
    }
    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);
    close(sv[0]);
    close(sv[1]);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    assert(kbs.count == 1, "% keyboards, want 1", kbs.count);
    kb := *kbs[0];
    assert(kb.keymap_valid, "the keymap was not decoded in the drain");
    assert(kb.have_repeat_info && kb.repeat_rate == 30 && kb.repeat_delay == 400,
           "repeat info: have % rate % delay %", kb.have_repeat_info, kb.repeat_rate, kb.repeat_delay);
    want_opcodes := u16.[Wayland.WL_KEYBOARD_REPEAT_INFO, Wayland.WL_KEYBOARD_ENTER, Wayland.WL_KEYBOARD_MODIFIERS, Wayland.WL_KEYBOARD_KEY];
    assert(kb.burst.count == want_opcodes.count, "burst holds % messages, want %", kb.burst.count, want_opcodes.count);
    for kb.burst {
        assert(it.object_id == KEYBOARD_ID, "burst[%] is for object %", it_index, it.object_id);
        assert(it.opcode == want_opcodes[it_index], "burst[%] has opcode %, want %", it_index, it.opcode, want_opcodes[it_index]);
    }
    event := Wayland.get_keyboard_event(Wayland.captured_header(kb.burst[1]), kbs, *sess.recv);
    assert(event.kind == .ENTER && event.enter.surface.id == SURFACE_ID, "burst[1] decoded as % on surface %", event.kind, event.enter.surface.id);
    assert(rec.errors.count == 0, "acquisition logged % error(s), first: %", rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(foreign_seen.count == 0, "% message(s) went to the foreign handler", foreign_seen.count);

    Wayland.free_captured_messages(*kb.burst);
    print("  PASS: keyboards_info_captures_burst\n");
}

// The pointer's acquisition drain hands back the events the pointer got during it.
test_pointers_info_captures_burst :: () {
    fd_baseline := count_open_fds();
    batch: Wayland.MessageBuilder;
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    enter := Wayland.Wl_Pointer_Enter_Args.{ serial = 3, surface = *surface,
                                             surface_x = Wayland.fixed_from_float(10), surface_y = Wayland.fixed_from_float(20) };
    Wayland.marshal(*batch, POINTER_ID, Wayland.WL_POINTER_ENTER, *enter);
    frame: Wayland.Wl_Pointer_Frame_Args;
    Wayland.marshal(*batch, POINTER_ID, Wayland.WL_POINTER_FRAME, *frame);
    marshal_sync_done(*batch);

    sess: Wayland.WaylandSession;
    sv := connect_fake_compositor(*sess, *batch, POINTER_ID);
    seats := Wayland.Seat_Info.[ .{ seat = .{ id = 5 }, capabilities = cast(u32) Wayland.Wl_Seat_Capability.POINTER } ];
    pointers: [] Wayland.Pointer_Info;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        pointers = Wayland.get_pointers_info(seats);
    }

    assert(pointers.count == 1, "% pointers, want 1", pointers.count);
    burst := *pointers[0].burst;
    assert(burst.count == 2, "burst holds % messages, want 2", burst.count);
    assert(burst.*[1].opcode == Wayland.WL_POINTER_FRAME, "burst[1] has opcode %, want frame", burst.*[1].opcode);
    event := Wayland.get_pointer_event(Wayland.captured_header(burst.*[0]), pointers, *sess.recv);
    x := Wayland.fixed_to_float(event.enter.surface_x);
    y := Wayland.fixed_to_float(event.enter.surface_y);
    assert(event.kind == .ENTER && x == 10 && y == 20, "burst[0] decoded as % at (%, %)", event.kind, x, y);
    assert(foreign_seen.count == 0, "% message(s) went to the foreign handler", foreign_seen.count);

    Wayland.free_captured_messages(burst);
    close(sv[0]);
    close(sv[1]);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());
    print("  PASS: pointers_info_captures_burst\n");
}

// The touch device's acquisition drain hands back the events it got during it.
test_touch_info_captures_burst :: () {
    fd_baseline := count_open_fds();
    batch: Wayland.MessageBuilder;
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    down := Wayland.Wl_Touch_Down_Args.{ serial = 1, time = 2, surface = *surface, id = 0,
                                         x = Wayland.fixed_from_float(1), y = Wayland.fixed_from_float(2) };
    Wayland.marshal(*batch, TOUCH_ID, Wayland.WL_TOUCH_DOWN, *down);
    frame: Wayland.Wl_Touch_Frame_Args;
    Wayland.marshal(*batch, TOUCH_ID, Wayland.WL_TOUCH_FRAME, *frame);
    marshal_sync_done(*batch);

    sess: Wayland.WaylandSession;
    sv := connect_fake_compositor(*sess, *batch, TOUCH_ID);
    seats := Wayland.Seat_Info.[ .{ seat = .{ id = 5 }, capabilities = cast(u32) Wayland.Wl_Seat_Capability.TOUCH } ];
    touches: [] Wayland.Touch_Info;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        touches = Wayland.get_touch_info(seats);
    }

    assert(touches.count == 1, "% touch devices, want 1", touches.count);
    assert(touches[0].burst.count == 2, "burst holds % messages, want 2", touches[0].burst.count);
    assert(touches[0].burst[0].opcode == Wayland.WL_TOUCH_DOWN && touches[0].burst[1].opcode == Wayland.WL_TOUCH_FRAME,
           "burst opcodes are % and %", touches[0].burst[0].opcode, touches[0].burst[1].opcode);
    assert(foreign_seen.count == 0, "% message(s) went to the foreign handler", foreign_seen.count);

    Wayland.free_captured_messages(*touches[0].burst);
    close(sv[0]);
    close(sv[1]);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());
    print("  PASS: touch_info_captures_burst\n");
}

// The data device's acquisition drain hands back its own events and those of
// the offers it introduces, in arrival order, each in the burst of the device
// that introduced the offer; an unrelated message still goes to the foreign
// handler.
test_data_devices_info_captures_offer_events :: () {
    OFFER_ID     :: 0xFF00_0001;
    OFFER_A_ID   :: 0xFF00_0002;
    UNRELATED_ID :: 77;
    fd_baseline := count_open_fds();
    batch: Wayland.MessageBuilder;
    offer := Wayland.Wl_Data_Offer.{ id = OFFER_ID };
    data_offer := Wayland.Wl_Data_Device_Data_Offer_Args.{ id = *offer };
    Wayland.marshal(*batch, DEVICE_ID, Wayland.WL_DATA_DEVICE_DATA_OFFER, *data_offer);
    offer_a := Wayland.Wl_Data_Offer.{ id = OFFER_A_ID };
    data_offer_a := Wayland.Wl_Data_Device_Data_Offer_Args.{ id = *offer_a };
    Wayland.marshal(*batch, DEVICE_A_ID, Wayland.WL_DATA_DEVICE_DATA_OFFER, *data_offer_a);
    for string.["text/html", "text/plain;charset=utf-8", "text/plain"] {
        mime := Wayland.Wl_Data_Offer_Offer_Args.{ mime_type = it };
        Wayland.marshal(*batch, OFFER_ID, Wayland.WL_DATA_OFFER_OFFER, *mime);
    }
    uri_list := Wayland.Wl_Data_Offer_Offer_Args.{ mime_type = "text/uri-list" };
    Wayland.marshal(*batch, OFFER_A_ID, Wayland.WL_DATA_OFFER_OFFER, *uri_list);
    unrelated: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, UNRELATED_ID, Wayland.WL_CALLBACK_DONE, *unrelated);
    selection := Wayland.Wl_Data_Device_Selection_Args.{ id = *offer };
    Wayland.marshal(*batch, DEVICE_ID, Wayland.WL_DATA_DEVICE_SELECTION, *selection);
    marshal_sync_done(*batch);

    sess: Wayland.WaylandSession;
    // get_data_devices_info allocates the manager's id, then one device per seat,
    // then the sync: MANAGER_ID, DEVICE_A_ID, DEVICE_ID, SYNC_ID.
    sv := connect_fake_compositor(*sess, *batch, MANAGER_ID);
    sess.registry = .{ id = 2 };
    array_add(*sess.globals, .{ name = 1, interface_name = "wl_data_device_manager", version = 3 });
    defer array_free(sess.globals);
    seats := Wayland.Seat_Info.[ .{ seat = .{ id = 3 } }, .{ seat = .{ id = 4 } } ];
    devices: [] Wayland.Data_Device_Info;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        devices = Wayland.get_data_devices_info(seats);
    }

    assert(devices.count == 2 && devices[0].device.id == DEVICE_A_ID && devices[1].device.id == DEVICE_ID,
           "% devices, ids % and %", devices.count, ifx devices.count then devices[0].device.id else 0,
           ifx devices.count > 1 then devices[1].device.id else 0);
    burst_a := *devices[0].burst;
    want_a := u32.[DEVICE_A_ID, OFFER_A_ID];
    assert(burst_a.count == want_a.count, "the first device's burst holds % messages, want %", burst_a.count, want_a.count);
    for burst_a.* {
        assert(it.object_id == want_a[it_index], "the first device's burst[%] is for object %, want %", it_index, it.object_id, want_a[it_index]);
    }
    burst := *devices[1].burst;
    want_objects := u32.[DEVICE_ID, OFFER_ID, OFFER_ID, OFFER_ID, DEVICE_ID];
    assert(burst.count == want_objects.count, "burst holds % messages, want %", burst.count, want_objects.count);
    for burst.* {
        assert(it.object_id == want_objects[it_index], "burst[%] is for object %, want %", it_index, it.object_id, want_objects[it_index]);
    }
    event := Wayland.get_data_offer_event(Wayland.captured_header(burst.*[2]), *sess.recv);
    assert(event.kind == .OFFER && event.offer.mime_type == "text/plain;charset=utf-8", "burst[2] decoded as % \"%\"", event.kind, event.offer.mime_type);
    assert(foreign_seen.count == 1 && foreign_seen[0] == UNRELATED_ID,
           "the foreign handler saw % message(s), first for object %", foreign_seen.count, ifx foreign_seen.count then foreign_seen[0] else 0);

    Wayland.free_captured_messages(burst_a);
    Wayland.free_captured_messages(burst);
    close(sv[0]);
    close(sv[1]);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());
    print("  PASS: data_devices_info_captures_offer_events\n");
}

// wl_acquire_input applies what each new input object got during its
// acquisition: the keyboard's focus, modifiers, a key press and repeat info;
// the pointer's enter; the data device's selection offer and its mimes. Each
// burst is replayed before the next drain, so a modifiers event that arrives
// live during the pointer drain is the state left at the end. Nothing is
// pumped: every check rests on wl_acquire_input alone.
test_acquire_input_replays_burst :: () {
    fd_baseline := count_open_fds();
    snap := snapshot_support_globals();
    defer restore_support_globals(*snap);
    saved_sigpipe := save_sigpipe();
    defer restore_sigpipe(*saved_sigpipe);   // wl_acquire_input ignores SIGPIPE process-wide
    reset_support_input_state();

    sv := make_fake_socket();
    defer close_fake_socket(*sv);   // early exits; closed explicitly before the fd count below
    batch_bytes := send_acquire_input_burst(sv[0]);

    sess: Wayland.WaylandSession;
    setup_acquire_session(*sess, sv[1]);
    defer array_free(sess.globals);

    // The descriptor number the keymap fd is received on (the lowest free).
    received_fd := dup(sv[0]);
    assert(received_fd >= 0, "dup failed, errno=%", errno());
    close(received_fd);

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        // Preload the whole burst, so every later object's events are already
        // buffered while the earlier drains run.
        while sess.recv.in_used < batch_bytes {
            bts := Wayland.wayland_receive(*sess.conn, *sess.recv);
            assert(bts > 0, "the preload read returned % (errno %) with % of % bytes buffered",
                   bts, errno(), sess.recv.in_used, batch_bytes);
        }
        WS.wl_acquire_input();
    }

    // The keyboard: keymap installed, then its burst replayed through the router.
    assert(WS.wl_input_acquired, "wl_acquire_input did not record the acquisition");
    assert(WS.wl_keyboards.count == 1 && WS.wl_keyboards[0].keyboard.id == ACQ_KEYBOARD_ID,
           "% keyboard(s) acquired, want one with id %", WS.wl_keyboards.count, ACQ_KEYBOARD_ID);
    assert(WS.wl_keymap_valid, "the acquired keymap was not installed");
    assert(WS.wl_keyboard_focused, "the acquisition's keyboard enter was not applied");
    assert(WS.wl_repeat_rate == 30 && WS.wl_repeat_delay == 400,
           "the acquisition's repeat_info was not applied: rate=% delay=%", WS.wl_repeat_rate, WS.wl_repeat_delay);
    assert(WS.wl_mods_depressed == LATER_MODS.mods_depressed
           && WS.wl_mods_latched == LATER_MODS.mods_latched
           && WS.wl_mods_locked == LATER_MODS.mods_locked,
           "the modifier state is depressed=0x% latched=0x% locked=0x%, want the modifiers sent during the pointer drain",
           formatInt(WS.wl_mods_depressed, base = 16), formatInt(WS.wl_mods_latched, base = 16),
           formatInt(WS.wl_mods_locked, base = 16));

    // The queued input, in order: the burst's modifiers and key press (decoded
    // with the burst's Caps Lock, hence Q), the live modifiers from the pointer
    // drain, the pointer's replayed enter, then the live motion from the data
    // device drain.
    events := WS.provisional_input_events;
    assert(events.count == 5, "the acquisition queued % input event(s), want 5", events.count);
    assert(events[0].kind == .MODIFIERS && events[0].modifiers.mods_locked == FOCUS_MODS.mods_locked
           && events[0].modifiers.mods_depressed == FOCUS_MODS.mods_depressed,
           "event 0 is %, want the burst's modifiers", events[0].kind);
    assert(events[1].kind == .KEY && events[1].key.keycode == 16 && events[1].key.pressed && events[1].key.keysym == #char "Q",
           "event 1 is % (keycode %, keysym 0x%), want the press of evdev 16 decoded to Q",
           events[1].kind, events[1].key.keycode, formatInt(events[1].key.keysym, base = 16));
    assert(events[2].kind == .MODIFIERS && events[2].modifiers.mods_depressed == LATER_MODS.mods_depressed,
           "event 2 is %, want the modifiers sent during the pointer drain", events[2].kind);
    assert(events[3].kind == .POINTER_ENTER && events[3].pointer_enter.x == 10 && events[3].pointer_enter.y == 20,
           "event 3 is %, want the pointer's enter at (10, 20)", events[3].kind);
    assert(events[4].kind == .POINTER_MOTION && events[4].pointer_motion.x == 30 && events[4].pointer_motion.y == 40,
           "event 4 is %, want the motion to (30, 40) sent during the data device drain", events[4].kind);
    assert(WS.wl_mouse_x == 30 && WS.wl_mouse_y == 40, "the pointer position is (%, %), want (30, 40)", WS.wl_mouse_x, WS.wl_mouse_y);
    assert(WS.wl_pointers.count == 1 && WS.wl_pointers[0].pointer.id == ACQ_POINTER_ID,
           "% pointer(s) acquired, want one with id %", WS.wl_pointers.count, ACQ_POINTER_ID);
    assert(WS.wl_touches.count == 0, "% touch device(s) acquired from a seat without touch", WS.wl_touches.count);

    // The data device: the offer tracked with its best text mime, and adopted.
    assert(WS.wl_data_devices.count == 1 && WS.wl_data_devices[0].device.id == ACQ_DEVICE_ID,
           "% data device(s) acquired, want one with id %", WS.wl_data_devices.count, ACQ_DEVICE_ID);
    assert(WS.wl_data_device_manager.id == ACQ_MGR_ID, "the data device manager is %, want %", WS.wl_data_device_manager.id, ACQ_MGR_ID);
    assert(WS.wl_dnd_version == 3, "the data device manager version is %, want 3", WS.wl_dnd_version);
    assert(WS.wl_dnd_offers.count == 1 && WS.wl_dnd_offers[0].id == OFFER_A,
           "the selection offer was not tracked (% offer(s))", WS.wl_dnd_offers.count);
    assert(WS.wl_dnd_offers[0].text_mime == "text/plain;charset=utf-8",
           "the tracked offer's best text mime is \"%\"", WS.wl_dnd_offers[0].text_mime);
    assert(WS.wl_clipboard_selection_offer == OFFER_A, "the selection offer is %, want %", WS.wl_clipboard_selection_offer, OFFER_A);

    // Every burst was replayed and freed.
    assert(WS.wl_keyboards[0].burst.count == 0 && WS.wl_pointers[0].burst.count == 0 && WS.wl_data_devices[0].burst.count == 0,
           "bursts left after acquisition: keyboard %, pointer %, data device %",
           WS.wl_keyboards[0].burst.count, WS.wl_pointers[0].burst.count, WS.wl_data_devices[0].burst.count);
    assert(sess.foreign_handler == WS.wl_route_foreign, "the session's foreign handler is not the support router");
    // Replayed: the keyboard's enter, modifiers, key and repeat_info; the
    // pointer's enter; the data device's data_offer, two mimes and selection.
    closing := ifx rec.infos.count then rec.infos[rec.infos.count - 1] else "";
    assert(contains(closing, "replayed 9 burst event(s)"), "wl_acquire_input's closing line is \"%\"", closing);

    // The requests wl_acquire_input sent, in order, and nothing more.
    requests: Wayland.ReceiveBuffer;
    slurp_requests(sv[0], *requests);
    shapes := request_shapes_in(*requests);
    expect_request(shapes, 0, REGISTRY_ID, Wayland.WL_REGISTRY_BIND, "the seat bind");
    expect_request(shapes, 1, 1, Wayland.WL_DISPLAY_SYNC, "the seats sync");
    expect_request(shapes, 2, ACQ_SEAT_ID, Wayland.WL_SEAT_GET_KEYBOARD, "the keyboard");
    expect_request(shapes, 3, 1, Wayland.WL_DISPLAY_SYNC, "the keyboards sync");
    expect_request(shapes, 4, ACQ_SEAT_ID, Wayland.WL_SEAT_GET_POINTER, "the pointer");
    expect_request(shapes, 5, 1, Wayland.WL_DISPLAY_SYNC, "the pointers sync");
    expect_request(shapes, 6, REGISTRY_ID, Wayland.WL_REGISTRY_BIND, "the manager bind");
    expect_request(shapes, 7, ACQ_MGR_ID, Wayland.WL_DATA_DEVICE_MANAGER_GET_DATA_DEVICE, "the data device");
    expect_request(shapes, 8, 1, Wayland.WL_DISPLAY_SYNC, "the data devices sync");
    assert(shapes.count == 9, "the client sent % request(s), want exactly 9", shapes.count);

    assert(fcntl(received_fd, F_GETFD) == -1, "the keymap fd (%) is still open after wl_acquire_input", received_fd);
    assert(sess.recv.in_used == batch_bytes && sess.recv.in_read == sess.recv.in_used,
           "% byte(s) of the burst remain unread", sess.recv.in_used - sess.recv.in_read);
    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);
    assert(!sess.connection_lost, "the fake compositor lost the client connection");
    close_fake_socket(*sv);
    assert(rec.errors.count == 0, "wl_acquire_input logged % error(s), first: %",
           rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 0, "wl_acquire_input warned % time(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds after wl_acquire_input: % -> %", fd_baseline, count_open_fds());

    print("  PASS: acquire_input_replays_burst\n");
}

// A selection replaced inside the acquisition burst leaves the newer offer
// current and destroys the older one on the wire; a burst that ends by clearing
// the selection leaves none, and destroys the offer it held. The seat has no
// keyboard, pointer or touch, so the data device's is the only acquisition
// roundtrip after the seat's.
test_acquire_input_replaced_and_cleared_selection :: () {
    fd_baseline := count_open_fds();
    snap := snapshot_support_globals();
    defer restore_support_globals(*snap);
    saved_sigpipe := save_sigpipe();
    defer restore_sigpipe(*saved_sigpipe);

    for clear: bool.[false, true] {
        reset_support_input_state();
        sv := make_fake_socket();
        batch_bytes := send_selection_burst(sv[0], clear);

        sess: Wayland.WaylandSession;
        sess.conn.socket_fd = sv[1];
        sess.conn.next_id   = SEL_SEAT_ID;
        sess.registry       = .{ id = REGISTRY_ID };
        array_add(*sess.globals, .{ name = 1, interface_name = "wl_seat",                version = 5 });
        array_add(*sess.globals, .{ name = 2, interface_name = "wl_data_device_manager", version = 3 });

        rec: Log_Recorder;
        ctx := context;
        ctx.wayland_session = *sess;
        ctx.logger          = record_log;
        ctx.logger_data     = *rec;
        push_context ctx {
            while sess.recv.in_used < batch_bytes {
                bts := Wayland.wayland_receive(*sess.conn, *sess.recv);
                assert(bts > 0, "the preload read returned % (errno %)", bts, errno());
            }
            WS.wl_acquire_input();
        }

        want_selection := ifx clear then cast(u32) 0 else OFFER_B;
        assert(WS.wl_clipboard_selection_offer == want_selection,
               "clear=%: the selection offer is %, want %", clear, WS.wl_clipboard_selection_offer, want_selection);
        assert(WS.wl_dnd_offers.count == ifx clear then 0 else 1,
               "clear=%: % offer(s) still tracked", clear, WS.wl_dnd_offers.count);
        if !clear {
            assert(WS.wl_dnd_offers[0].id == OFFER_B && WS.wl_dnd_offers[0].text_mime == "UTF8_STRING",
                   "the tracked offer is % with mime \"%\", want % with UTF8_STRING",
                   WS.wl_dnd_offers[0].id, WS.wl_dnd_offers[0].text_mime, OFFER_B);
        }

        requests: Wayland.ReceiveBuffer;
        slurp_requests(sv[0], *requests);
        shapes := request_shapes_in(*requests);
        expect_request(shapes, 0, REGISTRY_ID, Wayland.WL_REGISTRY_BIND, "the seat bind");
        expect_request(shapes, 1, 1, Wayland.WL_DISPLAY_SYNC, "the seats sync");
        expect_request(shapes, 2, REGISTRY_ID, Wayland.WL_REGISTRY_BIND, "the manager bind");
        expect_request(shapes, 3, SEL_MGR_ID, Wayland.WL_DATA_DEVICE_MANAGER_GET_DATA_DEVICE, "the data device");
        expect_request(shapes, 4, 1, Wayland.WL_DISPLAY_SYNC, "the data devices sync");
        expect_request(shapes, 5, OFFER_A, Wayland.WL_DATA_OFFER_DESTROY, "the first offer's destroy");
        assert(shapes.count == 6, "clear=%: the client sent % request(s), want exactly 6", clear, shapes.count);
        assert(rec.errors.count == 0 && rec.warnings.count == 0, "clear=%: % error(s), % warning(s), first error: %",
               clear, rec.errors.count, rec.warnings.count, ifx rec.errors.count then rec.errors[0] else "");

        free_log_recorder(*rec);
        array_free(sess.globals);
        close_fake_socket(*sv);
        restore_support_globals(*snap);
    }
    assert(count_open_fds() == fd_baseline, "open fds after the two acquisitions: % -> %", fd_baseline, count_open_fds());

    print("  PASS: acquire_input_replaced_and_cleared_selection\n");
}

// wl_acquire_input with no session: the router install's own diagnostic is the
// one error, nothing is marked acquired, and a later call that has a session
// acquires normally: a start that failed must not turn every later call into a
// no-op.
test_acquire_input_without_session_acquires_later :: () {
    fd_baseline := count_open_fds();
    snap := snapshot_support_globals();
    defer restore_support_globals(*snap);
    saved_sigpipe := save_sigpipe();
    defer restore_sigpipe(*saved_sigpipe);
    // The tests before this one ran wl_acquire_input; this fails if any left
    // SIGPIPE's disposition other than the one the process started with.
    assert(saved_sigpipe.sa_handler == sigpipe_at_start.sa_handler,
           "SIGPIPE's disposition changed: a test that ran wl_acquire_input did not restore it");
    reset_support_input_state();

    rec: Log_Recorder;
    defer free_log_recorder(*rec);

    no_session := context;
    no_session.wayland_session = null;
    no_session.logger          = record_log;
    no_session.logger_data     = *rec;
    push_context no_session {
        WS.wl_acquire_input();
    }
    assert(rec.errors.count == 1, "wl_acquire_input without a session logged % error(s), want 1", rec.errors.count);
    assert(contains(rec.errors[0], "no Wayland session to install the foreign-message router"),
           "the error is not the router install's diagnostic: %", rec.errors[0]);
    assert(!WS.wl_input_acquired, "a session-less wl_acquire_input left wl_input_acquired set");

    sv := make_fake_socket();
    defer close_fake_socket(*sv);
    batch_bytes := send_acquire_input_burst(sv[0]);
    sess: Wayland.WaylandSession;
    setup_acquire_session(*sess, sv[1]);
    defer array_free(sess.globals);

    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        while sess.recv.in_used < batch_bytes {
            bts := Wayland.wayland_receive(*sess.conn, *sess.recv);
            assert(bts > 0, "the preload read returned % (errno %)", bts, errno());
        }
        WS.wl_acquire_input();
    }

    assert(WS.wl_input_acquired, "the acquisition after a session-less call did not run");
    assert(WS.wl_keyboards.count == 1 && WS.wl_keyboard_focused,
           "the later acquisition produced % keyboard(s) with focus %", WS.wl_keyboards.count, WS.wl_keyboard_focused);
    assert(WS.wl_data_devices.count == 1 && WS.wl_clipboard_selection_offer == OFFER_A,
           "the later acquisition produced % data device(s) with selection offer %", WS.wl_data_devices.count, WS.wl_clipboard_selection_offer);
    assert(sess.recv.in_used == batch_bytes && sess.recv.in_read == sess.recv.in_used,
           "% byte(s) of the burst remain unread", sess.recv.in_used - sess.recv.in_read);
    close_fake_socket(*sv);
    assert(rec.errors.count == 1, "the later acquisition logged % error(s) of its own", rec.errors.count - 1);
    assert(rec.warnings.count == 0, "the two acquisitions warned % time(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds after the two acquisitions: % -> %", fd_baseline, count_open_fds());

    print("  PASS: acquire_input_without_session_acquires_later\n");
}


#scope_file

SURFACE_ID : u32 : 9;
// The object each acquisition test acquires is 7 and the drain's sync 8. The
// data-device test's manager and first device take 5 and 6 before them.
POINTER_ID  : u32 : 7;
TOUCH_ID    : u32 : 7;
MANAGER_ID  : u32 : 5;
DEVICE_A_ID : u32 : 6;
DEVICE_ID   : u32 : 7;

// An allocator that passes every call to parent and counts the blocks it has
// handed out and not yet had back.
Counting_Allocator :: struct {
    parent: Allocator;
    live: int;
}

counting_allocator_proc :: (mode: Allocator_Mode, size: s64, old_size: s64, old_memory: *void, allocator_data: *void) -> *void {
    counter := cast(*Counting_Allocator) allocator_data;
    if mode == .ALLOCATE || (mode == .RESIZE && old_memory == null)  counter.live += 1;
    if mode == .FREE && old_memory != null  counter.live -= 1;
    return counter.parent.proc(mode, size, old_size, old_memory, counter.parent.data);
}

// Object ids of the messages the fake session's foreign_handler was handed.
foreign_seen: [..] u32;

record_foreign :: (header: *Wayland.WaylandMessageHeader) {
    array_add(*foreign_seen, header.object_id);
}

marshal_sync_done :: (batch: *Wayland.MessageBuilder) {
    sync_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *sync_done);
}

// Sends batch (fds included) from the server end, sv[0], of a new socketpair;
// sess reads the client end, sv[1], which has a 2-second receive timeout. The
// server end stays open, so the requests the client sends land. The caller
// closes both. The session's next id is first_id and its foreign_handler records
// into foreign_seen, which is emptied here.
connect_fake_compositor :: (sess: *Wayland.WaylandSession, batch: *Wayland.MessageBuilder, first_id: u32) -> [2] s32 {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    assert(Wayland.wayland_send(*server, batch), "the fake compositor's send failed");

    sess.conn.socket_fd  = sv[1];
    sess.conn.next_id    = first_id;
    sess.foreign_handler = record_foreign;
    set_receive_timeout(sv[1], 2);
    array_reset(*foreign_seen);
    return sv;
}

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
// (each keyboard's burst already freed) and the descriptor number the first
// keymap fd was received on, so the caller can check it was closed.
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
    for * kbs  Wayland.free_captured_messages(*it.burst);
    return kbs, received_fd;
}

// Collects every .ERROR and .WARNING message logged while it is the context
// logger (the Error_Recorder pattern from wire_test, plus warnings, so a test can
// tell a degraded condition from a failure).
Log_Recorder :: struct {
    errors:   [..] string;
    warnings: [..] string;
    infos:    [..] string;
}

record_log :: (message: string, data: *void, info: Log_Info) {
    rec := cast(*Log_Recorder) data;
    if info.common_flags & .ERROR         array_add(*rec.errors,   copy_string(message));
    else if info.common_flags & .WARNING  array_add(*rec.warnings, copy_string(message));
    else                                  array_add(*rec.infos,    copy_string(message));
}

free_log_recorder :: (rec: *Log_Recorder) {
    for rec.errors    free(it);
    for rec.warnings  free(it);
    for rec.infos     free(it);
    array_free(rec.errors);
    array_free(rec.warnings);
    array_free(rec.infos);
}

// ── wl_acquire_input against a fake compositor ──

REGISTRY_ID : u32 : 2;
OFFER_A     : u32 : 0xFF000001;
OFFER_B     : u32 : 0xFF000002;

// The keycodes the keyboard's enter says are held, as the wire carries the
// array: one uint32 per keycode, in native byte order.
ENTER_KEYCODES :: u32.[16, 17];
enter_keys_wire_bytes :: () -> [8] u8 {
    bytes: [8] u8;
    for ENTER_KEYCODES  Wayland.write_u32(bytes.data + 4 * it_index, it);
    return bytes;
}

// The modifiers the keyboard's burst carries (Caps Lock among them), and the
// ones the compositor sends while the pointer is being acquired.
FOCUS_MODS :: Wayland.Wl_Keyboard_Modifiers_Args.{ serial = 9,  mods_depressed = 0x40, mods_latched = 0x80, mods_locked = 0x02, group = 2 };
LATER_MODS :: Wayland.Wl_Keyboard_Modifiers_Args.{ serial = 12, mods_depressed = 0x04, mods_latched = 0,    mods_locked = 0,    group = 0 };

// The selection offer's mimes, the best last.
ACQ_MIMES :: string.["text/plain", "text/plain;charset=utf-8"];

// Object ids of the roundtrips wl_acquire_input makes from one seat with a
// keyboard and a pointer: the seat and its sync, the keyboard and its sync, the
// pointer and its sync, then the data device manager, the data device and their
// sync (no touch, so no touch roundtrip).
ACQ_SEAT_ID        : u32 : 10;
ACQ_SEATS_SYNC     : u32 : 11;
ACQ_KEYBOARD_ID    : u32 : 12;
ACQ_KEYBOARDS_SYNC : u32 : 13;
ACQ_POINTER_ID     : u32 : 14;
ACQ_POINTERS_SYNC  : u32 : 15;
ACQ_MGR_ID         : u32 : 16;
ACQ_DEVICE_ID      : u32 : 17;
ACQ_DEVICES_SYNC   : u32 : 18;

// The same for a seat with no keyboard, pointer or touch.
SEL_SEAT_ID      : u32 : 10;
SEL_SEATS_SYNC   : u32 : 11;
SEL_MGR_ID       : u32 : 12;
SEL_DEVICE_ID    : u32 : 13;
SEL_DEVICES_SYNC : u32 : 14;

// Writes, from the server end server_fd, everything wl_acquire_input's
// roundtrips get from a compositor, in wire order: the seat's capabilities
// (keyboard and pointer) and sync; the keyboard's keymap, enter, modifiers
// (FOCUS_MODS), a press of evdev 16, repeat_info (30, 400) and sync; the
// pointer's enter at (10, 20), a keyboard modifiers (LATER_MODS) and the
// pointer sync; the data device's data_offer (OFFER_A), the offer's mimes,
// selection, a pointer motion to (30, 40) and the sync. Returns the byte count.
send_acquire_input_burst :: (server_fd: s32) -> u32 {
    keymap_fd := make_keymap_memfd(SAMPLE_KEYMAP);
    server := Wayland.Connection.{ socket_fd = server_fd, next_id = 2 };
    batch: Wayland.MessageBuilder;
    done: Wayland.Wl_Callback_Done_Args;

    caps := Wayland.Wl_Seat_Capabilities_Args.{
        capabilities = cast(u32) (Wayland.Wl_Seat_Capability.KEYBOARD | Wayland.Wl_Seat_Capability.POINTER),
    };
    Wayland.marshal(*batch, ACQ_SEAT_ID, Wayland.WL_SEAT_CAPABILITIES, *caps);
    Wayland.marshal(*batch, ACQ_SEATS_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    keymap := Wayland.Wl_Keyboard_Keymap_Args.{
        format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1,
        fd     = cast(Wayland.Fd) keymap_fd,
        size   = cast(u32) SAMPLE_KEYMAP.count,
    };
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_KEYMAP, *keymap);
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    keys := enter_keys_wire_bytes();
    enter := Wayland.Wl_Keyboard_Enter_Args.{ serial = 8, surface = *surface, keys = keys };
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_ENTER, *enter);
    focus_mods := FOCUS_MODS;
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_MODIFIERS, *focus_mods);
    press := Wayland.Wl_Keyboard_Key_Args.{ serial = 10, time = 100, key = 16, state = cast(u32) Wayland.Wl_Keyboard_Key_State.PRESSED };
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_KEY, *press);
    repeat_info := Wayland.Wl_Keyboard_Repeat_Info_Args.{ rate = 30, delay = 400 };
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_REPEAT_INFO, *repeat_info);
    Wayland.marshal(*batch, ACQ_KEYBOARDS_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    pointer_enter := Wayland.Wl_Pointer_Enter_Args.{ serial = 11, surface = *surface,
                                                     surface_x = Wayland.fixed_from_float(10), surface_y = Wayland.fixed_from_float(20) };
    Wayland.marshal(*batch, ACQ_POINTER_ID, Wayland.WL_POINTER_ENTER, *pointer_enter);
    later_mods := LATER_MODS;
    Wayland.marshal(*batch, ACQ_KEYBOARD_ID, Wayland.WL_KEYBOARD_MODIFIERS, *later_mods);
    Wayland.marshal(*batch, ACQ_POINTERS_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    offer_a := Wayland.Wl_Data_Offer.{ id = OFFER_A };
    data_offer := Wayland.Wl_Data_Device_Data_Offer_Args.{ id = *offer_a };
    Wayland.marshal(*batch, ACQ_DEVICE_ID, Wayland.WL_DATA_DEVICE_DATA_OFFER, *data_offer);
    for ACQ_MIMES {
        advertised := Wayland.Wl_Data_Offer_Offer_Args.{ mime_type = it };
        Wayland.marshal(*batch, OFFER_A, Wayland.WL_DATA_OFFER_OFFER, *advertised);
    }
    selection := Wayland.Wl_Data_Device_Selection_Args.{ id = *offer_a };
    Wayland.marshal(*batch, ACQ_DEVICE_ID, Wayland.WL_DATA_DEVICE_SELECTION, *selection);
    motion := Wayland.Wl_Pointer_Motion_Args.{ time = 101,
                                               surface_x = Wayland.fixed_from_float(30), surface_y = Wayland.fixed_from_float(40) };
    Wayland.marshal(*batch, ACQ_POINTER_ID, Wayland.WL_POINTER_MOTION, *motion);
    Wayland.marshal(*batch, ACQ_DEVICES_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    batch_bytes := batch.out_used;
    assert(Wayland.wayland_send(*server, *batch), "the fake compositor's send failed");
    close(keymap_fd);  // the kernel duplicated it into the stream
    return batch_bytes;
}

// Writes, from server_fd, the roundtrips of a seat with no keyboard, pointer or
// touch: its capabilities (none) and sync; the data device's data_offer
// (OFFER_A), a mime and selection of it; then either a second offer (OFFER_B)
// selected in its place, or (clear) a selection of no offer; then the sync.
// Returns the byte count.
send_selection_burst :: (server_fd: s32, clear: bool) -> u32 {
    server := Wayland.Connection.{ socket_fd = server_fd, next_id = 2 };
    batch: Wayland.MessageBuilder;
    done: Wayland.Wl_Callback_Done_Args;
    caps: Wayland.Wl_Seat_Capabilities_Args;
    Wayland.marshal(*batch, SEL_SEAT_ID, Wayland.WL_SEAT_CAPABILITIES, *caps);
    Wayland.marshal(*batch, SEL_SEATS_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    offer_a    := Wayland.Wl_Data_Offer.{ id = OFFER_A };
    offer_b    := Wayland.Wl_Data_Offer.{ id = OFFER_B };
    null_offer := Wayland.Wl_Data_Offer.{ id = 0 };   // a null object is id 0 on the wire
    first := Wayland.Wl_Data_Device_Data_Offer_Args.{ id = *offer_a };
    Wayland.marshal(*batch, SEL_DEVICE_ID, Wayland.WL_DATA_DEVICE_DATA_OFFER, *first);
    plain := Wayland.Wl_Data_Offer_Offer_Args.{ mime_type = "text/plain" };
    Wayland.marshal(*batch, OFFER_A, Wayland.WL_DATA_OFFER_OFFER, *plain);
    select_a := Wayland.Wl_Data_Device_Selection_Args.{ id = *offer_a };
    Wayland.marshal(*batch, SEL_DEVICE_ID, Wayland.WL_DATA_DEVICE_SELECTION, *select_a);
    if clear {
        select_none := Wayland.Wl_Data_Device_Selection_Args.{ id = *null_offer };
        Wayland.marshal(*batch, SEL_DEVICE_ID, Wayland.WL_DATA_DEVICE_SELECTION, *select_none);
    } else {
        second := Wayland.Wl_Data_Device_Data_Offer_Args.{ id = *offer_b };
        Wayland.marshal(*batch, SEL_DEVICE_ID, Wayland.WL_DATA_DEVICE_DATA_OFFER, *second);
        utf8 := Wayland.Wl_Data_Offer_Offer_Args.{ mime_type = "UTF8_STRING" };
        Wayland.marshal(*batch, OFFER_B, Wayland.WL_DATA_OFFER_OFFER, *utf8);
        select_b := Wayland.Wl_Data_Device_Selection_Args.{ id = *offer_b };
        Wayland.marshal(*batch, SEL_DEVICE_ID, Wayland.WL_DATA_DEVICE_SELECTION, *select_b);
    }
    Wayland.marshal(*batch, SEL_DEVICES_SYNC, Wayland.WL_CALLBACK_DONE, *done);

    batch_bytes := batch.out_used;
    assert(Wayland.wayland_send(*server, *batch), "the fake compositor's send failed");
    return batch_bytes;
}

// The session wl_acquire_input finds: the registry its binds are addressed to,
// one wl_seat and one wl_data_device_manager global, ids allocated from
// ACQ_SEAT_ID, reading client_fd. The caller frees sess.globals.
setup_acquire_session :: (sess: *Wayland.WaylandSession, client_fd: s32) {
    sess.conn.socket_fd = client_fd;
    sess.conn.next_id   = ACQ_SEAT_ID;
    sess.registry       = .{ id = REGISTRY_ID };
    array_add(*sess.globals, .{ name = 1, interface_name = "wl_seat",                version = 5 });
    array_add(*sess.globals, .{ name = 2, interface_name = "wl_data_device_manager", version = 3 });
}

// SIGPIPE's disposition when main started, before any test ran wl_acquire_input.
sigpipe_at_start: sigaction_t;

// SIGPIPE's disposition, saved for a test that calls wl_acquire_input, which
// ignores the signal process-wide; restore_sigpipe puts it back.
save_sigpipe :: () -> sigaction_t {
    saved: sigaction_t;
    rc := sigaction(SIGPIPE, null, *saved);
    assert(rc == 0, "querying SIGPIPE's disposition failed, errno=%", errno());
    return saved;
}

restore_sigpipe :: (saved: *sigaction_t) {
    rc := sigaction(SIGPIPE, saved, null);
    assert(rc == 0, "restoring SIGPIPE's disposition failed, errno=%", errno());
}

// The support-layer globals the acquisition tests change, saved by value so each
// test puts them back: one test's focused keyboard or tracked offer must not
// mask the next test's defect. The queued input is not saved: a snapshot
// requires it empty, and restoring empties it.
Support_Globals_Snapshot :: struct {
    input_acquired:      bool;
    keyboards:           [] Wayland.Keyboard_Info;
    keymap:              Wayland.Keymap;
    keymap_valid:        bool;
    mods_depressed:      u32;
    mods_latched:        u32;
    mods_locked:         u32;
    repeat_rate:         s32;
    repeat_delay:        s32;
    repeat_key_valid:    bool;
    repeat_key:          WS.Wl_Key_Event;
    repeat_press_time:   float64;
    repeat_count:        int;
    last_input_serial:   u32;
    keyboard_focused:    bool;
    pointers:            [] Wayland.Pointer_Info;
    mouse_x:             float;
    mouse_y:             float;
    touches:             [] Wayland.Touch_Info;
    data_devices:        [] Wayland.Data_Device_Info;
    data_device_manager: Wayland.Wl_Data_Device_Manager;
    dnd_version:         u32;
    dnd_offers:          [..] WS.Wl_Dnd_Offer;
    selection_offer:     u32;
    clipboard_source:    u32;
}

snapshot_support_globals :: () -> Support_Globals_Snapshot {
    s: Support_Globals_Snapshot;
    s.input_acquired      = WS.wl_input_acquired;
    s.keyboards           = WS.wl_keyboards;
    s.keymap              = WS.wl_keymap;
    s.keymap_valid        = WS.wl_keymap_valid;
    s.mods_depressed      = WS.wl_mods_depressed;
    s.mods_latched        = WS.wl_mods_latched;
    s.mods_locked         = WS.wl_mods_locked;
    s.repeat_rate         = WS.wl_repeat_rate;
    s.repeat_delay        = WS.wl_repeat_delay;
    s.repeat_key_valid    = WS.wl_repeat_key_valid;
    s.repeat_key          = WS.wl_repeat_key;
    s.repeat_press_time   = WS.wl_repeat_press_time;
    s.repeat_count        = WS.wl_repeat_count;
    s.last_input_serial   = WS.wl_last_input_serial;
    s.keyboard_focused    = WS.wl_keyboard_focused;
    s.pointers            = WS.wl_pointers;
    s.mouse_x             = WS.wl_mouse_x;
    s.mouse_y             = WS.wl_mouse_y;
    s.touches             = WS.wl_touches;
    s.data_devices        = WS.wl_data_devices;
    s.data_device_manager = WS.wl_data_device_manager;
    s.dnd_version         = WS.wl_dnd_version;
    s.dnd_offers          = WS.wl_dnd_offers;
    s.selection_offer     = WS.wl_clipboard_selection_offer;
    s.clipboard_source    = WS.wl_clipboard_source;
    assert(WS.provisional_input_events.count == 0,
           "a test before this one left % input event(s) queued", WS.provisional_input_events.count);
    return s;
}

// Puts the saved globals back. Arrays a test grew with the context allocator
// are freed first, so nothing a test allocated outlives it.
restore_support_globals :: (s: *Support_Globals_Snapshot) {
    if WS.wl_keyboards.data    != s.keyboards.data     array_free(WS.wl_keyboards);
    if WS.wl_pointers.data     != s.pointers.data      array_free(WS.wl_pointers);
    if WS.wl_touches.data      != s.touches.data       array_free(WS.wl_touches);
    if WS.wl_data_devices.data != s.data_devices.data  array_free(WS.wl_data_devices);
    if WS.wl_dnd_offers.data   != s.dnd_offers.data    array_free(WS.wl_dnd_offers);

    WS.wl_input_acquired      = s.input_acquired;
    WS.wl_keyboards           = s.keyboards;
    WS.wl_keymap              = s.keymap;
    WS.wl_keymap_valid        = s.keymap_valid;
    WS.wl_mods_depressed      = s.mods_depressed;
    WS.wl_mods_latched        = s.mods_latched;
    WS.wl_mods_locked         = s.mods_locked;
    WS.wl_repeat_rate         = s.repeat_rate;
    WS.wl_repeat_delay        = s.repeat_delay;
    WS.wl_repeat_key_valid    = s.repeat_key_valid;
    WS.wl_repeat_key          = s.repeat_key;
    WS.wl_repeat_press_time   = s.repeat_press_time;
    WS.wl_repeat_count        = s.repeat_count;
    WS.wl_last_input_serial   = s.last_input_serial;
    WS.wl_keyboard_focused    = s.keyboard_focused;
    WS.wl_pointers            = s.pointers;
    WS.wl_mouse_x             = s.mouse_x;
    WS.wl_mouse_y             = s.mouse_y;
    WS.wl_touches             = s.touches;
    WS.wl_data_devices        = s.data_devices;
    WS.wl_data_device_manager = s.data_device_manager;
    WS.wl_dnd_version         = s.dnd_version;
    WS.wl_dnd_offers          = s.dnd_offers;
    WS.wl_clipboard_selection_offer = s.selection_offer;
    WS.wl_clipboard_source    = s.clipboard_source;
    WS.wl_clear_input_events();
}

// The support layer as a process that has acquired nothing finds it. Arrays are
// replaced, not freed: restore_support_globals frees what a test grew.
reset_support_input_state :: () {
    WS.wl_input_acquired      = false;
    WS.wl_keyboards           = .[];
    WS.wl_keymap_valid        = false;
    WS.wl_mods_depressed      = 0;
    WS.wl_mods_latched        = 0;
    WS.wl_mods_locked         = 0;
    WS.wl_repeat_rate         = 25;
    WS.wl_repeat_delay        = 600;
    WS.wl_repeat_key_valid    = false;
    WS.wl_keyboard_focused    = false;
    WS.wl_pointers            = .[];
    WS.wl_mouse_x             = 0;
    WS.wl_mouse_y             = 0;
    WS.wl_touches             = .[];
    WS.wl_data_devices        = .[];
    WS.wl_data_device_manager = .{};
    WS.wl_dnd_version         = 0;
    no_offers: [..] WS.Wl_Dnd_Offer;
    WS.wl_dnd_offers          = no_offers;
    WS.wl_clipboard_selection_offer = 0;
    WS.wl_clipboard_source    = 0;
    WS.wl_clear_input_events();
}

// A socketpair with a 2-second receive timeout on both ends, so a bug is a
// failed read, not a hung suite: [0] plays the compositor, [1] the client.
make_fake_socket :: () -> [2] s32 {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    set_receive_timeout(sv[0], 2);
    set_receive_timeout(sv[1], 2);
    return sv;
}

// Closes both ends and blanks them, so a second call (a defer after an explicit
// close) closes nothing the kernel has since reused.
close_fake_socket :: (sv: *[2] s32) {
    for end: 0..1 {
        if sv.*[end] >= 0 {
            close(sv.*[end]);
            sv.*[end] = -1;
        }
    }
}

// Reads every byte the client has queued on the compositor's end without
// blocking: the client call has returned, so its requests are all in the socket.
slurp_requests :: (fd: s32, buf: *Wayland.ReceiveBuffer) {
    while true {
        assert(buf.in_used < buf.in_buf.count, "the client queued more than % bytes of requests", buf.in_buf.count);
        n := Socket.recv(fd, buf.in_buf.data + buf.in_used, buf.in_buf.count - buf.in_used, .DONTWAIT);
        if n == 0  return;   // the peer closed
        if n < 0 {
            assert(errno() == EAGAIN, "reading the client's requests failed with errno %", errno());
            return;
        }
        buf.in_used += cast(u32) n;
    }
}

Request_Shape :: struct {
    object_id: u32;
    opcode:    u16;
}

Request_Shapes :: struct {
    items: [16] Request_Shape;
    count: int;
}

// Every complete message in buf as its (object id, opcode), in wire order.
request_shapes_in :: (buf: *Wayland.ReceiveBuffer) -> Request_Shapes {
    shapes: Request_Shapes;
    msg, _ := Wayland.receive_peek_message(buf);
    while msg != null {
        assert(shapes.count < shapes.items.count, "more than % requests buffered", shapes.items.count);
        object_id, opcode, msg_size := Wayland.unpack_header(msg);
        shapes.items[shapes.count] = .{ object_id = object_id, opcode = opcode };
        shapes.count += 1;
        Wayland.receive_consume_message(buf, msg_size);
        msg, _ = Wayland.receive_peek_message(buf);
    }
    return shapes;
}

// Asserts that request number index is addressed to object_id with opcode.
expect_request :: (shapes: Request_Shapes, index: int, object_id: u32, opcode: u16, what: string) {
    assert(index < shapes.count, "the client sent only % request(s); request % (%) is missing", shapes.count, index, what);
    got := shapes.items[index];
    assert(got.object_id == object_id && got.opcode == opcode,
           "request % is (object %, opcode %), want % (object %, opcode %)",
           index, got.object_id, got.opcode, what, object_id, opcode);
}
