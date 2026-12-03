// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// Shared memory helpers: wl_shm buffer allocation, and mapping the files the
// compositor sends (keymaps, dmabuf format tables).

#import "POSIX";

// Create an anonymous shared memory file descriptor.
memfd_create :: (name: *u8, flags: u32) -> s32 {
    return cast(s32) syscall(SYS_memfd_create, cast(u64) name, cast(u64) flags);
}

// Maps SIZE bytes of FD read-only and private, refusing a file shorter than
// SIZE: a received fd shorter than its message says is usually the wrong file,
// and touching a mapping past the file's last page is SIGBUS. FILE_SIZE is the
// file's size, or -1 when fstat failed. A failure is one of three: FILE_SIZE -1
// (fstat failed; errno says why), FILE_SIZE < SIZE (the file is short; errno is
// not set), or FILE_SIZE >= SIZE (mmap failed; errno says why). Never closes FD.
// SIZE must be nonzero.
mmap_fd_readonly :: (fd: s32, size: u64) -> data: *void, ok: bool, file_size: s64 {
    st: stat_t;
    if fstat(fd, *st) != 0  return null, false, -1;
    if st.st_size < cast(s64) size  return null, false, st.st_size;
    mapped := mmap(null, size, PROT_READ, MAP_PRIVATE, fd, 0);
    if mapped == MAP_FAILED  return null, false, st.st_size;
    return mapped, true, st.st_size;
}
