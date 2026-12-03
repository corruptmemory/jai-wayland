// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "POSIX";
#import "String";
Wayland :: #import,dir "../modules/wayland";
Socket  :: #import "Socket";
#load "fixtures/receive_timeout.jai";
#load "fixtures/write_only_memfd.jai";
#load "fixtures/open_fds.jai";

main :: () {
    print("=== Dmabuf Tests ===\n\n");

    test_make_drm_modifier_keeps_high_word();
    test_format_table_parse_keeps_high_word();
    test_feedback_collector_routes_foreign_fd_message();
    test_dev_major_minor_decodes_linux_dev_t();
    test_mmap_fd_readonly_refuses_short_file();
    test_format_table_short_file_is_an_error();
    test_format_table_mmap_failure_is_an_error();
    test_default_feedback_destroy_records_zombie();

    print("\n=== All dmabuf tests passed ===\n");
}

// main_device / target_device carry the raw bytes of the compositor's dev_t
// (native-endian u64, glibc makedev layout).
test_dev_major_minor_decodes_linux_dev_t :: () {
    // renderD128 is DRM 226:128: makedev gives 0xe280, sent little-endian.
    // (hello_dmabuf prints these bytes in wire order, as 0x80e2000000000000.)
    major, minor, ok := Wayland.dev_major_minor(u8.[0x80, 0xe2, 0, 0, 0, 0, 0, 0]);
    assert(ok && major == 226 && minor == 128, "renderD128 decoded as %:% ok=%", major, minor, ok);

    // A minor above 255 lives in bits 20-43: makedev(226, 300) = 0x10e22c.
    major, minor, ok = Wayland.dev_major_minor(u8.[0x2c, 0xe2, 0x10, 0, 0, 0, 0, 0]);
    assert(ok && major == 226 && minor == 300, "makedev(226, 300) decoded as %:% ok=%", major, minor, ok);

    // A major above 4095 lives in bits 44-63: makedev(0x1234, 5) = 0x100000023405.
    major, minor, ok = Wayland.dev_major_minor(u8.[0x05, 0x34, 0x02, 0, 0, 0x10, 0, 0]);
    assert(ok && major == 0x1234 && minor == 5, "makedev(0x1234, 5) decoded as 0x%:% ok=%", formatInt(major, base = 16), minor, ok);

    // Anything but eight bytes is another platform's dev_t: unknown, not a guess.
    _, _, ok = Wayland.dev_major_minor(u8.[1, 2, 3, 4]);
    assert(!ok, "a 4-byte dev_t decoded as ok");

    print("  PASS: dev_major_minor_decodes_linux_dev_t\n");
}

test_make_drm_modifier_keeps_high_word :: () {
    nvidia := Wayland.make_drm_modifier(0x03000000, 0x00e08014);
    assert(nvidia == 0x0300000000e08014, "make_drm_modifier(0x03000000, 0x00e08014) = 0x%", formatInt(nvidia, base = 16));

    invalid := Wayland.make_drm_modifier(0x00ffffff, 0xffffffff);
    assert(invalid == Wayland.DRM_FORMAT_MOD_INVALID, "make_drm_modifier(0x00ffffff, 0xffffffff) = 0x%", formatInt(invalid, base = 16));

    print("  PASS: make_drm_modifier_keeps_high_word\n");
}

// One 16-byte zwp_linux_dmabuf_feedback_v1 format-table entry:
// format u32 at 0, padding at 4, modifier_lo u32 at 8, modifier_hi u32 at 12.
test_format_table_parse_keeps_high_word :: () {
    entry: [16] u8;
    Wayland.write_u32(entry.data,      0xAABBCCDD);
    Wayland.write_u32(entry.data + 8,  0x55667788);
    Wayland.write_u32(entry.data + 12, 0x11223344);

    fd := Wayland.memfd_create("dmabuf_test".data, 0);
    assert(fd >= 0, "memfd_create failed");
    written := write(fd, entry.data, cast(u64) entry.count);
    assert(written == entry.count, "write to memfd returned %", written);

    // append_feedback_format_table takes ownership of the fd and closes it.
    out: [..] Wayland.Format_Modifier;
    Wayland.append_feedback_format_table(*out, cast(Wayland.Fd) fd, 16);

    assert(out.count == 1, "expected 1 format-table entry, got %", out.count);
    assert(out[0].format == 0xAABBCCDD, "format = 0x%", formatInt(out[0].format, base = 16));
    assert(out[0].modifier == 0x1122334455667788, "modifier = 0x%", formatInt(out[0].modifier, base = 16));

    print("  PASS: format_table_parse_keeps_high_word\n");
}

// A roundtrip drain must hand a message it does not own to the session's
// foreign_handler BEFORE consuming it, so the handler can pop that message's fds.
// Incoming fds ride a separate FIFO (ReceiveBuffer.in_fds) that only unmarshal
// pops. A foreign fd-bearing message the drain merely skipped (wl_keyboard.keymap
// on a layout switch, say) would leave its fd at the head of the FIFO, and the
// feedback's FORMAT_TABLE would then pop and mmap the wrong file.
//
// The server end of a socketpair sends, in order: a foreign message on object 99
// carrying fd A, FORMAT_TABLE on the feedback object 50 carrying fd B, the
// feedback's DONE, and wl_callback.done on the sync object 51. So in_fds = [A, B].
// The mock handler pops one fd, as the keyboard handler would pop the keymap fd.
// With routing, FORMAT_TABLE pops B; without it, FORMAT_TABLE pops A and reads
// 0xDEADBEEF as the format. The mock also checks that it sees the message before
// the drain consumes it: still the unread head of the receive buffer, with its
// payload (FOREIGN_PAYLOAD) readable.

FOREIGN_PAYLOAD : u32 : 0xF00DCAFE;

foreign_mock_pops:           int;
foreign_mock_last_object_id: u32;

foreign_mock_handler :: (header: *Wayland.WaylandMessageHeader) {
    recv := *context.wayland_session.recv;
    head := recv.in_buf.data + recv.in_read;
    assert(header.payload == head + Wayland.HEADER_SIZE,
           "the foreign handler ran after the drain consumed its message");
    value := Wayland.read_u32(header.payload);
    assert(value == FOREIGN_PAYLOAD, "foreign payload = 0x%", formatInt(value, base = 16));

    fd := Wayland.receive_pop_fd(recv);
    if fd >= 0  close(fd);
    foreign_mock_pops += 1;
    foreign_mock_last_object_id = header.object_id;
}

Foreign_Args       :: struct { fd: Wayland.Fd; value: u32; }
Format_Table_Args  :: struct { fd: Wayland.Fd; size: u32; }
Feedback_Done_Args :: struct {}
Sync_Done_Args     :: struct { callback_data: u32; }

make_memfd_with :: (bytes: [] u8) -> s32 {
    fd := Wayland.memfd_create("dmabuf_test".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    written := write(fd, bytes.data, cast(u64) bytes.count);
    assert(written == bytes.count, "write to memfd returned %", written);
    return fd;
}

test_feedback_collector_routes_foreign_fd_message :: () {
    FEEDBACK_ID : u32 : 50;
    SYNC_ID     : u32 : 51;
    FOREIGN_ID  : u32 : 99;

    // fd A: what the foreign message carries. Read as a format table, its first
    // entry's format is 0xDEADBEEF.
    junk: [16] u8;
    Wayland.write_u32(junk.data, 0xDEADBEEF);
    fd_a := make_memfd_with(junk);

    // fd B: a real one-entry format table.
    table: [16] u8;
    Wayland.write_u32(table.data,      0xAABBCCDD);
    Wayland.write_u32(table.data + 8,  0x55667788);
    Wayland.write_u32(table.data + 12, 0x11223344);
    fd_b := make_memfd_with(table);

    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    defer { close(sv[0]); close(sv[1]); }

    // marshal queues Fd fields into out_fds in call order, so out_fds = [A, B].
    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    foreign := Foreign_Args.{ fd = cast(Wayland.Fd) fd_a, value = FOREIGN_PAYLOAD };
    Wayland.marshal(*batch, FOREIGN_ID, 0, *foreign);
    format_table := Format_Table_Args.{ fd = cast(Wayland.Fd) fd_b, size = 16 };
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_FORMAT_TABLE, *format_table);
    feedback_done := Feedback_Done_Args.{};
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    sync_done := Sync_Done_Args.{ callback_data = 0 };
    Wayland.marshal(*batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *sync_done);

    sent := Wayland.wayland_send(*server, *batch);
    assert(sent, "wayland_send failed");
    close(fd_a);  // the kernel duplicated both into the stream
    close(fd_b);

    sess: Wayland.WaylandSession;
    sess.conn.socket_fd = sv[1];
    set_receive_timeout(sv[1], 2);
    sess.foreign_handler = foreign_mock_handler;

    info: Wayland.Dmabuf_Feedback_Info;
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    push_context ctx {
        info, ok = Wayland.collect_dmabuf_feedback(.{ id = FEEDBACK_ID }, SYNC_ID);
    }

    assert(ok && info.complete, "feedback collection should complete (ok=%, complete=%)", ok, info.complete);
    assert(info.format_table.count == 1, "expected 1 format-table entry, got %", info.format_table.count);
    assert(info.format_table[0].format == 0xAABBCCDD,
           "FORMAT_TABLE read the wrong fd: format = 0x%", formatInt(info.format_table[0].format, base = 16));
    assert(info.format_table[0].modifier == 0x1122334455667788,
           "FORMAT_TABLE read the wrong fd: modifier = 0x%", formatInt(info.format_table[0].modifier, base = 16));
    assert(foreign_mock_pops == 1, "the foreign handler should run exactly once, ran % times", foreign_mock_pops);
    assert(foreign_mock_last_object_id == FOREIGN_ID, "the foreign handler saw object %", foreign_mock_last_object_id);
    assert(sess.recv.in_fds_read == sess.recv.in_fds_count,
           "fd FIFO not drained: read % of %", sess.recv.in_fds_read, sess.recv.in_fds_count);

    print("  PASS: feedback_collector_routes_foreign_fd_message\n");
}

// A received fd is mapped only when the file holds at least the size its message
// advertises. An fd out of step with its message is usually a shorter file, and
// touching a mapping past the file's last page is SIGBUS.
test_mmap_fd_readonly_refuses_short_file :: () {
    bytes: [16] u8;
    fd := make_memfd_with(bytes);

    data, ok, file_size := Wayland.mmap_fd_readonly(fd, 16);
    assert(ok && data != null && file_size == 16, "a 16-byte file at size 16: ok=% data=% file_size=%", ok, data, file_size);
    munmap(data, 16);

    data, ok, file_size = Wayland.mmap_fd_readonly(fd, 8192);
    assert(!ok && data == null && file_size == 16, "a 16-byte file at size 8192: ok=% data=% file_size=%", ok, data, file_size);

    close(fd);
    data, ok, file_size = Wayland.mmap_fd_readonly(fd, 16);
    assert(!ok && file_size == -1, "a closed fd: ok=% file_size=%", ok, file_size);

    print("  PASS: mmap_fd_readonly_refuses_short_file\n");
}

// A format table shorter than its advertised size is refused and logged, and the
// fd is closed all the same.
test_format_table_short_file_is_an_error :: () {
    bytes: [16] u8;
    fd := make_memfd_with(bytes);

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    out: [..] Wayland.Format_Modifier;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        Wayland.append_feedback_format_table(*out, cast(Wayland.Fd) fd, 8192);
    }

    assert(out.count == 0, "a refused table added % entries", out.count);
    assert(rec.errors.count == 1, "a short format table should log exactly one error, logged %", rec.errors.count);
    assert(contains(rec.errors[0], "16") && contains(rec.errors[0], "8192"),
           "the error should name both sizes: %", rec.errors[0]);
    assert(fcntl(fd, F_GETFD) == -1, "the format-table fd (%) is still open", fd);

    print("  PASS: format_table_short_file_is_an_error\n");
}

// A format-table fd that holds the advertised size but cannot be mapped (a
// directory: fstat reports its size, mmap fails with ENODEV) adds nothing, logs one
// error naming the mmap failure, and is closed.
test_format_table_mmap_failure_is_an_error :: () {
    fd := make_write_only_memfd(32);

    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    out: [..] Wayland.Format_Modifier;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        // The advertised size equals the file's, so the size check passes and the mmap fails.
        Wayland.append_feedback_format_table(*out, cast(Wayland.Fd) fd, 32);
    }

    assert(out.count == 0, "an unmappable table added % entries", out.count);
    assert(rec.errors.count == 1, "an unmappable format table should log exactly one error, logged %", rec.errors.count);
    assert(contains(rec.errors[0], "mmap"), "the error should name the mmap failure: %", rec.errors[0]);
    assert(contains(rec.errors[0], tprint("errno=%", EACCES)), "the error should carry EACCES: %", rec.errors[0]);
    assert(fcntl(fd, F_GETFD) == -1, "the format-table fd (%) is still open", fd);

    print("  PASS: format_table_mmap_failure_is_an_error\n");
}

// get_default_dmabuf_feedback destroys its feedback once the roundtrip is done
// and records it as a DMABUF_FEEDBACK zombie, so a late format_table sent to it
// is closed rather than stranded.
test_default_feedback_destroy_records_zombie :: () {
    FEEDBACK_ID : u32 : 50;
    SYNC_ID     : u32 : 51;

    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    defer { close(sv[0]); close(sv[1]); }

    server := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    batch: Wayland.MessageBuilder;
    feedback_done := Feedback_Done_Args.{};
    Wayland.marshal(*batch, FEEDBACK_ID, Wayland.ZWP_LINUX_DMABUF_FEEDBACK_V1_DONE, *feedback_done);
    sync_done := Sync_Done_Args.{ callback_data = 0 };
    Wayland.marshal(*batch, SYNC_ID, Wayland.WL_CALLBACK_DONE, *sync_done);
    assert(Wayland.wayland_send(*server, *batch), "setup: the fake compositor's send failed");

    sess: Wayland.WaylandSession;
    sess.conn.socket_fd = sv[1];
    sess.conn.next_id   = FEEDBACK_ID;
    set_receive_timeout(sv[1], 2);
    array_add(*sess.globals, .{ name = 7, interface_name = "zwp_linux_dmabuf_v1", version = 4 });
    defer array_free(sess.globals);

    dmabuf := Wayland.Zwp_Linux_Dmabuf_V1.{ id = 6 };
    fd_baseline := count_open_fds();
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ok: bool;
    ctx := context;
    ctx.wayland_session = *sess;
    ctx.logger          = record_log;
    ctx.logger_data     = *rec;
    push_context ctx {
        _, ok = Wayland.get_default_dmabuf_feedback(*dmabuf);
    }

    assert(ok, "the default feedback roundtrip did not complete");
    assert(rec.errors.count == 0, "the roundtrip logged % error(s), first: %", rec.errors.count, ifx rec.errors.count then rec.errors[0] else "");
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());
    index := Wayland.find_zombie(*sess, FEEDBACK_ID);
    assert(index >= 0, "the destroyed default feedback was not recorded as a zombie");
    assert(sess.zombies[index].kind == .DMABUF_FEEDBACK, "the zombie's kind is %, want DMABUF_FEEDBACK", sess.zombies[index].kind);

    print("  PASS: default_feedback_destroy_records_zombie\n");
}

#scope_file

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
