// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// The session's two readers, the `for session()` iterator and Wayland_Support's
// pump. Zombies: an fd-carrying event the compositor sent to an object this
// client has already destroyed (a dmabuf feedback, a wl_data_source) is decoded
// and its fd closed, so the fd FIFO stays in step with the messages, until
// wl_display.delete_id retires the object. Connection loss: a closed peer is
// logged once and ends every later read. Most tests play the compositor on the
// server end of a socketpair.

#import "Basic";
#import "POSIX";
#import "String";
// By name, as input_test does: Wayland_Support reaches wayland by name, and the
// two must share one instance of it.
Wayland :: #import "wayland";
WS      :: #import "Wayland_Support";
Socket  :: #import "Socket";
#load "fixtures/receive_timeout.jai";
#load "fixtures/open_fds.jai";
#load "fixtures/xkb_sample_keymap.jai";

main :: () {
    print("=== Session Tests ===\n\n");

    test_feedback_zombie_closes_late_format_table();
    test_delete_id_retires_zombie();
    test_full_zombie_table_evicts_oldest();
    test_retire_keeps_destroy_order();
    test_feedback_roundtrip_connection_lost_still_notes_zombie();
    test_data_source_zombie_closes_late_send();
    test_zombie_nonfd_event_leaves_fifo_alone();
    test_live_keymap_after_zombie_event_gets_own_fd();
    test_zombie_format_table_without_fd_is_one_pop_error();
    test_zombie_data_source_send_without_fd_is_one_pop_error();
    test_delete_id_during_feedback_roundtrip();
    test_iterator_eof_logged_once_and_idempotent();
    test_pump_eof_logged_once_and_idempotent();
    test_session_discover_globals_keeps_trailing_message();
    test_session_discover_globals_refuses_a_second_call();
    test_end_session_closes_unread_fds();

    print("\n=== All session tests passed ===\n");
}

DMABUF_ID   :: 6;
SURFACE_ID  :: 9;
FEEDBACK_ID :: 50;
SYNC_ID     :: 51;
END_ID      :: 52;

// The compositor queues a second FORMAT_TABLE for the feedback before it reads
// the destroy, in the same write as the roundtrip's sync. get_surface_dmabuf_feedback
// stops at its sync and destroys the feedback; the next drain must close the late
// table's fd (here a pipe's write end, so the close shows as EOF on the read end)
// and leave the fd FIFO drained.
test_feedback_zombie_closes_late_format_table :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    late_pipe := make_pipe();
    defer close(late_pipe[0]);

    table_bytes: [16] u8;
    table := make_memfd_with(table_bytes);

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    first_table := Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Format_Table_Args.{ fd = cast(Wayland.Fd) table, size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *first_table);
    feedback_done: Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Done_Args;
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    late_table := Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Format_Table_Args.{ fd = cast(Wayland.Fd) late_pipe[1], size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *late_table);
    Wayland.marshal(*batch, END_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(table);
    close(late_pipe[1]);  // the client's received copy is now the only write end

    sess := fake_session(sv[1], next_id = FEEDBACK_ID);
    dmabuf  := Wayland.Zwp_Linux_Dmabuf_V1.{ id = DMABUF_ID };
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    ok: bool;
    seen: [..] u32;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        _, ok = Wayland.get_surface_dmabuf_feedback(*dmabuf, *surface);
        assert(Wayland.find_zombie(*sess, FEEDBACK_ID) >= 0, "the destroyed feedback was not noted as a zombie");
        seen = drain_until(*sess, END_ID);
    }

    assert(ok, "the feedback roundtrip did not complete");
    assert(array_find(seen, END_ID), "the drain stopped before object %: saw %", END_ID, seen);
    assert(reads_eof_within(late_pipe[0], 1000), "the late FORMAT_TABLE's fd is still open in the client");
    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);

    print("  PASS: feedback_zombie_closes_late_format_table\n");
}

// Once the compositor confirms a destroy with wl_display.delete_id, the id is no
// longer a zombie: the delete_id itself still reaches the drain, and so does a
// later message to that id.
test_delete_id_retires_zombie :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    delete_id := Wayland.Wl_Display_Delete_Id_Args.{ id = FEEDBACK_ID };
    Wayland.marshal(*batch, 1, Wayland.WL_DISPLAY_DELETE_ID, *delete_id);
    feedback_done: Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Done_Args;
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, 53, Wayland.WL_CALLBACK_DONE, *callback_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");

    sess := fake_session(sv[1], next_id = 2);
    Wayland.note_zombie(*sess, FEEDBACK_ID, .DMABUF_FEEDBACK);
    seen: [..] u32;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        seen = drain_until(*sess, 53);
    }

    assert(Wayland.find_zombie(*sess, FEEDBACK_ID) == -1, "delete_id did not retire the zombie");
    assert(array_find(seen, 1), "the drain never saw the delete_id: saw %", seen);
    assert(array_find(seen, FEEDBACK_ID), "a message to the retired id did not reach the drain: saw %", seen);

    print("  PASS: delete_id_retires_zombie\n");
}

// The table holds MAX_ZOMBIES (32). A 33rd destroy forgets the oldest, with one
// warning naming it, and keeps the rest in destroy order.
test_full_zombie_table_evicts_oldest :: () {
    sess: Wayland.WaylandSession;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        for id: 100..132  Wayland.note_zombie(*sess, cast(u32) id, .DMABUF_FEEDBACK);
    }

    assert(rec.warnings.count == 1, "a full zombie table should warn once, warned % times", rec.warnings.count);
    assert(contains(rec.warnings[0], "100"), "the warning should name the forgotten id 100: %", rec.warnings[0]);
    assert(rec.errors.count == 0, "a full zombie table logged % error(s)", rec.errors.count);
    assert(Wayland.find_zombie(*sess, 100) == -1, "the oldest zombie was kept");
    assert(Wayland.find_zombie(*sess, 101) == 0, "id 101 should now be the oldest, at %", Wayland.find_zombie(*sess, 101));
    assert(Wayland.find_zombie(*sess, 132) == 31, "id 132 should be the newest, at %", Wayland.find_zombie(*sess, 132));

    print("  PASS: full_zombie_table_evicts_oldest\n");
}

// Retiring a zombie from the middle keeps the others in destroy order, so the
// entry a full table forgets is always the oldest.
test_retire_keeps_destroy_order :: () {
    sess: Wayland.WaylandSession;
    Wayland.note_zombie(*sess, 11, .DMABUF_FEEDBACK);
    Wayland.note_zombie(*sess, 12, .DATA_SOURCE);
    Wayland.note_zombie(*sess, 13, .DMABUF_FEEDBACK);

    payload: [4] u8;
    Wayland.write_u32(payload.data, 12);
    header := Wayland.WaylandMessageHeader.{
        object_id = 1, opcode = Wayland.WL_DISPLAY_DELETE_ID, msg_size = 12, payload = payload.data,
    };
    drained := Wayland.drain_zombie_message(*sess, *header);

    assert(!drained, "a delete_id must stay the reader's message");
    assert(sess.zombie_count == 2, "zombie_count = %", sess.zombie_count);
    assert(sess.zombies[0].id == 11 && sess.zombies[1].id == 13,
           "destroy order lost: % then %", sess.zombies[0].id, sess.zombies[1].id);

    print("  PASS: retire_keeps_destroy_order\n");
}

// The compositor goes away in the middle of the feedback roundtrip. The call
// fails without crashing, the feedback is still noted as a zombie, and every fd
// the client received is closed.
test_feedback_roundtrip_connection_lost_still_notes_zombie :: () {
    sv := make_socketpair();
    defer close(sv[1]);

    table_bytes: [16] u8;
    table := make_memfd_with(table_bytes);
    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    first_table := Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Format_Table_Args.{ fd = cast(Wayland.Fd) table, size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *first_table);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(table);
    close(sv[0]);  // the compositor goes away

    sess := fake_session(sv[1], next_id = FEEDBACK_ID);
    dmabuf  := Wayland.Zwp_Linux_Dmabuf_V1.{ id = DMABUF_ID };
    surface := Wayland.Wl_Surface.{ id = SURFACE_ID };
    fds_before := count_open_fds();

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        _, ok = Wayland.get_surface_dmabuf_feedback(*dmabuf, *surface);
    }

    assert(!ok, "a roundtrip cut short reported success");
    assert(sess.connection_lost, "the lost connection was not noticed");
    assert(rec.errors.count >= 1, "the lost connection was not logged");
    assert(Wayland.find_zombie(*sess, FEEDBACK_ID) >= 0, "the feedback was not noted as a zombie");
    fds_after := count_open_fds();
    assert(fds_after == fds_before, "% fds open before the call, % after", fds_before, fds_after);

    print("  PASS: feedback_roundtrip_connection_lost_still_notes_zombie\n");
}

// Another client pastes this client's selection just as this one gives it up:
// the compositor's wl_data_source.send reaches a destroyed source.
// Wayland_Support's pump must close the paste fd (the paster then reads an empty
// selection) instead of stranding it.
test_data_source_zombie_closes_late_send :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    paste_pipe := make_pipe();
    defer close(paste_pipe[0]);

    sess := fake_session(sv[1], next_id = 2);
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        WS.wl_clipboard_source = 60;
        WS.wl_clipboard_release_source();
    }

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    send := Wayland.Wl_Data_Source_Send_Args.{ mime_type = "text/plain;charset=utf-8", fd = cast(Wayland.Fd) paste_pipe[1] };
    Wayland.marshal(*batch, 60, Wayland.WL_DATA_SOURCE_SEND, *send);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(paste_pipe[1]);

    push_context ctx {
        WS.wl_pump_timed(2000);
    }

    assert(!sess.connection_lost, "the pump lost the connection");
    assert(reads_eof_within(paste_pipe[0], 1000), "the late paste fd is still open in the client");
    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);

    print("  PASS: data_source_zombie_closes_late_send\n");
}

// A zombie's event that carries no fd (a feedback's done) pops nothing: the fd
// of the live keymap behind it is still at the head of the FIFO when that
// message comes up, through the iterator, and reaches the keyboard through the
// pump.
test_zombie_nonfd_event_leaves_fifo_alone :: () {
    fd_baseline := count_open_fds();
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;

    {   // The iterator.
        sv := make_socketpair();
        defer { close(sv[0]); close(sv[1]); }
        send_zombie_done_then_keymap(sv[0]);
        sess := fake_session(sv[1], next_id = 2);
        Wayland.note_zombie(*sess, FEEDBACK_ID, .DMABUF_FEEDBACK);

        fds_queued_at_keymap: u32 = 99;
        keymap_fd: s32 = -1;
        body_saw_zombie := false;
        ctx.wayland_session = *sess;
        push_context ctx {
            using Wayland;
            for sess {
                if it.object_id == FEEDBACK_ID  body_saw_zombie = true;
                if it.object_id == LIVE_KEYBOARD_ID {
                    fds_queued_at_keymap = sess.recv.in_fds_count - sess.recv.in_fds_read;
                    keymap_fd = receive_pop_fd(*sess.recv);
                }
                if it.object_id == END_ID  break;
            }
        }
        assert(!body_saw_zombie, "the zombie's event reached the loop body instead of the drain");
        assert(fds_queued_at_keymap == 1, "% fds queued when the keymap came up, want its own 1", fds_queued_at_keymap);
        assert(keymap_fd >= 0 && fcntl(keymap_fd, F_GETFD) != -1, "the keymap's fd (%) is not open", keymap_fd);
        _, ok := Wayland.parse_keymap_fd(cast(Wayland.Fd) keymap_fd, cast(u32) SAMPLE_KEYMAP.count);
        assert(ok, "the fd the keymap popped does not hold the keymap");
        close(keymap_fd);
        assert(Wayland.find_zombie(*sess, FEEDBACK_ID) >= 0, "a late event retired the zombie");
    }

    {   // The pump.
        sv := make_socketpair();
        defer { close(sv[0]); close(sv[1]); }
        send_zombie_done_then_keymap(sv[0]);
        sess := fake_session(sv[1], next_id = 2);
        Wayland.note_zombie(*sess, FEEDBACK_ID, .DMABUF_FEEDBACK);
        use_live_keyboard();
        defer restore_keyboard_globals();

        ctx.wayland_session = *sess;
        push_context ctx {
            WS.wl_pump_timed(2000);
        }
        assert(WS.wl_keymap_valid, "the live keymap did not parse after a zombie's fd-less event");
        assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
               "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);
    }

    assert(rec.errors.count == 0, "logged % error(s), first: %", rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 0, "logged % warning(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: zombie_nonfd_event_leaves_fifo_alone\n");
}

// A zombie's format_table (fd A, a pipe's write end) and a live keymap (fd B)
// arrive in one read. The drain closes A, and the keymap gets B, not A: through
// the iterator its pop returns the keymap memfd, and through the pump the
// keyboard's keymap parses.
test_live_keymap_after_zombie_event_gets_own_fd :: () {
    fd_baseline := count_open_fds();
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;

    {   // The iterator.
        sv := make_socketpair();
        defer { close(sv[0]); close(sv[1]); }
        table_pipe := make_pipe();
        defer close(table_pipe[0]);
        send_zombie_table_then_keymap(sv[0], table_pipe[1]);
        sess := fake_session(sv[1], next_id = 2);
        Wayland.note_zombie(*sess, FEEDBACK_ID, .DMABUF_FEEDBACK);

        keymap_fd: s32 = -1;
        ctx.wayland_session = *sess;
        push_context ctx {
            using Wayland;
            for sess {
                if it.object_id == LIVE_KEYBOARD_ID  keymap_fd = receive_pop_fd(*sess.recv);
                if it.object_id == END_ID  break;
            }
        }
        assert(reads_eof_within(table_pipe[0], 1000), "the zombie's format-table fd is still open");
        _, ok := Wayland.parse_keymap_fd(cast(Wayland.Fd) keymap_fd, cast(u32) SAMPLE_KEYMAP.count);
        assert(ok, "the keymap popped fd %, which does not hold the keymap", keymap_fd);
        close(keymap_fd);
    }

    {   // The pump.
        sv := make_socketpair();
        defer { close(sv[0]); close(sv[1]); }
        table_pipe := make_pipe();
        defer close(table_pipe[0]);
        send_zombie_table_then_keymap(sv[0], table_pipe[1]);
        sess := fake_session(sv[1], next_id = 2);
        Wayland.note_zombie(*sess, FEEDBACK_ID, .DMABUF_FEEDBACK);
        use_live_keyboard();
        defer restore_keyboard_globals();

        ctx.wayland_session = *sess;
        push_context ctx {
            WS.wl_pump_timed(2000);
        }
        assert(reads_eof_within(table_pipe[0], 1000), "the zombie's format-table fd is still open");
        assert(WS.wl_keymap_valid, "the live keyboard's keymap did not parse: it did not get its own fd");
        assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
               "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);
    }

    assert(rec.errors.count == 0, "logged % error(s), first: %", rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 0, "logged % warning(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: live_keymap_after_zombie_event_gets_own_fd\n");
}

// A zombie's format_table whose fd never arrived pops -1 from the empty FIFO:
// one logged error, from the pop, and no close(-1) (which would leave errno at
// EBADF). Through the iterator and through the pump.
test_zombie_format_table_without_fd_is_one_pop_error :: () {
    batch: Wayland.MessageBuilder;
    table := Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Format_Table_Args.{ fd = cast(Wayland.Fd) 0, size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *table);
    check_zombie_event_without_fd(*batch, FEEDBACK_ID, .DMABUF_FEEDBACK);
    print("  PASS: zombie_format_table_without_fd_is_one_pop_error\n");
}

// The same for a wl_data_source zombie's send whose fd never arrived.
test_zombie_data_source_send_without_fd_is_one_pop_error :: () {
    SOURCE_ID :: 60;
    batch: Wayland.MessageBuilder;
    send := Wayland.Wl_Data_Source_Send_Args.{ mime_type = "text/plain;charset=utf-8", fd = cast(Wayland.Fd) 0 };
    Wayland.marshal(*batch, SOURCE_ID, Wayland.WL_DATA_SOURCE_SEND, *send);
    check_zombie_event_without_fd(*batch, SOURCE_ID, .DATA_SOURCE);
    print("  PASS: zombie_data_source_send_without_fd_is_one_pop_error\n");
}

// A wl_display.delete_id for an earlier zombie arrives while a feedback
// roundtrip waits for its sync, with Wayland_Support's router installed as the
// foreign handler. The iterator retires the earlier zombie, and the roundtrip's
// own feedback is the one zombie left.
test_delete_id_during_feedback_roundtrip :: () {
    PRIOR_ZOMBIE_ID :: 60;
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    fd_baseline := count_open_fds();

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    delete_id := Wayland.Wl_Display_Delete_Id_Args.{ id = PRIOR_ZOMBIE_ID };
    Wayland.marshal(*batch, 1, Wayland.WL_DISPLAY_DELETE_ID, *delete_id);
    feedback_done: Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Done_Args;
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");

    sess := fake_session(sv[1], next_id = FEEDBACK_ID);
    Wayland.note_zombie(*sess, PRIOR_ZOMBIE_ID, .DMABUF_FEEDBACK);
    dmabuf := Wayland.Zwp_Linux_Dmabuf_V1.{ id = DMABUF_ID };

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    info: Wayland.Dmabuf_Feedback_Info;
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        WS.wl_install_foreign_router();
        info, ok = Wayland.get_default_dmabuf_feedback(*dmabuf);
    }

    assert(ok && info.complete, "the roundtrip did not complete (ok=% complete=%)", ok, info.complete);
    assert(Wayland.find_zombie(*sess, PRIOR_ZOMBIE_ID) == -1, "the delete_id during the roundtrip did not retire its zombie");
    assert(sess.zombie_count == 1 && sess.zombies[0].id == FEEDBACK_ID && sess.zombies[0].kind == .DMABUF_FEEDBACK,
           "want the roundtrip's feedback as the one zombie, have % (first id %)", sess.zombie_count, sess.zombies[0].id);
    assert(!sess.connection_lost, "the roundtrip lost the connection");
    assert(rec.errors.count == 0, "logged % error(s), first: %", rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(rec.warnings.count == 0, "logged % warning(s)", rec.warnings.count);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: delete_id_during_feedback_roundtrip\n");
}

// The compositor sends one message and hangs up. The iterator yields the
// message, the EOF read logs one error (wayland_receive's) and sets
// connection_lost, and a second `for session()` logs nothing and yields nothing.
test_iterator_eof_logged_once_and_idempotent :: () {
    sv := make_socketpair();
    defer close(sv[1]);
    send_one_then_hang_up(sv[0]);
    sess := fake_session(sv[1], next_id = 2);
    fd_baseline := count_open_fds();

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    seen := 0;
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        using Wayland;
        for sess  seen += 1;
    }

    assert(seen == 1, "the iterator yielded % message(s), want the one before EOF", seen);
    assert(sess.connection_lost, "the EOF did not set connection_lost");
    assert(sess.recv.in_used == sess.recv.in_read, "% unread byte(s) after the EOF", sess.recv.in_used - sess.recv.in_read);
    assert(rec.errors.count == 1, "the EOF logged % error(s), want one", rec.errors.count);
    assert(contains(rec.errors[0], "closed the connection"), "the error is not wayland_receive's: %", rec.errors[0]);

    push_context ctx {
        using Wayland;
        for sess  seen += 1;
    }
    assert(seen == 1, "a second iterator on a lost connection yielded % message(s)", seen - 1);
    assert(rec.errors.count == 1, "a second iterator on a lost connection logged again");
    assert(rec.warnings.count == 0, "logged % warning(s)", rec.warnings.count);

    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: iterator_eof_logged_once_and_idempotent\n");
}

// The same hang-up through Wayland_Support's blocking pump: one error, the
// message consumed, connection_lost set, and a second pump logs nothing.
test_pump_eof_logged_once_and_idempotent :: () {
    sv := make_socketpair();
    defer close(sv[1]);
    send_one_then_hang_up(sv[0]);
    sess := fake_session(sv[1], next_id = 2);
    fd_baseline := count_open_fds();

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        WS.wl_pump(true);
    }

    assert(sess.connection_lost, "the EOF did not set connection_lost");
    assert(sess.recv.in_used == sess.recv.in_read, "% unread byte(s) after the EOF", sess.recv.in_used - sess.recv.in_read);
    assert(rec.errors.count == 1, "the EOF logged % error(s), want one", rec.errors.count);
    assert(contains(rec.errors[0], "closed the connection"), "the error is not wayland_receive's: %", rec.errors[0]);

    push_context ctx {
        WS.wl_pump(true);
    }
    assert(rec.errors.count == 1, "a second pump on a lost connection logged again");
    assert(rec.warnings.count == 0, "logged % warning(s)", rec.warnings.count);

    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: pump_eof_logged_once_and_idempotent\n");
}

// A global the compositor sends after the registry sync's done, in the same
// read, reaches the session's next drain exactly once and intact.
test_session_discover_globals_keeps_trailing_message :: () {
    REGISTRY_ID :: 2;
    CALLBACK_ID :: 3;
    DRAIN_SYNC_ID :: 4;
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    early := Wayland.Wl_Registry_Global_Args.{ name = 1, interface_ = "wl_compositor", version = 6 };
    Wayland.marshal(*batch, REGISTRY_ID, Wayland.WL_REGISTRY_GLOBAL, *early);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, CALLBACK_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    trailing := Wayland.Wl_Registry_Global_Args.{ name = 9, interface_ = "wp_trailing_v1", version = 2 };
    Wayland.marshal(*batch, REGISTRY_ID, Wayland.WL_REGISTRY_GLOBAL, *trailing);
    Wayland.marshal(*batch, DRAIN_SYNC_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");

    sess := fake_session(sv[1], next_id = 2);
    array_reset(*sess.globals);
    trailing_seen := 0;
    trailing_name: u32;
    trailing_interface: string;
    registry_id: u32;
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        registry_id, ok = Wayland.discover_globals();

        using Wayland;
        display := Wl_Display.{ id = 1 };
        sync: MessageBuilder;
        wl_display_sync(*sync, *display, allocate_id());
        wayland_send(*sync);
        for sess {
            if it.object_id == REGISTRY_ID && it.opcode == WL_REGISTRY_GLOBAL {
                trailing_seen += 1;
                trailing_name = read_u32(it.payload);
                trailing_interface = copy_string(read_string(it.payload + 4),, temp);
            }
            if it.object_id == DRAIN_SYNC_ID  break;
        }
    }

    assert(ok && registry_id == REGISTRY_ID, "discovery failed (ok=%, registry %)", ok, registry_id);
    assert(sess.globals.count == 1 && sess.globals[0].name == 1, "discovery kept % globals", sess.globals.count);
    assert(trailing_seen == 1, "the drain saw the trailing global % times, want once", trailing_seen);
    assert(trailing_name == 9 && trailing_interface == "wp_trailing_v1", "the trailing global arrived as % %", trailing_name, trailing_interface);

    print("  PASS: session_discover_globals_keeps_trailing_message\n");
}

// discover_globals on a session that already has its registry is refused with
// one error, sends nothing and reads nothing: its drain consumes every message
// before its sync, so on a live session it would drop other objects' events,
// fds included.
test_session_discover_globals_refuses_a_second_call :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    sess := fake_session(sv[1], next_id = 5);
    sess.registry = .{ id = 2 };

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        _, ok = Wayland.discover_globals();
    }

    assert(!ok, "a second discovery succeeded");
    assert(rec.errors.count == 1, "a second discovery logged % error(s), want one", rec.errors.count);
    assert(sess.conn.next_id == 5, "a second discovery allocated ids (next id %, want 5)", sess.conn.next_id);
    assert(sess.recv.in_used == 0, "a second discovery read % byte(s)", sess.recv.in_used);
    assert(sess.registry.id == 2, "the session's registry became %", sess.registry.id);
    assert(!sess.connection_lost, "a refused discovery marked the connection lost");

    print("  PASS: session_discover_globals_refuses_a_second_call\n");
}

// The client stops reading with two fd-carrying messages received but not
// decoded (a format table and a keymap), then ends its session.
// end_wayland_session closes both fds along with the socket.
test_end_session_closes_unread_fds :: () {
    sv := make_socketpair();
    defer close(sv[0]);
    table := make_pipe();
    defer close(table[0]);
    send_zombie_table_then_keymap(sv[0], table[1]);

    s := New(Wayland.WaylandSession);
    s.* = fake_session(sv[1], next_id = 2);
    array_reset(*s.globals);
    got := Wayland.wayland_receive(*s.conn, *s.recv);
    assert(got > 0 && s.recv.in_fds_count == 2, "setup: one read returned % with % fd(s), want both", got, s.recv.in_fds_count);

    before := count_open_fds();
    ctx := context;
    ctx.wayland_session = s;
    push_context ctx { Wayland.end_wayland_session(); }

    assert(count_open_fds() == before - 3, "ending the session closed % fd(s), want 3 (the socket and both unread fds)", before - count_open_fds());
    assert(reads_eof_within(table[0], 1000), "the unread format table's fd outlived the session");

    print("  PASS: end_session_closes_unread_fds\n");
}

#scope_file

LIVE_KEYBOARD_ID :: 70;

// The fake compositor's batch: a feedback done to FEEDBACK_ID (no fd), a
// keymap with SAMPLE_KEYMAP to LIVE_KEYBOARD_ID, and a callback done to END_ID.
send_zombie_done_then_keymap :: (server_fd: s32) {
    keymap_fd := make_memfd_with(cast([] u8) SAMPLE_KEYMAP);
    server := Wayland.Connection.{ socket_fd = server_fd, next_id = 2 };
    batch: Wayland.MessageBuilder;
    feedback_done: Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Done_Args;
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    marshal_keymap_then_end(*batch, keymap_fd);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(keymap_fd);
}

// The fake compositor's batch: a format_table carrying table_fd to
// FEEDBACK_ID, a keymap with SAMPLE_KEYMAP to LIVE_KEYBOARD_ID, and a callback
// done to END_ID. Closes table_fd once sent.
send_zombie_table_then_keymap :: (server_fd: s32, table_fd: s32) {
    keymap_fd := make_memfd_with(cast([] u8) SAMPLE_KEYMAP);
    server := Wayland.Connection.{ socket_fd = server_fd, next_id = 2 };
    batch: Wayland.MessageBuilder;
    table := Wayland.Zwp_Linux_Dmabuf_Feedback_V1_Format_Table_Args.{ fd = cast(Wayland.Fd) table_fd, size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *table);
    marshal_keymap_then_end(*batch, keymap_fd);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(keymap_fd);
    close(table_fd);
}

marshal_keymap_then_end :: (batch: *Wayland.MessageBuilder, keymap_fd: s32) {
    keymap := Wayland.Wl_Keyboard_Keymap_Args.{
        format = cast(u32) Wayland.Wl_Keyboard_Keymap_Format.XKB_V1,
        fd     = cast(Wayland.Fd) keymap_fd,
        size   = cast(u32) SAMPLE_KEYMAP.count,
    };
    Wayland.marshal(batch, LIVE_KEYBOARD_ID, Wayland.WL_KEYBOARD_KEYMAP, *keymap);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(batch, END_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
}

// Sends one callback done to END_ID over server_fd and closes it.
send_one_then_hang_up :: (server_fd: s32) {
    server := Wayland.Connection.{ socket_fd = server_fd, next_id = 2 };
    batch: Wayland.MessageBuilder;
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*batch, END_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");
    close(server_fd);
}

// Delivers batch (one fd-carrying event to zombie_id, marshalled but with its
// fd stripped, as a compositor that forgot the SCM_RIGHTS data sends it) and a
// callback done to END_ID, first to the iterator and then to the pump, each with
// zombie_id noted as kind. Asserts each reader logs exactly the pop's error and
// does not call close(-1), which would leave errno at EBADF.
check_zombie_event_without_fd :: (batch: *Wayland.MessageBuilder, zombie_id: u32, kind: Wayland.Zombie_Kind) {
    batch.out_fds_count = 0;
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(batch, END_ID, Wayland.WL_CALLBACK_DONE, *callback_done);

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;

    {   // The iterator.
        sess: Wayland.WaylandSession;
        sess.conn.socket_fd = -1;
        inject(*sess, batch);
        Wayland.note_zombie(*sess, zombie_id, kind);

        errno_after_drain: s32 = -1;
        ctx.wayland_session = *sess;
        push_context ctx {
            using Wayland;
            set_errno(0);
            for sess  if it.object_id == END_ID { errno_after_drain = errno(); break; }
        }
        assert(rec.errors.count == 1, "% zombie: the iterator logged % error(s), want the one pop error", kind, rec.errors.count);
        assert(contains(rec.errors[0], "incoming fd queue is empty"), "% zombie: the error is not the pop's: %", kind, rec.errors[0]);
        assert(errno_after_drain != EBADF, "% zombie: the iterator's drain called close(-1)", kind);
    }

    {   // The pump.
        sess: Wayland.WaylandSession;
        sess.conn.socket_fd = -1;
        inject(*sess, batch);
        Wayland.note_zombie(*sess, zombie_id, kind);

        errno_after_drain: s32 = -1;
        ctx.wayland_session = *sess;
        push_context ctx {
            set_errno(0);
            WS.wl_pump(false);
            errno_after_drain = errno();
        }
        assert(rec.errors.count == 2, "% zombie: the pump logged % error(s), want the one pop error", kind, rec.errors.count - 1);
        assert(contains(rec.errors[1], "incoming fd queue is empty"), "% zombie: the error is not the pop's: %", kind, rec.errors[1]);
        assert(errno_after_drain != EBADF, "% zombie: the pump's drain called close(-1)", kind);
    }
}

// Puts an fd-free batch into sess's receive buffer, as one read would.
inject :: (sess: *Wayland.WaylandSession, batch: *Wayland.MessageBuilder) {
    assert(batch.out_fds_count == 0, "inject takes fd-free batches only");
    assert(batch.out_used <= sess.recv.in_buf.count, "the batch (% bytes) does not fit the receive buffer", batch.out_used);
    memcpy(sess.recv.in_buf.data, batch.out_buf.data, batch.out_used);
    sess.recv.in_used = batch.out_used;
    sess.recv.in_read = 0;
}

// Wayland_Support's keyboard list holds one keyboard, LIVE_KEYBOARD_ID, as
// wl_acquire_input would leave it. File scope, so the slice stays valid.
live_keyboards: [1] Wayland.Keyboard_Info;

use_live_keyboard :: () {
    live_keyboards[0] = .{ keyboard = .{ id = LIVE_KEYBOARD_ID } };
    WS.wl_keyboards    = live_keyboards;
    WS.wl_keymap_valid = false;
}

restore_keyboard_globals :: () {
    WS.wl_keyboards    = .[];
    WS.wl_keymap_valid = false;
}

make_socketpair :: () -> [2] s32 {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    return sv;
}

make_pipe :: () -> [2] s32 {
    fds: [2] s32;
    rc := pipe(*fds);
    assert(rc == 0, "pipe failed, errno=%", errno());
    return fds;
}

make_memfd_with :: (bytes: [] u8) -> s32 {
    fd := Wayland.memfd_create("session_test".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    written := write(fd, bytes.data, cast(u64) bytes.count);
    assert(written == bytes.count, "write to memfd returned %", written);
    return fd;
}

// A session reading the client end of a socketpair (with a 2 s receive timeout),
// whose globals offer zwp_linux_dmabuf_v1 version 4, the first with feedback.
fake_session :: (client_fd: s32, next_id: u32) -> Wayland.WaylandSession {
    set_receive_timeout(client_fd, 2);
    sess: Wayland.WaylandSession;
    sess.conn.socket_fd = client_fd;
    sess.conn.next_id   = next_id;
    array_add(*sess.globals, .{ name = 7, interface_name = "zwp_linux_dmabuf_v1", version = 4 });
    return sess;
}

// Runs `for session()` over sess until a message to end_id (or a lost
// connection), returning the object id of every message the loop body saw.
drain_until :: (sess: *Wayland.WaylandSession, end_id: u32) -> [..] u32 {
    // A named import hides the module's for_expansion; `using` makes it visible.
    using Wayland;
    seen: [..] u32;
    for sess {
        array_add(*seen, it.object_id);
        if it.object_id == end_id  break;
    }
    return seen;
}

// True when fd, the read end of a pipe, reaches EOF within timeout_ms: every
// write end has been closed. False when it is still open (the poll times out).
reads_eof_within :: (fd: s32, timeout_ms: s32) -> bool {
    pfd: pollfd;
    pfd.fd     = fd;
    pfd.events = POLLIN;
    if poll(*pfd, 1, timeout_ms) <= 0  return false;
    byte: u8;
    return read(fd, *byte, 1) == 0;
}


// Collects every .ERROR and .WARNING message logged while it is the context logger.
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
