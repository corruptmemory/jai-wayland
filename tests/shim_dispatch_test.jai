// Unit test for the libwayland_shim event/dispatch engine.
// Run: ./build.sh - shim_test
//
// Crafts synthetic compositor events, runs them through demux_buffer +
// decode_and_dispatch, and asserts the decoded args arrive at a REAL-signature
// listener invoked through the fixed 12-u64 wide signature — the ABI trick that lets
// the engine call any listener with no C trampoline. Also pins what happens to the
// fds of events nobody will receive: those sent to a destroyed proxy before the
// compositor's wl_display.delete_id, and those of a queued event whose proxy is gone
// by dispatch.

#import "Basic";
#import "POSIX";
#import "String";
S :: #import,dir "../modules/libwayland_shim";

main :: () {
    S.shim_context = context;

    test_decode_and_wide_invoke();
    test_event_for_destroyed_proxy_closes_its_fd();
    test_live_event_after_zombie_event_gets_own_fd();
    test_delete_id_retires_zombie_proxy();
    test_server_id_and_fdless_interface_leave_no_zombie();
    test_delete_id_before_destroy_leaves_no_zombie();
    test_undelivered_event_closes_its_fds();
    test_event_past_event_count_is_logged_and_dropped();
    test_second_destroy_and_wrapper_destroy_follow_the_registered_proxy();
    test_event_read_before_its_proxy_existed();

    print("\nshim_dispatch_test: ALL PASS\n");
}

// An event "us" (uint, string) for a live proxy is routed to its queue, decoded,
// and delivered with the listener's data and proxy first.
test_decode_and_wide_invoke :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 5, *us_iface, 1, *display.default_queue);
    vtable: [1] *void;
    vtable[0] = cast(*void) on_us_event;
    my_data := cast(*void) 0xD00D;
    S.wl_proxy_add_listener(p, cast(*void) vtable.data, my_data);

    // payload = 4 (uint) + 4 (len=3) + 4 ("hi\0"+pad) = 12; total size = 20.
    payload: [12] u8;
    w32(payload.data, 0, 0xCAFE);
    w32(payload.data, 4, 3);
    payload[8] = #char "h"; payload[9] = #char "i"; payload[10] = 0; payload[11] = 0;
    push_message(display, 5, 0, payload);

    S.demux_buffer(display);
    assert(display.default_queue.pending.count == 1, "demux routed exactly 1 event");
    print("  PASS: demux routed event to its queue\n");

    n := S.decode_and_dispatch(*display.default_queue);
    assert(n == 1, "dispatched exactly 1 event, got %", n);
    assert(display.default_queue.pending.count == 0, "queue drained after dispatch");

    assert(rec_data  == my_data,        "listener data arg");
    assert(rec_proxy == cast(*void) p,  "listener proxy arg");
    assert(rec_val   == 0xCAFE,         "decoded uint: got 0x%", formatInt(rec_val, base=16));
    s := to_string(rec_str_buf.data);
    assert(s == "hi", "decoded string: got '%'", s);
    print("  PASS: decode + wide-signature invoke (data, proxy, uint, string all correct)\n");
}

// An fd event that arrives for a proxy destroyed before the compositor's
// delete_id has its fd popped and closed, and nothing is queued.
test_event_for_destroyed_proxy_closes_its_fd :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 5, *fd_iface, 1, *display.default_queue);
    S.wl_proxy_destroy(p);
    assert(display.zombies.count == 1 && display.zombies[0].id == 5,
           "wl_proxy_destroy left % zombie(s), want one for id 5", display.zombies.count);

    pipe := make_pipe();
    defer close(pipe.read_end);
    push_fd(display, pipe.write_end);
    push_message(display, 5, 0, u32_payload(7));

    S.demux_buffer(display);
    assert(display.in_buf.in_fds_read == display.in_buf.in_fds_count,
           "the fd FIFO still holds % fd(s)", display.in_buf.in_fds_count - display.in_buf.in_fds_read);
    assert(display.in_buf.in_read == display.in_buf.in_used, "the zombie's event was not consumed");
    assert(display.default_queue.pending.count == 0, "the zombie's event was queued");
    assert(write_end_closed(pipe.read_end), "the fd sent to the destroyed proxy is still open");

    print("  PASS: event_for_destroyed_proxy_closes_its_fd\n");
}

// A zombie's fd event followed in the same read by a live proxy's: the live
// listener receives the second fd, not the first.
test_live_event_after_zombie_event_gets_own_fd :: () {
    display := make_display();
    defer free_display(display);

    dead := S.make_proxy(display, 5, *fd_iface, 1, *display.default_queue);
    // The destructor-request path: marshal fd_iface's request 0 with the destroy flag.
    S.wl_proxy_marshal_array_flags(dead, 0, null, 1, S.WL_MARSHAL_FLAG_DESTROY, null);
    assert(display.zombies.count == 1, "a destructor request left % zombie(s), want 1", display.zombies.count);

    live := S.make_proxy(display, 6, *fd_iface, 1, *display.default_queue);
    vtable: [1] *void;
    vtable[0] = cast(*void) on_fd_event;
    S.wl_proxy_add_listener(live, cast(*void) vtable.data, null);

    first  := make_pipe();
    second := make_pipe();
    defer close(first.read_end);
    defer close(second.read_end);
    push_fd(display, first.write_end);
    push_message(display, 5, 0, u32_payload(7));
    push_fd(display, second.write_end);
    push_message(display, 6, 0, u32_payload(8));

    S.demux_buffer(display);
    assert(display.default_queue.pending.count == 1, "% event(s) queued, want the live proxy's one",
           display.default_queue.pending.count);
    n := S.decode_and_dispatch(*display.default_queue);
    assert(n == 1, "dispatched % event(s), want 1", n);
    assert(rec_fd == second.write_end && rec_val == 8,
           "the live listener got fd % and value %, want fd % and 8", rec_fd, rec_val, second.write_end);
    assert(write_end_closed(first.read_end), "the zombie's fd is still open");
    assert(!write_end_closed(second.read_end), "the live listener's fd was closed under it");
    close(second.write_end);  // the listener owns it

    print("  PASS: live_event_after_zombie_event_gets_own_fd\n");
}

// wl_display.delete_id for a zombie's id retires the zombie; the event itself is
// queued for the display.
test_delete_id_retires_zombie_proxy :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 5, *fd_iface, 1, *display.default_queue);
    S.wl_proxy_destroy(p);
    assert(display.zombies.count == 1, "no zombie for the destroyed proxy");

    push_message(display, 1, DELETE_ID_OPCODE, u32_payload(5));
    S.demux_buffer(display);
    assert(display.zombies.count == 0, "delete_id(5) left % zombie(s)", display.zombies.count);
    assert(display.default_queue.pending.count == 1, "the delete_id event was not queued for the display");
    S.decode_and_dispatch(*display.default_queue);

    print("  PASS: delete_id_retires_zombie_proxy\n");
}

// A server-allocated id, and an interface with no fd event, leave no zombie.
test_server_id_and_fdless_interface_leave_no_zombie :: () {
    display := make_display();
    defer free_display(display);

    server := S.make_proxy(display, 0xFF000001, *fd_iface, 1, *display.default_queue);
    S.wl_proxy_destroy(server);
    fdless := S.make_proxy(display, 7, *us_iface, 1, *display.default_queue);
    S.wl_proxy_destroy(fdless);
    assert(display.zombies.count == 0, "% zombie(s) left by a server id and an fd-less interface", display.zombies.count);
    assert(S.find_proxy(display, 0xFF000001) == null && S.find_proxy(display, 7) == null,
           "a destroyed proxy is still registered");

    print("  PASS: server_id_and_fdless_interface_leave_no_zombie\n");
}

// A proxy whose delete_id arrived while it was live (a wl_callback's done and
// delete_id in one read) leaves no zombie when it is destroyed.
test_delete_id_before_destroy_leaves_no_zombie :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 6, *fd_iface, 1, *display.default_queue);
    push_message(display, 1, DELETE_ID_OPCODE, u32_payload(6));
    S.demux_buffer(display);
    S.decode_and_dispatch(*display.default_queue);
    S.wl_proxy_destroy(p);
    assert(display.zombies.count == 0, "a proxy destroyed after its delete_id left % zombie(s)", display.zombies.count);

    print("  PASS: delete_id_before_destroy_leaves_no_zombie\n");
}

// An fd event queued for a live proxy that is destroyed before dispatch is not
// delivered, and its fd is closed.
test_undelivered_event_closes_its_fds :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 5, *fd_iface, 1, *display.default_queue);
    vtable: [1] *void;
    vtable[0] = cast(*void) on_fd_event;
    S.wl_proxy_add_listener(p, cast(*void) vtable.data, null);

    pipe := make_pipe();
    defer close(pipe.read_end);
    push_fd(display, pipe.write_end);
    push_message(display, 5, 0, u32_payload(7));
    S.demux_buffer(display);
    assert(display.default_queue.pending.count == 1, "the live proxy's event was not queued");
    assert(!write_end_closed(pipe.read_end), "demux closed a live proxy's fd");

    S.wl_proxy_destroy(p);
    rec_fd = -2;
    n := S.decode_and_dispatch(*display.default_queue);
    assert(n == 0 && rec_fd == -2, "an event for a destroyed proxy was delivered");
    assert(write_end_closed(pipe.read_end), "the undelivered event's fd is still open");

    print("  PASS: undelivered_event_closes_its_fds\n");
}

// An event whose opcode its proxy's interface does not define is logged with the
// object id and opcode, consumed, and not queued.
test_event_past_event_count_is_logged_and_dropped :: () {
    display := make_display();
    defer free_display(display);
    S.make_proxy(display, 5, *us_iface, 1, *display.default_queue);

    errors: [..] string;
    defer { for errors  free(it); array_free(errors); }
    ctx := context;
    ctx.logger      = record_error;
    ctx.logger_data = *errors;
    push_context ctx {
        push_message(display, 5, 3, u32_payload(7));
        S.demux_buffer(display);
    }
    assert(errors.count == 1, "an undefined opcode logged % error(s), want 1", errors.count);
    assert(contains(errors[0], "object 5") && contains(errors[0], "opcode 3"),
           "the error does not name the object and opcode: %", errors[0]);
    assert(display.in_buf.in_read == display.in_buf.in_used, "the event was not consumed");
    assert(display.default_queue.pending.count == 0, "the event was queued");

    print("  PASS: event_past_event_count_is_logged_and_dropped\n");
}

// A second destroy of the same proxy adds no second zombie. A destructor sent
// through a wrapper, which shares its object's id and copied its fields before
// the object's delete_id arrived, follows the registered object: no zombie.
test_second_destroy_and_wrapper_destroy_follow_the_registered_proxy :: () {
    display := make_display();
    defer free_display(display);

    p := S.make_proxy(display, 5, *fd_iface, 1, *display.default_queue);
    S.wl_proxy_destroy(p);
    S.wl_proxy_destroy(p);
    assert(display.zombies.count == 1, "two destroys of one proxy left % zombie(s), want 1", display.zombies.count);

    q := S.make_proxy(display, 6, *fd_iface, 1, *display.default_queue);
    wrapper := S.wl_proxy_create_wrapper(q);
    push_message(display, 1, DELETE_ID_OPCODE, u32_payload(6));
    S.demux_buffer(display);
    S.decode_and_dispatch(*display.default_queue);
    S.wl_proxy_marshal_array_flags(wrapper, 0, null, 1, S.WL_MARSHAL_FLAG_DESTROY, null);
    assert(S.find_proxy(display, 6) == null, "the destructor sent through the wrapper left id 6 registered");
    assert(display.zombies.count == 1 && display.zombies[0].id == 5,
           "the wrapper's destroy left % zombie(s), want only id 5's", display.zombies.count);

    print("  PASS: second_destroy_and_wrapper_destroy_follow_the_registered_proxy\n");
}

// An event read while its id has neither a proxy nor a zombie is queued with no
// fds popped. If the proxy exists by dispatch (a server-created object is made when
// the event creating it is dispatched), the event is delivered only when it fits
// the interface: a defined opcode whose fds were popped. Otherwise it is logged
// and dropped, with no listener called and no out-of-range read.
test_event_read_before_its_proxy_existed :: () {
    display := make_display();
    defer free_display(display);

    errors: [..] string;
    defer { for errors  free(it); array_free(errors); }
    ctx := context;
    ctx.logger      = record_error;
    ctx.logger_data = *errors;

    pipe := make_pipe();
    defer close(pipe.read_end);
    defer close(pipe.write_end);   // never popped, so never handed to anyone
    push_message(display, 9, 0, hi_payload());          // fits: "us" on us_iface
    push_fd(display, pipe.write_end);
    push_message(display, 10, 0, u32_payload(7));       // "hu" whose fd stays in the FIFO
    push_message(display, 11, 3, u32_payload(7));       // an opcode us_iface does not define
    push_context ctx {
        S.demux_buffer(display);
    }
    assert(errors.count == 0, "demux logged % error(s) for ids it had no proxy for", errors.count);
    assert(display.default_queue.pending.count == 3, "% event(s) queued, want 3", display.default_queue.pending.count);
    assert(display.in_buf.in_fds_read == 0, "demux popped an fd for an id with no proxy and no zombie");

    vtable_us: [1] *void;
    vtable_us[0] = cast(*void) on_us_event;
    vtable_fd: [1] *void;
    vtable_fd[0] = cast(*void) on_fd_event;
    S.wl_proxy_add_listener(S.make_proxy(display, 9,  *us_iface, 1, *display.default_queue), cast(*void) vtable_us.data, null);
    S.wl_proxy_add_listener(S.make_proxy(display, 10, *fd_iface, 1, *display.default_queue), cast(*void) vtable_fd.data, null);
    S.wl_proxy_add_listener(S.make_proxy(display, 11, *us_iface, 1, *display.default_queue), cast(*void) vtable_us.data, null);

    rec_val = 0;
    rec_fd  = -2;
    n: int;
    push_context ctx {
        n = S.decode_and_dispatch(*display.default_queue);
    }
    assert(n == 1 && rec_val == 0xCAFE, "dispatched % event(s) (value 0x%), want only the fitting one",
           n, formatInt(rec_val, base = 16));
    assert(rec_fd == -2, "the fd event read before its proxy existed was delivered");
    assert(errors.count == 2, "dispatch logged % error(s), want one per unfitting event", errors.count);
    assert(contains(errors[0], "object 10") && contains(errors[1], "object 11"),
           "the errors do not name objects 10 and 11: % / %", errors[0], errors[1]);
    assert(!write_end_closed(pipe.read_end), "dispatch closed an fd it never popped");

    print("  PASS: event_read_before_its_proxy_existed\n");
}

#scope_file

DELETE_ID_OPCODE :: 1;   // wl_display.delete_id

// What the listeners record (the string copied out, since the event payload is
// freed after dispatch: the contract real libwayland listeners live under).
rec_data:    *void;
rec_proxy:   *void;
rec_val:     u32;
rec_fd:      s32;
rec_str_buf: [64] u8;

// The listener for event "us" (uint, string). #c_call, no context, so the string
// copy is a manual NUL-bounded loop (no to_string).
on_us_event :: (data: *void, proxy: *void, val: u32, str: *u8) #c_call {
    rec_data  = data;
    rec_proxy = proxy;
    rec_val   = val;
    i := 0;
    while str != null && str[i] != 0 && i < 63 { rec_str_buf[i] = str[i]; i += 1; }
    rec_str_buf[i] = 0;
}

// The listener for event "hu" (fd, uint).
on_fd_event :: (data: *void, proxy: *void, fd: s32, val: u32) #c_call {
    rec_fd  = fd;
    rec_val = val;
}

// Interface "evt": one event "us", no requests. String literals convert to the C
// strings the ABI structs hold, as in the shim's own tables.
us_events: [1] S.wl_message = .[ .{ "ping", "us", null } ];
us_iface:  S.wl_interface = .{ name = "evt", version = 1, event_count = 1, events = us_events.data };

// Interface "fdevt": one event "hu" (fd, uint) and one request, a destructor "".
fd_events:   [1] S.wl_message = .[ .{ "fd", "hu", null } ];
fd_requests: [1] S.wl_message = .[ .{ "destroy", "", null } ];
fd_iface:    S.wl_interface = .{ name = "fdevt", version = 1,
                                 method_count = 1, methods = fd_requests.data,
                                 event_count = 1, events = fd_events.data };

// A display as wl_display_connect sets one up, with no connection: its own proxy
// registered as id 1, and the default queue pointing back at it.
make_display :: () -> *S.Wl_Display {
    display := New(S.Wl_Display);
    display.proxy.id         = 1;
    display.proxy.interface_ = *S.wl_display_interface;
    display.proxy.version    = 1;
    display.proxy.display    = display;
    display.proxy.queue      = *display.default_queue;
    display.default_queue.display = display;
    S.register_proxy(display, *display.proxy);
    return display;
}

free_display :: (display: *S.Wl_Display) {
    array_free(display.proxies);
    array_free(display.zombies);
    array_free(display.default_queue.pending);
    free(display);
}

w32 :: (m: *u8, off: int, v: u32) { (cast(*u32)(m + off)).* = v; }

// The payload of event "us" (0xCAFE, "hi"): 4 (uint) + 4 (length 3) + 4 ("hi\0" + pad).
hi_payload :: () -> [12] u8 {
    p: [12] u8;
    w32(p.data, 0, 0xCAFE);
    w32(p.data, 4, 3);
    p[8] = #char "h"; p[9] = #char "i";
    return p;
}

u32_payload :: (v: u32) -> [4] u8 {
    p: [4] u8;
    w32(p.data, 0, v);
    return p;
}

// Appends a message for object_id with opcode and payload to the display's
// receive buffer, as a socket read would.
push_message :: (display: *S.Wl_Display, object_id: u32, opcode: u16, payload: [] u8) {
    buf  := *display.in_buf;
    size := 8 + payload.count;
    assert(buf.in_used + size <= buf.in_buf.count, "the receive buffer is full");
    at := buf.in_buf.data + buf.in_used;
    w32(at, 0, object_id);
    w32(at, 4, (cast(u32) size << 16) | opcode);
    memcpy(at + 8, payload.data, payload.count);
    buf.in_used += cast(u32) size;
}

// Appends fd to the display's incoming fd FIFO, as SCM_RIGHTS would.
push_fd :: (display: *S.Wl_Display, fd: s32) {
    buf := *display.in_buf;
    assert(buf.in_fds_count < buf.in_fds.count, "the fd FIFO is full");
    buf.in_fds[buf.in_fds_count] = fd;
    buf.in_fds_count += 1;
}

Pipe :: struct { read_end: s32; write_end: s32; }

// A pipe whose read end does not block, so write_end_closed can ask it.
make_pipe :: () -> Pipe {
    fds: [2] s32;
    rc := pipe(*fds);
    assert(rc == 0, "pipe failed, errno=%", errno());
    flags := fcntl(fds[0], F_GETFL);
    rc = fcntl(fds[0], F_SETFL, flags | O_NONBLOCK);
    assert(rc == 0, "O_NONBLOCK on the read end failed, errno=%", errno());
    return .{ read_end = fds[0], write_end = fds[1] };
}

// True when every write end of read_end's pipe is closed: a read returns EOF
// rather than EAGAIN.
write_end_closed :: (read_end: s32) -> bool {
    b: u8;
    n := read(read_end, *b, 1);
    if n == 0  return true;
    assert(n < 0 && errno() == EAGAIN, "reading the pipe returned % (errno %)", n, errno());
    return false;
}

record_error :: (message: string, data: *void, info: Log_Info) {
    if (info.common_flags & .ERROR) == 0  return;
    errors := cast(*[..] string) data;
    array_add(errors, copy_string(message));
}
