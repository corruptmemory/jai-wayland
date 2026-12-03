// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Receive timeouts for the socketpairs the suites play compositor on, so a
// test waiting for a message its fake compositor never sends fails instead of
// hanging the suite. #load this from a test file that imports Socket as Socket.

// Sets SO_RCVTIMEO on fd: a blocking read on it fails with EAGAIN after seconds,
// which wayland_receive returns as -1 with one logged error. Asserts the option
// was set.
set_receive_timeout :: (fd: s32, seconds: s64) {
    // Linux's struct timeval on 64-bit targets: tv_sec and tv_usec are both longs.
    Timeval :: struct { tv_sec: s64; tv_usec: s64; }
    tv := Timeval.{ tv_sec = seconds };
    rc := Socket.setsockopt(fd, Socket.SOL_SOCKET, Socket.SO_RCVTIMEO, *tv, size_of(Timeval));
    assert(rc == 0, "setsockopt(SO_RCVTIMEO) on fd % failed, errno=%", fd, Socket.get_last_socket_error());
}
