// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Zombies: an fd-carrying event the compositor sent to an object this client
// has already destroyed (a dmabuf feedback, a wl_data_source) is decoded and its
// fd closed, so the fd FIFO stays in step with the messages, until
// wl_display.delete_id retires the object. Most tests play the compositor on the
// server end of a socketpair.

#import "Basic";
#import "POSIX";
#import "String";
// By NAME, as input_test does: Wayland_Support reaches wayland by name, and the
// two must share one instance of it.
Wayland :: #import "wayland";
WS      :: #import "Wayland_Support";
Socket  :: #import "Socket";
#load "fixtures/receive_timeout.jai";

main :: () {
    print("=== Zombie Tests ===\n\n");

    test_feedback_zombie_closes_late_format_table();
    test_delete_id_retires_zombie();
    test_full_zombie_table_evicts_oldest();
    test_retire_keeps_destroy_order();
    test_feedback_roundtrip_connection_lost_still_notes_zombie();
    test_data_source_zombie_closes_late_send();

    print("\n=== All zombie tests passed ===\n");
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
    fds_before := open_fd_count();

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
    fds_after := open_fd_count();
    assert(fds_after == fds_before, "% fds open before the call, % after", fds_before, fds_after);

    print("  PASS: feedback_roundtrip_connection_lost_still_notes_zombie\n");
}

// Another client pastes our selection just as we give it up: the compositor's
// wl_data_source.send reaches a source we destroyed. Wayland_Support's pump must
// close the paste fd (the paster then reads an empty selection) instead of
// stranding it.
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

#scope_file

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
    fd := Wayland.memfd_create("zombie_test".data, 0);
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

// Runs `for session()` over SESS until a message to END_ID (or a lost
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

// True when FD, the read end of a pipe, reaches EOF within TIMEOUT_MS: every
// write end has been closed. False when it is still open (the poll times out).
reads_eof_within :: (fd: s32, timeout_ms: s32) -> bool {
    pfd: pollfd;
    pfd.fd     = fd;
    pfd.events = POLLIN;
    if poll(*pfd, 1, timeout_ms) <= 0  return false;
    byte: u8;
    return read(fd, *byte, 1) == 0;
}

// The number of descriptors open in this process, among the first 1024.
open_fd_count :: () -> int {
    count := 0;
    for 0..1023  if fcntl(cast(s32) it, F_GETFD) != -1  count += 1;
    return count;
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
