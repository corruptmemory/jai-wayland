// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "Pool";
#import "POSIX";

WaylandSession :: struct {
    pool: Pool;
    conn: Connection;
    registry: Wl_Registry;
    compositor: Wl_Compositor;
    wm_base: Xdg_Wm_Base;
    globals: [..] Global_Info;
    // Persistent receive buffer: messages read from the socket but not yet
    // peeked/consumed survive across `for session()` calls. A fresh local
    // buffer per call would silently drop any message that was coalesced into
    // the same socket read as the message a loop body broke on.
    recv: ReceiveBuffer;
    // Set true once the socket is closed (wayland_receive <= 0) or the
    // compositor sends wl_display.error. The drain exits; consumers can check
    // this after their loop to detect disconnection.
    connection_lost: bool;
    // Where a roundtrip drain sends a message that is neither its sync nor one of
    // its own objects (see route_foreign). Null in a bare session.
    foreign_handler: Foreign_Message_Handler;
    // Destroyed objects whose late events can carry fds, oldest first (see
    // note_zombie).
    zombies: [MAX_ZOMBIES] Zombie;
    zombie_count: s32;
}

// A zombie is an object the client has destroyed whose events can carry fds.
// The compositor may have sent it events before reading the destroy, and those
// still arrive. Their fds must be popped and closed: incoming fds ride a FIFO
// apart from the bytes, so a skipped fd-bearing message leaves every later fd
// consumer reading its predecessor's file. wl_display.delete_id, the
// compositor's confirmation of the destroy, retires the zombie. Ids come from
// the sequential allocate_id, so a zombie's id is not reused before then.
Zombie_Kind :: enum u8 { DMABUF_FEEDBACK; DATA_SOURCE; }
Zombie :: struct { id: u32; kind: Zombie_Kind; }
MAX_ZOMBIES :: 32;

// Records that the client destroyed object id, whose kind of events can carry
// fds, so drain_zombie_message closes the fds of its late events. Call right
// after sending the destroy request. A full table forgets its oldest entry,
// with a warning.
note_zombie :: (session: *WaylandSession, id: u32, kind: Zombie_Kind) {
    if session.zombie_count == MAX_ZOMBIES {
        log("Wayland: % destroyed objects await wl_display.delete_id; forgetting the oldest, %, so a late fd sent to it would be stranded",
            MAX_ZOMBIES, session.zombies[0].id, flags = .WARNING);
        retire_zombie(session, 0);
    }
    session.zombies[session.zombie_count] = .{ id = id, kind = kind };
    session.zombie_count += 1;
}

note_zombie :: (id: u32, kind: Zombie_Kind) {
    note_zombie(context.wayland_session, id, kind);
}

// Returns the index of object id in session's zombie table, or -1.
find_zombie :: (session: *WaylandSession, id: u32) -> s32 {
    for 0..session.zombie_count - 1  if session.zombies[it].id == id  return cast(s32) it;
    return -1;
}

// Every reader of the session buffer calls this for each message before its own
// handling, except global discovery, which runs only on a fresh session, before
// any object can be a zombie. A wl_display.delete_id naming a zombie retires it
// and returns false: the message is still the reader's. A message addressed to
// a zombie is decoded by the zombie's kind, which pops its fds from
// session.recv, those fds are closed (a pop that found the FIFO empty has
// logged and closes nothing), and it returns true: the reader skips the
// message. Anything else returns false.
drain_zombie_message :: (session: *WaylandSession, header: *WaylandMessageHeader) -> bool {
    if session.zombie_count == 0  return false;

    if header.object_id == 1 && header.opcode == WL_DISPLAY_DELETE_ID {
        index := find_zombie(session, read_u32(header.payload));
        if index >= 0  retire_zombie(session, index);
        return false;
    }

    index := find_zombie(session, header.object_id);
    if index < 0  return false;

    if session.zombies[index].kind == {
      case .DMABUF_FEEDBACK;
        event: Zwp_Linux_Dmabuf_Feedback_V1_Event;
        unmarshal_event(*event, header.opcode, header.payload, *session.recv);
        if event.kind == .FORMAT_TABLE && event.format_table.fd >= 0  close(cast(s32) event.format_table.fd);
      case .DATA_SOURCE;
        event: Wl_Data_Source_Event;
        unmarshal_event(*event, header.opcode, header.payload, *session.recv);
        if event.kind == .SEND && event.send.fd >= 0  close(cast(s32) event.send.fd);
    }
    return true;
}

#add_context wayland_session: *WaylandSession;

WaylandMessageHeader :: struct {
    object_id: u32;
    opcode: u16;
    msg_size: u32;
    payload: *u8;
}

// A roundtrip drain (a `for session()` loop that waits for its own sync) sees
// every message the compositor sends meanwhile, not only the ones it asked for.
// The handler receives each message the drain does not own. It runs BEFORE the
// loop's deferred byte-consume, so it can read header.payload and must pop any
// fds the message carries; incoming fds ride a separate FIFO (recv.in_fds) that
// only unmarshal pops, so a skipped fd-bearing message would leave its fd at the
// head and the next fd-bearing event would pop the wrong one. A handler never
// consumes bytes and never starts a roundtrip of its own.
Foreign_Message_Handler :: #type (header: *WaylandMessageHeader);

// The fall-through for a drain body: hand a message that is neither the drain's
// sync nor one of its own objects to the session's foreign_handler. Without a
// handler (a bare session whose owner runs its own loops) the message is skipped.
route_foreign :: (header: *WaylandMessageHeader) {
    handler := context.wayland_session.foreign_handler;
    if handler  handler(header);
}

// One message copied out of the receive buffer, so it outlives the drain that
// saw it. Only a message that carries no fd can be captured: a captured message
// is decoded later, and the fd FIFO cannot wait for it.
Captured_Message :: struct {
    object_id: u32;
    opcode: u16;
    payload: [] u8;
}

// Appends to list a copy of the message that header describes. The payload copy
// is allocated with the list's allocator, so free_captured_messages frees it
// whatever the context is then.
capture_message :: (list: *[..] Captured_Message, header: WaylandMessageHeader) {
    m := array_add(list);
    m.object_id = header.object_id;
    m.opcode    = header.opcode;
    count := cast(s64) header.msg_size - HEADER_SIZE;
    if count > 0 {
        m.payload.data  = alloc(count,, list.allocator);
        m.payload.count = count;
        memcpy(m.payload.data, header.payload, count);
    }
}

// A header for m, for the decoders that read a message in place (unmarshal_event
// and the get_*_event helpers). Its payload points into m, so it is valid while m
// is.
captured_header :: (m: Captured_Message) -> WaylandMessageHeader {
    return .{
        object_id = m.object_id,
        opcode    = m.opcode,
        msg_size  = cast(u32) (HEADER_SIZE + m.payload.count),
        payload   = m.payload.data,
    };
}

// Frees every captured payload and the list's storage; the list is left empty.
free_captured_messages :: (list: *[..] Captured_Message) {
    for list.*  if it.payload.count  free(it.payload.data,, list.allocator);
    array_reset(list);
}

for_expansion :: (session: *WaylandSession, body: Code, flags: For_Flags) #expand {
    // Drain the PERSISTENT receive buffer owned by the session, not a fresh
    // local one. Leftover (already-read-but-not-peeked) messages survive across
    // `for session()` calls. Keep the backtick binding named `recv` — existing
    // loop bodies call unmarshal(*args, it.payload, recv) and read_u32(it.payload).
    `recv := *session.recv;

    // A body `break` is remapped (#insert below) to break this named outer
    // loop, which is a normal early exit and must NOT set connection_lost.
    while drain_loop := true {
        // Once the connection is dead, re-entering `for session()` must be a cheap
        // no-op rather than spinning on a closed socket (wayland_receive would
        // return 0 immediately every call). connection_lost is terminal — never
        // reset — so this also makes every later drain inert. The upcoming event
        // pump (Slice 3) relies on this to poll safely after a disconnect.
        if session.connection_lost  break;

        // Process already-buffered messages BEFORE blocking on the socket: only
        // call wayland_receive (which blocks) once the buffer has no full message.
        msg, size := receive_peek_message(`recv);
        if msg == null {
            bts := wayland_receive(*session.conn, `recv);
            if bts <= 0 {
                session.connection_lost = true;
                break;
            }
            msg, size = receive_peek_message(`recv);
        }

        while msg != null {
            header: WaylandMessageHeader;
            header.object_id, header.opcode, header.msg_size = unpack_header(msg);
            header.payload = msg + HEADER_SIZE;

            // defer ensures the current message is consumed even if the body
            // uses 'continue' or 'break'. Re-peeks so the inner loop advances.
            // Leftover (un-peeked) messages stay in session.recv for next call.
            defer {
                receive_consume_message(`recv, header.msg_size);
                msg, size = receive_peek_message(`recv);
            }

            if header.object_id == 1 && header.opcode == WL_DISPLAY_ERROR {
                err_obj := read_u32(header.payload);
                err_code := read_u32(header.payload + 4);
                err_msg, _ := read_string(header.payload + 8);
                log("FATAL: wl_display.error object=% code=%: %", err_obj, err_code, err_msg, flags=.ERROR);
                session.connection_lost = true;
                break drain_loop;
            } else if header.object_id == session.wm_base.id && header.opcode == XDG_WM_BASE_PING {
                serial := read_u32(header.payload);
                ping_batch: MessageBuilder;
                xdg_wm_base_pong(*ping_batch, *session.wm_base, serial);
                wayland_send(*session.conn, *ping_batch);
            } else if drain_zombie_message(session, *header) {
                // A late event to an object this client destroyed; its fds are closed.
            } else {
                `it := header;
                `it_index := 0;
                #insert(break=break drain_loop) body;
            }
        }
    }
}

init_wayland_session :: () -> bool {
    s := New(WaylandSession);
    context.wayland_session = s;
    set_allocators(*s.pool);

    if !wayland_connect(*s.conn) {
        log("Could not connect to Wayland compositor.", flags=.ERROR);
        release(*s.pool);
        free(s);
        return false;
    }

    // All allocations during discovery (globals array, copy_string'd interface
    // names) go through the pool — released in one shot by end_wayland_session.
    new_context := context;
    new_context.allocator.proc = pool_allocator_proc;
    new_context.allocator.data = *s.pool;
    discovered: bool;
    push_context new_context {
        _, discovered = discover_globals();
    }
    if !discovered {
        log("Wayland global discovery failed.", flags=.ERROR);
        release_session(s);
        return false;
    }

    _, comp_ok := get_global("wl_compositor");
    _, shm_ok  := get_global("wl_shm");
    _, wm_ok   := get_global("xdg_wm_base");

    if !comp_ok || !shm_ok || !wm_ok {
        log("Missing required globals", flags=.ERROR);
        release_session(s);
        return false;
    }

    s.compositor = Wl_Compositor.{ id = allocate_id() };
    s.wm_base    = Xdg_Wm_Base.{ id = allocate_id() };

    batch: MessageBuilder;
    wl_registry_bind(*batch, *s.registry, *s.compositor);
    wl_registry_bind(*batch, *s.registry, *s.wm_base);
    wayland_send(*s.conn, *batch);

    return true;
}

end_wayland_session :: () {
    release_session(context.wayland_session);
}

// Closes the session's socket and every fd it received but never decoded (a
// loop that stopped early, a connection lost mid-message), releases its pool
// and frees it.
release_session :: (s: *WaylandSession) {
    receive_close_unread_fds(*s.recv);
    wayland_disconnect(*s.conn);
    release(*s.pool);
    free(s);
}

globals :: inline () -> [] Global_Info {
    return context.wayland_session.globals;
}

session :: inline () -> *WaylandSession {
    return context.wayland_session;
}

connection :: inline () -> *Connection {
    return *context.wayland_session.conn;
}

registry :: inline () -> *Wl_Registry {
    return *context.wayland_session.registry;
}

compositor :: inline () -> *Wl_Compositor {
    return *context.wayland_session.compositor;
}

wm_base :: inline () -> *Xdg_Wm_Base {
    return *context.wayland_session.wm_base;
}

allocate_id :: inline () -> u32 {
    return allocate_id(*context.wayland_session.conn);
}

cache_alloc :: inline (cache: *Id_Cache) -> u32 {
    return cache_alloc(cache, *context.wayland_session.conn);
}

// Sends batch on the session's connection. Replies are read only through the
// session's own receive buffer (`for session()`), never here.
wayland_send :: inline (batch: *MessageBuilder) -> bool {
    return wayland_send(*context.wayland_session.conn, batch);
}

#scope_file

// Removes zombie index, shifting the later ones down so the table stays in
// destroy order and index 0 is always the oldest.
retire_zombie :: (session: *WaylandSession, index: s32) {
    for index..session.zombie_count - 2  session.zombies[it] = session.zombies[it + 1];
    session.zombie_count -= 1;
}
