// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// The process's open-fd count, for asserting that a code path closes every fd
// it was handed. #load this from a test file that imports POSIX.

// Returns the number of entries in /proc/self/fd. The directory's own fd is
// counted in a baseline and a later reading alike, so a difference of zero
// between two readings is exact.
count_open_fds :: () -> int {
    d := opendir("/proc/self/fd".data);
    assert(d != null, "opendir /proc/self/fd failed, errno=%", errno());
    defer closedir(d);

    count := 0;
    while true {
        e := readdir(d);
        if e == null  break;
        if e.d_name[0] == #char "."  continue;  // "." and ".."
        count += 1;
    }
    return count;
}
