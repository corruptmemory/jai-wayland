// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// A file descriptor whose size check passes and whose read-only mapping fails,
// for the mmap-failure branches. #load this from a test file that imports POSIX.

// Returns a write-only fd on a memfd of size bytes. fstat reports the true
// size, and mmap(PROT_READ) of it fails with EACCES, deterministically: the
// memfd is reopened O_WRONLY through /proc/self/fd and the read-write fd is
// closed. The caller owns the returned fd. Asserts on any setup failure.
make_write_only_memfd :: (size: s64) -> s32 {
    fd := cast(s32) syscall(SYS_memfd_create, cast(u64) "write_only_memfd".data, 0);
    assert(fd >= 0, "memfd_create failed, errno=%", errno());
    assert(ftruncate(fd, size) == 0, "ftruncate of memfd % to % bytes failed, errno=%", fd, size, errno());

    path := temp_c_string(tprint("/proc/self/fd/%", fd));
    wronly := open(path, O_WRONLY);
    assert(wronly >= 0, "reopening memfd % write-only failed, errno=%", fd, errno());
    close(fd);
    return wronly;
}
