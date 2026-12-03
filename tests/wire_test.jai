// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
Wayland :: #import,dir "../modules/wayland";
Socket  :: #import "Socket";
POSIX   :: #import "POSIX";
#load "fixtures/receive_timeout.jai";

main :: () {
    print("=== Wire Protocol Tests ===\n\n");

    test_write_u32();
    test_write_s32();
    test_read_u32();
    test_read_s32();
    test_pack_header();
    test_unpack_header();
    test_message_size_from_header();
    test_align4();
    test_write_string();
    test_write_string_padding();
    test_write_string_empty();
    test_write_nullable_string_empty_is_null();
    test_write_array();
    test_write_array_padding();

    test_read_string();
    test_read_string_padding();
    test_read_string_empty();
    test_read_array();

    test_message_queue();
    test_message_queue_fd();
    test_message_queue_multiple();
    test_receive_peek_consume();
    test_receive_pop_fd();

    test_message_queue_overflow_poisons_batch();
    test_message_queue_fd_overflow_poisons_batch();
    test_wayland_send_refuses_overflowed_batch();
    test_receive_pop_fd_empty_logs_and_returns_minus_one();
    test_cache_free_unknown_id_logs_and_continues();
    test_cache_alloc_uninitialised_connection_returns_zero();
    test_wayland_send_short_write_keeps_unsent_tail();
    test_wayland_receive_peer_close_logs();
    test_wayland_receive_full_buffer_logs();
    test_wayland_receive_fd_queue_overflow_is_fatal();
    test_wayland_send_closed_peer_is_an_error_not_sigpipe();
    test_receive_timeout_fails_a_silent_peer();

    print("\n=== All wire tests passed ===\n");
}

test_write_u32 :: () {
    buf: [4] u8;
    Wayland.write_u32(buf.data, 0x12345678);
    result := (cast(*u32) buf.data).*;
    assert(result == 0x12345678, "write_u32 failed");
    print("  PASS: write_u32\n");
}

test_write_s32 :: () {
    buf: [4] u8;
    Wayland.write_s32(buf.data, -42);
    result := (cast(*s32) buf.data).*;
    assert(result == -42, "write_s32 failed");
    print("  PASS: write_s32\n");
}

test_read_u32 :: () {
    buf: [4] u8;
    (cast(*u32) buf.data).* = 0xDEADBEEF;
    result := Wayland.read_u32(buf.data);
    assert(result == 0xDEADBEEF, "read_u32 failed");
    print("  PASS: read_u32\n");
}

test_read_s32 :: () {
    buf: [4] u8;
    (cast(*s32) buf.data).* = -1;
    result := Wayland.read_s32(buf.data);
    assert(result == -1, "read_s32 failed");
    print("  PASS: read_s32\n");
}

test_pack_header :: () {
    buf: [8] u8;
    Wayland.pack_header(buf.data, object_id = 5, opcode = 1, size = 20);
    obj_id := (cast(*u32) buf.data).*;
    assert(obj_id == 5, "pack_header: wrong object_id");
    word2 := (cast(*u32) (buf.data + 4)).*;
    assert(word2 == (20 << 16) | 1, "pack_header: wrong size|opcode");
    print("  PASS: pack_header\n");
}

test_unpack_header :: () {
    buf: [8] u8;
    (cast(*u32) buf.data).* = 7;
    (cast(*u32) (buf.data + 4)).* = (24 << 16) | 3;
    object_id, opcode, size := Wayland.unpack_header(buf.data);
    assert(object_id == 7, "unpack_header: wrong object_id");
    assert(opcode == 3, "unpack_header: wrong opcode");
    assert(size == 24, "unpack_header: wrong size");
    print("  PASS: unpack_header\n");
}

test_message_size_from_header :: () {
    buf: [8] u8;
    (cast(*u32) buf.data).* = 1;
    (cast(*u32) (buf.data + 4)).* = (32 << 16) | 0;
    _, _, size := Wayland.unpack_header(buf.data);
    assert(size == 32);
    print("  PASS: message_size_from_header\n");
}

test_align4 :: () {
    assert(Wayland.align4(0) == 0, "align4(0) should be 0");
    assert(Wayland.align4(1) == 4, "align4(1) should be 4");
    assert(Wayland.align4(2) == 4, "align4(2) should be 4");
    assert(Wayland.align4(3) == 4, "align4(3) should be 4");
    assert(Wayland.align4(4) == 4, "align4(4) should be 4");
    assert(Wayland.align4(5) == 8, "align4(5) should be 8");
    assert(Wayland.align4(7) == 8, "align4(7) should be 8");
    assert(Wayland.align4(8) == 8, "align4(8) should be 8");
    print("  PASS: align4\n");
}

test_write_string :: () {
    // "hello" = 5 chars + NUL = 6 bytes, padded to 8, + 4 prefix = 12 total
    buf: [16] u8;
    memset(buf.data, 0xFF, buf.count);  // fill with 0xFF to detect zeroing
    written := Wayland.write_string(buf.data, "hello");
    assert(written == 12, "write_string(\"hello\") should return 12");
    // Length prefix: 6 (includes NUL)
    length := Wayland.read_u32(buf.data);
    assert(length == 6, "write_string length should be 6");
    // Data bytes
    assert(buf[4] == #char "h", "write_string data[0]");
    assert(buf[5] == #char "e", "write_string data[1]");
    assert(buf[6] == #char "l", "write_string data[2]");
    assert(buf[7] == #char "l", "write_string data[3]");
    assert(buf[8] == #char "o", "write_string data[4]");
    // NUL terminator
    assert(buf[9] == 0, "write_string NUL terminator");
    // Padding bytes (2 bytes to reach 8-byte aligned data)
    assert(buf[10] == 0, "write_string padding[0]");
    assert(buf[11] == 0, "write_string padding[1]");
    print("  PASS: write_string\n");
}

test_write_string_padding :: () {
    // "ab" = 2 chars + NUL = 3 bytes, padded to 4, + 4 prefix = 8 total
    buf: [12] u8;
    memset(buf.data, 0xFF, buf.count);
    written := Wayland.write_string(buf.data, "ab");
    assert(written == 8, "write_string(\"ab\") should return 8");
    length := Wayland.read_u32(buf.data);
    assert(length == 3, "write_string length should be 3");
    assert(buf[4] == #char "a", "write_string data[0]");
    assert(buf[5] == #char "b", "write_string data[1]");
    assert(buf[6] == 0, "write_string NUL terminator");
    // 1 byte padding to reach 4-byte boundary
    assert(buf[7] == 0, "write_string padding[0]");
    print("  PASS: write_string_padding\n");
}

test_write_string_empty :: () {
    // Empty string: length 1 (the NUL), the NUL, three bytes of padding
    buf: [12] u8;
    memset(buf.data, 0xFF, buf.count);
    written := Wayland.write_string(buf.data, "");
    assert(written == 8, "write_string(\"\") should return 8, got %", written);
    length := Wayland.read_u32(buf.data);
    assert(length == 1, "write_string empty length should be 1 (the NUL), got %", length);
    for 4..7  assert(buf[it] == 0, "write_string empty byte % should be 0, got %", it, buf[it]);
    assert(buf[8] == 0xFF, "write_string empty should not write past its 8 bytes");
    print("  PASS: write_string_empty\n");
}

// A nullable argument sends "" as null: length 0 and no data. Any other string
// is encoded as write_string encodes it.
test_write_nullable_string_empty_is_null :: () {
    buf: [8] u8;
    memset(buf.data, 0xFF, buf.count);
    written := Wayland.write_nullable_string(buf.data, "");
    assert(written == 4, "write_nullable_string(\"\") should return 4, got %", written);
    assert(Wayland.read_u32(buf.data) == 0, "write_nullable_string empty length should be 0 (null)");
    assert(buf[4] == 0xFF, "write_nullable_string empty should not write past the length");

    plain: [8] u8;
    nullable: [8] u8;
    plain_written    := Wayland.write_string(plain.data, "hi");
    nullable_written := Wayland.write_nullable_string(nullable.data, "hi");
    assert(nullable_written == plain_written, "\"hi\": % bytes nullable, % plain", nullable_written, plain_written);
    for 0..plain_written - 1  assert(nullable[it] == plain[it], "\"hi\" byte % differs", it);
    print("  PASS: write_nullable_string_empty_is_null\n");
}

test_write_array :: () {
    // 5 bytes data, padded to 8, + 4 prefix = 12 total
    buf: [16] u8;
    memset(buf.data, 0xFF, buf.count);
    data: [5] u8 = u8.[1, 2, 3, 4, 5];
    arr: [] u8;
    arr.data = data.data;
    arr.count = data.count;
    written := Wayland.write_array(buf.data, arr);
    assert(written == 12, "write_array(5 bytes) should return 12");
    length := Wayland.read_u32(buf.data);
    assert(length == 5, "write_array length should be 5");
    assert(buf[4] == 1, "write_array data[0]");
    assert(buf[5] == 2, "write_array data[1]");
    assert(buf[6] == 3, "write_array data[2]");
    assert(buf[7] == 4, "write_array data[3]");
    assert(buf[8] == 5, "write_array data[4]");
    // 3 padding bytes
    assert(buf[9] == 0, "write_array padding[0]");
    assert(buf[10] == 0, "write_array padding[1]");
    assert(buf[11] == 0, "write_array padding[2]");
    print("  PASS: write_array\n");
}

test_read_string :: () {
    // Write a string then read it back
    buf: [32] u8;
    written := Wayland.write_string(buf.data, "hello");
    s, consumed := Wayland.read_string(buf.data);
    assert(s == "hello", "read_string should return 'hello'");
    assert(consumed == written, "read_string consumed should match write_string written");
    print("  PASS: read_string\n");
}

test_read_string_padding :: () {
    // "ab" = 3 bytes with NUL, padded to 4, total 8
    buf: [16] u8;
    written := Wayland.write_string(buf.data, "ab");
    s, consumed := Wayland.read_string(buf.data);
    assert(s.count == 2, "read_string 'ab' count should be 2");
    assert(s[0] == #char "a");
    assert(s[1] == #char "b");
    assert(consumed == 8, "read_string 'ab' consumed should be 8");
    print("  PASS: read_string_padding\n");
}

test_read_string_empty :: () {
    // "" arrives either as an empty string (length 1) or as null (length 0).
    buf: [8] u8;
    Wayland.write_string(buf.data, "");
    s, consumed := Wayland.read_string(buf.data);
    assert(s.count == 0, "read_string of an empty string: count %", s.count);
    assert(consumed == 8, "read_string of an empty string consumed %, want 8", consumed);

    Wayland.write_nullable_string(buf.data, "");
    s, consumed = Wayland.read_string(buf.data);
    assert(s.count == 0, "read_string of null: count %", s.count);
    assert(consumed == 4, "read_string of null consumed %, want 4", consumed);
    print("  PASS: read_string_empty\n");
}

test_read_array :: () {
    buf: [16] u8;
    data: [5] u8 = u8.[1, 2, 3, 4, 5];
    arr: [] u8;
    arr.data = data.data;
    arr.count = data.count;
    written := Wayland.write_array(buf.data, arr);
    result, consumed := Wayland.read_array(buf.data);
    assert(result.count == 5, "read_array count should be 5");
    assert(result[0] == 1);
    assert(result[4] == 5);
    assert(consumed == written, "read_array consumed should match write_array written");
    print("  PASS: read_array\n");
}

test_message_queue :: () {
    batch: Wayland.MessageBuilder;
    // Build a 20-byte message: 8-byte header + 12 bytes payload
    msg: [20] u8;
    Wayland.pack_header(msg.data, object_id = 1, opcode = 0, size = 20);
    // Fill payload with recognizable pattern
    for i: 8..19  msg[i] = cast(u8)(i - 8 + 0xA0);

    Wayland.message_queue(*batch, msg.data, 20);
    assert(batch.out_used == 20, "out_used should be 20");
    // Verify header was copied correctly
    obj_id, opcode, size := Wayland.unpack_header(batch.out_buf.data);
    assert(obj_id == 1, "queued object_id should be 1");
    assert(opcode == 0, "queued opcode should be 0");
    assert(size == 20, "queued size should be 20");
    // Verify payload byte
    assert(batch.out_buf[8] == 0xA0, "queued payload byte");
    print("  PASS: message_queue\n");
}

test_message_queue_fd :: () {
    batch: Wayland.MessageBuilder;
    Wayland.message_queue_fd(*batch, 42);
    assert(batch.out_fds_count == 1, "out_fds_count should be 1");
    assert(batch.out_fds[0] == 42, "queued fd should be 42");
    print("  PASS: message_queue_fd\n");
}

test_message_queue_multiple :: () {
    batch: Wayland.MessageBuilder;
    // Queue first message: 12 bytes
    msg1: [12] u8;
    Wayland.pack_header(msg1.data, object_id = 1, opcode = 0, size = 12);
    Wayland.write_u32(msg1.data + 8, 0xDEADBEEF);
    Wayland.message_queue(*batch, msg1.data, 12);
    assert(batch.out_used == 12, "out_used should be 12 after first queue");

    // Queue second message: 16 bytes
    msg2: [16] u8;
    Wayland.pack_header(msg2.data, object_id = 2, opcode = 1, size = 16);
    Wayland.write_u32(msg2.data + 8, 0xCAFEBABE);
    Wayland.write_u32(msg2.data + 12, 0x12345678);
    Wayland.message_queue(*batch, msg2.data, 16);
    assert(batch.out_used == 28, "out_used should be 28 after second queue");

    // Verify second message header at offset 12
    obj_id, opcode, size := Wayland.unpack_header(batch.out_buf.data + 12);
    assert(obj_id == 2, "second message object_id should be 2");
    assert(opcode == 1, "second message opcode should be 1");
    assert(size == 16, "second message size should be 16");

    // Queue two fds
    Wayland.message_queue_fd(*batch, 10);
    Wayland.message_queue_fd(*batch, 20);
    assert(batch.out_fds_count == 2, "out_fds_count should be 2");
    assert(batch.out_fds[0] == 10, "first fd should be 10");
    assert(batch.out_fds[1] == 20, "second fd should be 20");
    print("  PASS: message_queue_multiple\n");
}

test_receive_peek_consume :: () {
    buf: Wayland.ReceiveBuffer;
    // Simulate received data: a 12-byte message in the buffer
    msg: [12] u8;
    Wayland.pack_header(msg.data, object_id = 3, opcode = 2, size = 12);
    Wayland.write_u32(msg.data + 8, 0xBEEFCAFE);
    memcpy(buf.in_buf.data, msg.data, 12);
    buf.in_used = 12;

    // Peek should return the message
    ptr, size := Wayland.receive_peek_message(*buf);
    assert(ptr != null, "peek should return non-null");
    assert(size == 12, "peek size should be 12");
    obj_id, opcode, msg_size := Wayland.unpack_header(ptr);
    assert(obj_id == 3, "peek object_id should be 3");
    assert(opcode == 2, "peek opcode should be 2");

    // Consume and verify no more messages
    Wayland.receive_consume_message(*buf, size);
    assert(buf.in_read == 12, "in_read should be 12 after consume");
    ptr2, size2 := Wayland.receive_peek_message(*buf);
    assert(ptr2 == null, "peek after consume should return null");
    assert(size2 == 0, "peek size after consume should be 0");
    print("  PASS: receive_peek_consume\n");
}

test_receive_pop_fd :: () {
    buf: Wayland.ReceiveBuffer;
    // Simulate two received fds
    buf.in_fds[0] = 77;
    buf.in_fds[1] = 88;
    buf.in_fds_count = 2;

    fd1 := Wayland.receive_pop_fd(*buf);
    assert(fd1 == 77, "first popped fd should be 77");
    fd2 := Wayland.receive_pop_fd(*buf);
    assert(fd2 == 88, "second popped fd should be 88");
    assert(buf.in_fds_read == 2, "in_fds_read should be 2");
    print("  PASS: receive_pop_fd\n");
}

test_write_array_padding :: () {
    // 4 bytes exactly aligned, + 4 prefix = 8 total, no padding needed
    buf: [12] u8;
    memset(buf.data, 0xFF, buf.count);
    data: [4] u8 = u8.[10, 20, 30, 40];
    arr: [] u8;
    arr.data = data.data;
    arr.count = data.count;
    written := Wayland.write_array(buf.data, arr);
    assert(written == 8, "write_array(4 bytes) should return 8");
    length := Wayland.read_u32(buf.data);
    assert(length == 4, "write_array length should be 4");
    assert(buf[4] == 10, "write_array data[0]");
    assert(buf[5] == 20, "write_array data[1]");
    assert(buf[6] == 30, "write_array data[2]");
    assert(buf[7] == 40, "write_array data[3]");
    // Next byte should be untouched (still 0xFF)
    assert(buf[8] == 0xFF, "write_array should not write past data when aligned");
    print("  PASS: write_array_padding\n");
}

// --- No silent failures in the connection layer ---
// Each test runs the call under an error-recording logger, so the log_error is an
// assertable side channel. The tests count errors rather than match message text.

test_message_queue_overflow_poisons_batch :: () {
    batch: Wayland.MessageBuilder;
    src := NewArray(batch.out_buf.count + 1, u8,, temp);
    memset(src.data, 0xAB, src.count);

    rec: Error_Recorder;
    defer free_errors(*rec);
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        Wayland.message_queue(*batch, src.data, cast(u32) src.count);
    }

    assert(batch.overflowed, "a message larger than the batch should poison it");
    assert(batch.out_used == 0, "an overflowing message_queue should write nothing, out_used=%", batch.out_used);
    assert(batch.out_buf[0] == 0, "an overflowing message_queue should not touch out_buf");
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: message_queue_overflow_poisons_batch\n");
}

test_message_queue_fd_overflow_poisons_batch :: () {
    batch: Wayland.MessageBuilder;

    rec: Error_Recorder;
    defer free_errors(*rec);
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        for i: 0..batch.out_fds.count  Wayland.message_queue_fd(*batch, cast(s32)(100 + i));
    }

    assert(batch.overflowed, "one fd more than the queue holds should poison the batch");
    assert(batch.out_fds_count == batch.out_fds.count, "the fds that fit stay queued, got %", batch.out_fds_count);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: message_queue_fd_overflow_poisons_batch\n");
}

test_wayland_send_refuses_overflowed_batch :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer { POSIX.close(sv[0]); POSIX.close(sv[1]); }

    sender := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };

    batch: Wayland.MessageBuilder;
    msg: [12] u8;
    Wayland.pack_header(msg.data, object_id = 1, opcode = 0, size = 12);
    Wayland.write_u32(msg.data + 8, 0xDEADBEEF);
    Wayland.message_queue(*batch, msg.data, 12);
    assert(batch.out_used == 12 && !batch.overflowed, "setup: one 12-byte message queued");
    batch.overflowed = true;

    rec: Error_Recorder;
    defer free_errors(*rec);
    ok: bool;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        ok = Wayland.wayland_send(*sender, *batch);
    }

    assert(!ok, "wayland_send should refuse an overflowed batch");
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    assert(batch.out_used == 12 && batch.overflowed, "a refused batch is left as it was");

    peek: [16] u8;
    n := Socket.recv(sv[1], peek.data, peek.count, .DONTWAIT);
    err := POSIX.errno();
    assert(n == -1 && err == POSIX.EAGAIN, "the peer should have received nothing: recv=% errno=%", n, err);
    print("  PASS: wayland_send_refuses_overflowed_batch\n");
}

test_receive_pop_fd_empty_logs_and_returns_minus_one :: () {
    buf: Wayland.ReceiveBuffer;

    rec: Error_Recorder;
    defer free_errors(*rec);
    fd: s32;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        fd = Wayland.receive_pop_fd(*buf);
    }

    assert(fd == -1, "popping an empty fd FIFO should return -1, got %", fd);
    assert(buf.in_fds_read == 0, "popping an empty fd FIFO should not advance the cursor");
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: receive_pop_fd_empty_logs_and_returns_minus_one\n");
}

test_cache_free_unknown_id_logs_and_continues :: () {
    cache: Wayland.Id_Cache;

    rec: Error_Recorder;
    defer free_errors(*rec);
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        Wayland.cache_free(*cache, 42);
    }

    assert(cache.entries.count == 0, "freeing an unknown id should leave the cache empty");
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: cache_free_unknown_id_logs_and_continues\n");
}

test_cache_alloc_uninitialised_connection_returns_zero :: () {
    conn: Wayland.Connection;  // next_id = 1: never initialised past wl_display
    cache: Wayland.Id_Cache;

    rec: Error_Recorder;
    defer free_errors(*rec);
    id: u32;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        id = Wayland.cache_alloc(*cache, *conn);
    }

    assert(id == 0, "cache_alloc on an uninitialised connection should return 0, got %", id);
    assert(cache.entries.count == 0, "a failed id must not enter the cache, got % entries", cache.entries.count);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: cache_alloc_uninitialised_connection_returns_zero\n");
}

test_wayland_send_short_write_keeps_unsent_tail :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer { POSIX.close(sv[0]); POSIX.close(sv[1]); }

    // A minimum-size send buffer and a non-blocking sender make sendmsg take only
    // part of a full batch and then fail with EAGAIN while the peer is not reading.
    // That is a deterministic short write, with no timing involved.
    sndbuf: s32 = 1;  // the kernel raises this to its minimum
    rc = Socket.setsockopt(sv[0], Socket.SOL_SOCKET, Socket.SO_SNDBUF, *sndbuf, size_of(s32));
    assert(rc == 0, "setsockopt(SO_SNDBUF) failed, errno=%", POSIX.errno());
    // The peer is non-blocking too. On a Unix socket the bytes are queued at the
    // peer by the time sendmsg returns, so a drain only runs dry if the sender
    // reported bytes it never sent. That then fails an assert instead of blocking forever.
    for sv {
        fl := POSIX.fcntl(it, POSIX.F_GETFL);
        rc = POSIX.fcntl(it, POSIX.F_SETFL, fl | POSIX.O_NONBLOCK);
        assert(rc == 0, "fcntl(O_NONBLOCK) failed, errno=%", POSIX.errno());
    }

    pipe_fds: [2] s32;
    rc = POSIX.pipe(*pipe_fds);
    assert(rc == 0, "pipe failed, errno=%", POSIX.errno());
    defer { POSIX.close(pipe_fds[0]); POSIX.close(pipe_fds[1]); }

    sender := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    peer   := Wayland.Connection.{ socket_fd = sv[1], next_id = 2 };

    // Fill the whole batch with a position-dependent pattern, so a byte dropped or
    // sent twice anywhere in the stream fails the final comparison.
    batch: Wayland.MessageBuilder;
    src := NewArray(batch.out_buf.count, u8,, temp);
    for * src  it.* = cast(u8)((it_index * 7 + 3) & 0xFF);
    Wayland.message_queue(*batch, src.data, cast(u32) src.count);
    Wayland.message_queue_fd(*batch, pipe_fds[0]);

    inbox: Wayland.ReceiveBuffer;
    rec: Error_Recorder;
    defer free_errors(*rec);
    failed_sends := 0;
    done := false;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        for round: 1..64 {
            before := batch.out_used;
            if Wayland.wayland_send(*sender, *batch) { done = true; break; }

            failed_sends += 1;
            after := batch.out_used;
            assert(after < before, "round %: the short write should have moved some bytes (% left of %)", round, after, before);
            assert(batch.out_fds_count == 0, "round %: the fd rides the first sendmsg, so the batch must not keep it", round);

            // The peer still holds everything, so a retry now moves nothing and
            // must leave the batch exactly as it is.
            assert(!Wayland.wayland_send(*sender, *batch), "round %: a send into a full socket should fail", round);
            assert(batch.out_used == after, "round %: a send that moved nothing should keep the batch, % became %", round, after, batch.out_used);

            // Drain everything sent so far, then send the rest.
            sent_so_far := src.count - batch.out_used;
            while inbox.in_used < sent_so_far {
                n := Wayland.wayland_receive(*peer, *inbox);
                assert(n > 0, "round %: the peer ran dry at % of % bytes sent", round, inbox.in_used, sent_so_far);
            }
        }
        assert(done, "the batch was not fully sent in 64 rounds (% bytes left)", batch.out_used);

        while inbox.in_used < src.count {
            n := Wayland.wayland_receive(*peer, *inbox);
            assert(n > 0, "the peer ran dry at % of % bytes: a send reported bytes it never sent", inbox.in_used, src.count);
        }
    }

    assert(failed_sends >= 1, "setup: the batch must exceed the send buffer, or no short write happened");
    assert(batch.out_used == 0 && batch.out_fds_count == 0, "the final send should reset the batch");
    assert(rec.errors.count == 2 * failed_sends, "one logged error per failed send: % errors for % failures", rec.errors.count, 2 * failed_sends);
    assert(inbox.in_used == src.count, "the peer should hold exactly % bytes, got %", src.count, inbox.in_used);
    assert(memcmp(inbox.in_buf.data, src.data, src.count) == 0, "the peer should receive every byte exactly once, in order");
    assert(inbox.in_fds_count == 1, "the fd should arrive exactly once, got %", inbox.in_fds_count);
    POSIX.close(inbox.in_fds[0]);
    print("  PASS: wayland_send_short_write_keeps_unsent_tail\n");
}

// A peer that closes its end makes recvmsg return 0. Callers read <= 0 as a lost
// connection; the log_error is what says it was the compositor hanging up.
test_wayland_receive_peer_close_logs :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer POSIX.close(sv[0]);
    POSIX.close(sv[1]);  // the server end goes away

    client := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    set_receive_timeout(sv[0], 2);
    inbox: Wayland.ReceiveBuffer;

    rec: Error_Recorder;
    defer free_errors(*rec);
    n: s64;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        n = Wayland.wayland_receive(*client, *inbox);
    }

    assert(n <= 0, "wayland_receive from a closed peer should return <= 0, got %", n);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: wayland_receive_peer_close_logs\n");
}

// An unread partial message that fills the whole receive buffer leaves no room to
// read into. That returns 0 too, so it must be logged as itself, not taken for a
// peer close, and without a read on the (live, silent) socket, which would block.
test_wayland_receive_full_buffer_logs :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer { POSIX.close(sv[0]); POSIX.close(sv[1]); }

    client := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    set_receive_timeout(sv[0], 2);
    inbox: Wayland.ReceiveBuffer;
    inbox.in_used = cast(u32) inbox.in_buf.count;  // all of it unread, nothing consumed

    rec: Error_Recorder;
    defer free_errors(*rec);
    n: s64;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        n = Wayland.wayland_receive(*client, *inbox);
    }

    assert(n == 0, "wayland_receive into a full buffer should return 0, got %", n);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    assert(inbox.in_used == inbox.in_buf.count, "a full buffer keeps its unread bytes, in_used=%", inbox.in_used);
    print("  PASS: wayland_receive_full_buffer_logs\n");
}

// More fds than the incoming queue holds: the queue no longer lines up with the
// messages that reference it, the same break as MSG_CTRUNC, so the receive fails
// (-1, logged) instead of closing the extra fd and carrying on out of step.
test_wayland_receive_fd_queue_overflow_is_fatal :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer { POSIX.close(sv[0]); POSIX.close(sv[1]); }

    pipe_fds: [2] s32;
    rc = POSIX.pipe(*pipe_fds);
    assert(rc == 0, "pipe failed, errno=%", POSIX.errno());
    defer { POSIX.close(pipe_fds[0]); POSIX.close(pipe_fds[1]); }

    server := Wayland.Connection.{ socket_fd = sv[1], next_id = 2 };
    client := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };
    set_receive_timeout(sv[0], 2);

    // One message carrying two fds, into a receive buffer whose fd queue holds one.
    batch: Wayland.MessageBuilder;
    msg: [8] u8;
    Wayland.pack_header(msg.data, object_id = 1, opcode = 0, size = 8);
    Wayland.message_queue(*batch, msg.data, 8);
    Wayland.message_queue_fd(*batch, pipe_fds[0]);
    Wayland.message_queue_fd(*batch, pipe_fds[1]);
    assert(Wayland.wayland_send(*server, *batch), "setup: send of a two-fd message failed");

    inbox: Wayland.ReceiveBuffer(MFDS = 1);

    rec: Error_Recorder;
    defer free_errors(*rec);
    n: s64;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        n = Wayland.wayland_receive(*client, *inbox);
    }

    assert(n == -1, "an fd-queue overflow should fail the receive with -1, got %", n);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    assert(inbox.in_fds_count == 1, "the fd that fit stays queued, in_fds_count=%", inbox.in_fds_count);
    POSIX.close(inbox.in_fds[0]);
    print("  PASS: wayland_receive_fd_queue_overflow_is_fatal\n");
}

// A send to a peer that has closed must come back as an EPIPE error the existing
// failure path logs. Without MSG_NOSIGNAL the kernel raises SIGPIPE instead, whose
// default action kills the process before the assert below can run.
test_wayland_send_closed_peer_is_an_error_not_sigpipe :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer POSIX.close(sv[0]);
    POSIX.close(sv[1]);  // the receiving end goes away

    sender := Wayland.Connection.{ socket_fd = sv[0], next_id = 2 };

    batch: Wayland.MessageBuilder;
    msg: [12] u8;
    Wayland.pack_header(msg.data, object_id = 1, opcode = 0, size = 12);
    Wayland.write_u32(msg.data + 8, 0xDEADBEEF);
    Wayland.message_queue(*batch, msg.data, 12);

    rec: Error_Recorder;
    defer free_errors(*rec);
    ok: bool;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    push_context ctx {
        ok = Wayland.wayland_send(*sender, *batch);
    }

    assert(!ok, "wayland_send to a closed peer should return false");
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    print("  PASS: wayland_send_closed_peer_is_an_error_not_sigpipe\n");
}

// A peer that never sends must fail the read once the receive timeout runs out,
// the way the fake compositors in these suites fail a test that waits for a
// message never sent, instead of blocking the suite forever.
test_receive_timeout_fails_a_silent_peer :: () {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", POSIX.errno());
    defer { POSIX.close(sv[0]); POSIX.close(sv[1]); }
    set_receive_timeout(sv[1], 1);

    client := Wayland.Connection.{ socket_fd = sv[1], next_id = 2 };
    inbox: Wayland.ReceiveBuffer;

    rec: Error_Recorder;
    defer free_errors(*rec);
    n: s64;
    ctx := context;
    ctx.logger      = record_errors;
    ctx.logger_data = *rec;
    start := current_time_monotonic();
    push_context ctx {
        n = Wayland.wayland_receive(*client, *inbox);
    }
    elapsed := to_float64_seconds(current_time_monotonic() - start);

    assert(n == -1, "a receive from a silent peer should time out with -1, got %", n);
    assert(rec.errors.count == 1, "expected exactly one logged error, got %", rec.errors.count);
    assert(elapsed < 2.5, "the receive should return within its 1 s timeout, took % s", elapsed);
    print("  PASS: receive_timeout_fails_a_silent_peer\n");
}

#scope_file

// Collects every .ERROR message logged while it is the context logger.
Error_Recorder :: struct { errors: [..] string; }

record_errors :: (message: string, data: *void, info: Log_Info) {
    if info.common_flags & .ERROR {
        rec := cast(*Error_Recorder) data;
        array_add(*rec.errors, copy_string(message));
    }
}

free_errors :: (rec: *Error_Recorder) {
    for rec.errors  free(it);
    array_free(rec.errors);
}
