// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "POSIX";
#import "String";
Wayland :: #import,dir "../modules/wayland";
Socket  :: #import "Socket";
#load "fixtures/receive_timeout.jai";
#load "fixtures/open_fds.jai";

main :: () {
    print("=== Registry Tests ===\n\n");

    test_bind_by_global_info_writes_each_name();
    test_bind_by_global_info_negotiates_min_version();
    test_discover_globals_leaves_later_bytes_buffered();
    test_discover_globals_closed_peer_fails();
    test_discover_globals_display_error_fails();

    print("\n=== All registry tests passed ===\n");
}

// The fields of one wl_registry.bind message as it sits in a MessageBuilder.
Bind_Message :: struct {
    object_id:      u32;
    opcode:         u16;
    size:           u32;
    name:           u32;
    interface_name: string;
    version:        u32;
    new_id:         u32;
}

// Decode the wl_registry.bind message at src. The header's size word must
// cover exactly the fields that follow it.
read_bind_message :: (src: *u8) -> Bind_Message {
    m: Bind_Message;
    object_id, opcode, size := Wayland.unpack_header(src);
    m.object_id = object_id;
    m.opcode    = opcode;
    m.size      = size;

    offset: u32 = Wayland.HEADER_SIZE;
    m.name = Wayland.read_u32(src + offset);
    offset += 4;
    iface, iface_bytes := Wayland.read_string(src + offset);
    m.interface_name = iface;
    offset += iface_bytes;
    m.version = Wayland.read_u32(src + offset);
    offset += 4;
    m.new_id = Wayland.read_u32(src + offset);
    offset += 4;

    assert(offset == m.size, "header size % != decoded bytes %", m.size, offset);
    return m;
}

// Two globals share the interface name "wl_output" (two monitors). Each bind
// must carry its own compositor-assigned name, not the first match's.
test_bind_by_global_info_writes_each_name :: () {
    registry := Wayland.Wl_Registry.{ id = 2 };
    first  := Wayland.Global_Info.{ name = 10, interface_name = "wl_output", version = 4 };
    second := Wayland.Global_Info.{ name = 11, interface_name = "wl_output", version = 4 };

    batch: Wayland.MessageBuilder;
    ok := Wayland.wl_registry_bind(*batch, *registry, first, 3, type_info(Wayland.Wl_Output));
    assert(ok, "bind of global 10 returned false");
    ok = Wayland.wl_registry_bind(*batch, *registry, second, 4, type_info(Wayland.Wl_Output));
    assert(ok, "bind of global 11 returned false");

    a := read_bind_message(batch.out_buf.data);
    b := read_bind_message(batch.out_buf.data + a.size);
    assert(a.size + b.size == batch.out_used, "two messages span % bytes, batch holds %", a.size + b.size, batch.out_used);

    assert(a.object_id == 2, "first message object id = %", a.object_id);
    assert(a.opcode == Wayland.WL_REGISTRY_BIND, "first message opcode = %", a.opcode);
    assert(a.name == 10, "first message binds global name %, want 10", a.name);
    assert(a.interface_name == "wl_output", "first message interface = \"%\"", a.interface_name);
    assert(a.new_id == 3, "first message new_id = %, want 3", a.new_id);

    assert(b.object_id == 2, "second message object id = %", b.object_id);
    assert(b.opcode == Wayland.WL_REGISTRY_BIND, "second message opcode = %", b.opcode);
    assert(b.name == 11, "second message binds global name %, want 11", b.name);
    assert(b.interface_name == "wl_output", "second message interface = \"%\"", b.interface_name);
    assert(b.new_id == 4, "second message new_id = %, want 4", b.new_id);

    print("  PASS: bind_by_global_info_writes_each_name\n");
}

// The bound version is min(advertised, supported): an old compositor's
// version wins when it is lower, the descriptor's when the compositor's is higher.
test_bind_by_global_info_negotiates_min_version :: () {
    // The generated Wl_Output struct carries only `id`; the supported version
    // lives on its interface descriptor.
    supported := Wayland.WL_OUTPUT_INTERFACE.version;
    assert(supported > 1 && supported < 99, "descriptor version % cannot tell the two cases apart", supported);

    registry := Wayland.Wl_Registry.{ id = 2 };
    older := Wayland.Global_Info.{ name = 10, interface_name = "wl_output", version = 1 };
    newer := Wayland.Global_Info.{ name = 11, interface_name = "wl_output", version = 99 };

    batch: Wayland.MessageBuilder;
    ok := Wayland.wl_registry_bind(*batch, *registry, older, 3, type_info(Wayland.Wl_Output));
    assert(ok, "bind of the version-1 global returned false");
    ok = Wayland.wl_registry_bind(*batch, *registry, newer, 4, type_info(Wayland.Wl_Output));
    assert(ok, "bind of the version-99 global returned false");

    a := read_bind_message(batch.out_buf.data);
    b := read_bind_message(batch.out_buf.data + a.size);

    assert(a.version == 1, "advertised 1, bound %, want 1", a.version);
    assert(b.version == supported, "advertised 99, bound %, want the descriptor's %", b.version, supported);

    print("  PASS: bind_by_global_info_negotiates_min_version\n");
}

// discover_globals stops at its sync's done: a whole message after it and the
// first bytes of the next stay in the caller's buffer, and the rest of that
// message, read later, completes it.
test_discover_globals_leaves_later_bytes_buffered :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    fd_baseline := count_open_fds();

    first: Wayland.MessageBuilder;
    marshal_global(*first, 1, "wl_compositor", 6);
    marshal_global(*first, 2, "wl_shm", 1);
    callback_done: Wayland.Wl_Callback_Done_Args;
    Wayland.marshal(*first, CALLBACK_ID, Wayland.WL_CALLBACK_DONE, *callback_done);
    delete_id := Wayland.Wl_Display_Delete_Id_Args.{ id = CALLBACK_ID };
    Wayland.marshal(*first, 1, Wayland.WL_DISPLAY_DELETE_ID, *delete_id);
    third: Wayland.MessageBuilder;
    marshal_global(*third, 3, "xdg_wm_base", 5);
    write_all(sv[0], first.out_buf.data, first.out_used);
    write_all(sv[0], third.out_buf.data, 6);

    conn := Wayland.Connection.{ socket_fd = sv[1], next_id = REGISTRY_ID };
    recv: Wayland.ReceiveBuffer;
    globals: [..] Wayland.Global_Info;
    registry_id, ok := Wayland.discover_globals(*conn, *recv, *globals);

    assert(ok, "discovery failed");
    assert(registry_id == REGISTRY_ID, "registry id %, want %", registry_id, REGISTRY_ID);
    assert(globals.count == 2, "% globals, want 2", globals.count);
    assert(globals[0].name == 1 && globals[0].interface_name == "wl_compositor" && globals[0].version == 6,
           "first global is % % v%", globals[0].name, globals[0].interface_name, globals[0].version);
    assert(globals[1].name == 2 && globals[1].interface_name == "wl_shm" && globals[1].version == 1,
           "second global is % % v%", globals[1].name, globals[1].interface_name, globals[1].version);

    msg, size := Wayland.receive_peek_message(*recv);
    assert(msg != null, "the delete_id after the sync's done was not left in the buffer");
    object_id, opcode := Wayland.unpack_header(msg);
    assert(object_id == 1 && opcode == Wayland.WL_DISPLAY_DELETE_ID, "the buffered message is (%, %), want the delete_id", object_id, opcode);
    deleted := Wayland.read_u32(msg + Wayland.HEADER_SIZE);
    assert(deleted == CALLBACK_ID, "the delete_id names %, want %", deleted, CALLBACK_ID);
    Wayland.receive_consume_message(*recv, size);
    msg, size = Wayland.receive_peek_message(*recv);
    assert(msg == null, "a partial message peeked as whole");

    write_all(sv[0], third.out_buf.data + 6, third.out_used - 6);
    assert(Wayland.wayland_receive(*conn, *recv) > 0, "the rest of the third global did not arrive");
    msg, size = Wayland.receive_peek_message(*recv);
    assert(msg != null, "the completed third global does not peek");
    object_id, opcode = Wayland.unpack_header(msg);
    assert(object_id == REGISTRY_ID && opcode == Wayland.WL_REGISTRY_GLOBAL, "the completed message is (%, %), want a global", object_id, opcode);
    name := Wayland.read_u32(msg + Wayland.HEADER_SIZE);
    iface := Wayland.read_string(msg + Wayland.HEADER_SIZE + 4);
    assert(name == 3 && iface == "xdg_wm_base", "the completed global is % %, want 3 xdg_wm_base", name, iface);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: discover_globals_leaves_later_bytes_buffered\n");
}

// A compositor that closes the connection before the sync's done fails
// discovery with a logged error, without hanging.
test_discover_globals_closed_peer_fails :: () {
    sv := make_socketpair();
    defer close(sv[1]);
    batch: Wayland.MessageBuilder;
    marshal_global(*batch, 1, "wl_compositor", 6);
    write_all(sv[0], batch.out_buf.data, batch.out_used);
    close(sv[0]);
    fd_baseline := count_open_fds();

    conn := Wayland.Connection.{ socket_fd = sv[1], next_id = REGISTRY_ID };
    recv: Wayland.ReceiveBuffer;
    globals: [..] Wayland.Global_Info;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ok: bool;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        _, ok = Wayland.discover_globals(*conn, *recv, *globals);
    }

    assert(!ok, "discovery over a closed connection reported success");
    assert(rec.errors.count >= 1, "the closed connection was not logged");
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: discover_globals_closed_peer_fails\n");
}

// A wl_display.error during discovery fails it with one logged error carrying
// the compositor's message.
test_discover_globals_display_error_fails :: () {
    sv := make_socketpair();
    defer { close(sv[0]); close(sv[1]); }
    batch: Wayland.MessageBuilder;
    display_error := Display_Error_Args.{ object_id = REGISTRY_ID, code = 1, message = "bad" };
    Wayland.marshal(*batch, 1, Wayland.WL_DISPLAY_ERROR, *display_error);
    write_all(sv[0], batch.out_buf.data, batch.out_used);
    fd_baseline := count_open_fds();

    conn := Wayland.Connection.{ socket_fd = sv[1], next_id = REGISTRY_ID };
    recv: Wayland.ReceiveBuffer;
    globals: [..] Wayland.Global_Info;
    rec: Log_Recorder;
    defer free_log_recorder(*rec);
    ok: bool;
    ctx := context;
    ctx.logger      = record_log;
    ctx.logger_data = *rec;
    push_context ctx {
        _, ok = Wayland.discover_globals(*conn, *recv, *globals);
    }

    assert(!ok, "discovery after wl_display.error reported success");
    assert(rec.errors.count == 1, "wl_display.error logged % error(s), want one", rec.errors.count);
    assert(contains(rec.errors[0], "bad"), "the error does not carry the compositor's message: %", rec.errors[0]);
    assert(count_open_fds() == fd_baseline, "open fds: % -> %", fd_baseline, count_open_fds());

    print("  PASS: discover_globals_display_error_fails\n");
}

#scope_file

REGISTRY_ID :: 2;
CALLBACK_ID :: 3;

// wl_display.error's wire layout, with the object as a plain id.
Display_Error_Args :: struct { object_id: u32; code: u32; message: string; }

marshal_global :: (batch: *Wayland.MessageBuilder, name: u32, interface_name: string, version: u32) {
    global := Wayland.Wl_Registry_Global_Args.{ name = name, interface_ = interface_name, version = version };
    Wayland.marshal(batch, REGISTRY_ID, Wayland.WL_REGISTRY_GLOBAL, *global);
}

// A socketpair whose client end, sv[1], has a 2-second receive timeout.
make_socketpair :: () -> [2] s32 {
    sv: [2] s32;
    rc := Socket.socketpair(Socket.AF_LOCAL, .STREAM, cast(Socket.IPPROTO) 0, *sv);
    assert(rc == 0, "socketpair failed, errno=%", errno());
    set_receive_timeout(sv[1], 2);
    return sv;
}

write_all :: (fd: s32, data: *u8, count: s64) {
    written := write(fd, data, cast(u64) count);
    assert(written == count, "write of % bytes to fd % returned %, errno=%", count, fd, written, errno());
}

// Collects every .ERROR message logged while it is the context logger.
Log_Recorder :: struct { errors: [..] string; }

record_log :: (message: string, data: *void, info: Log_Info) {
    if info.common_flags & .ERROR  array_add(*(cast(*Log_Recorder) data).errors, copy_string(message));
}

free_log_recorder :: (rec: *Log_Recorder) {
    for rec.errors  free(it);
    array_free(rec.errors);
}
