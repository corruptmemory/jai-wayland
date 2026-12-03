// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// linux-dmabuf-v1 discovery helper — parallel to output.jai / input.jai.
//
// Binds zwp_linux_dmabuf_v1 from the registry and collects the
// (format, modifier) pairs the compositor advertises via .modifier events
// (protocol version 3+) or .format events (legacy v1). For protocol v4+,
// exposes explicit helpers for zwp_linux_dmabuf_feedback_v1 snapshots.

#import "Basic";
#import "POSIX";

Format_Modifier :: struct {
    format: u32;     // DRM fourcc
    modifier: u64;   // DRM modifier (MOD_LINEAR, MOD_INVALID, or driver-specific)
}

Dmabuf_Feedback_Tranche :: struct {
    target_device: [..] u8;          // opaque dev_t byte array from the compositor
    formats:       [..] Format_Modifier;
    flags:         u32;
}

Dmabuf_Feedback_Info :: struct {
    feedback:     Zwp_Linux_Dmabuf_Feedback_V1;
    main_device:  [..] u8;           // opaque dev_t byte array from the compositor
    format_table: [..] Format_Modifier;
    tranches:     [..] Dmabuf_Feedback_Tranche;
    complete:     bool;
}

Dmabuf_Info :: struct {
    dmabuf: Zwp_Linux_Dmabuf_V1;
    supported: [..] Format_Modifier;
    feedback_supported: bool;
}

// DRM modifier sentinels (from drm_fourcc.h).
DRM_FORMAT_MOD_LINEAR  : u64 : 0;
DRM_FORMAT_MOD_INVALID : u64 : 0x00ffffffffffffff;

// Assemble a 64-bit DRM modifier from the two u32 halves the protocol sends.
// Precedence trap: in Jai `cast` binds looser than `<<`, so the unparenthesized
// `cast(u64) hi << 32` shifts the u32 by 32 FIRST (yielding 0) and drops the
// high word -- NVIDIA's 0x0300000000e08014 came back as 0x0000000000e08014.
// Keep the parens around each cast.
make_drm_modifier :: inline (hi: u32, lo: u32) -> u64 {
    return ((cast(u64) hi) << 32) | cast(u64) lo;
}

// Discover zwp_linux_dmabuf_v1 and enumerate its advertised (format, modifier)
// pairs. Returns (info, true) if the compositor supports the protocol; (zero, false)
// if the global isn't advertised. Uses the context session (must be initialized).
//
// Wire sequence: bind the global, send a sync, then consume events up to the
// sync — the compositor sends all format/modifier events synchronously right
// after binding.
get_dmabuf_info :: () -> Dmabuf_Info, bool {
    info: Dmabuf_Info;

    global, found := get_global("zwp_linux_dmabuf_v1");
    if !found  return info, false;

    info.dmabuf = Zwp_Linux_Dmabuf_V1.{ id = allocate_id() };

    display := Wl_Display.{ id = 1 };
    batch: MessageBuilder;
    wl_registry_bind(*batch, registry(), *info.dmabuf);
    sync_id := allocate_id();
    wl_display_sync(*batch, *display, sync_id);
    wayland_send(*batch);

    for session() {
        if it.object_id == sync_id  break;
        if it.object_id == info.dmabuf.id {
            event: Zwp_Linux_Dmabuf_V1_Event;
            unmarshal_event(*event, it.opcode, it.payload, recv);
            if event.kind == {
              case .MODIFIER;
                // v3+: explicit modifier info. modifier_hi/lo are the two
                // halves of the 64-bit DRM modifier, transmitted big-endian
                // in spirit (hi first, then lo) but stored little-endian
                // per wl wire byte ordering.
                fm := array_add(*info.supported);
                fm.format = event.modifier.format;
                fm.modifier = make_drm_modifier(event.modifier.modifier_hi, event.modifier.modifier_lo);
              case .FORMAT;
                // Legacy v1 signal — format only, modifier implicit.
                // Record as INVALID so pick_format() can distinguish it
                // from an explicit-LINEAR advertisement.
                fm := array_add(*info.supported);
                fm.format = event.format.format;
                fm.modifier = DRM_FORMAT_MOD_INVALID;
            }
        } else {
            route_foreign(*it);
        }
    }

    info.feedback_supported = global.version >= 4;

    return info, true;
}

get_default_dmabuf_feedback :: (dmabuf: *Zwp_Linux_Dmabuf_V1) -> Dmabuf_Feedback_Info, bool {
    global, found := get_global("zwp_linux_dmabuf_v1");
    if !found || global.version < 4  return .{}, false;

    feedback := Zwp_Linux_Dmabuf_Feedback_V1.{ id = allocate_id() };

    display := Wl_Display.{ id = 1 };
    batch: MessageBuilder;
    zwp_linux_dmabuf_v1_get_default_feedback(*batch, dmabuf, feedback.id);
    sync_id := allocate_id();
    wl_display_sync(*batch, *display, sync_id);
    wayland_send(*batch);

    info, ok := collect_dmabuf_feedback(feedback, sync_id);

    destroy_batch: MessageBuilder;
    zwp_linux_dmabuf_feedback_v1_destroy(*destroy_batch, *feedback);
    wayland_send(*destroy_batch);
    note_zombie(feedback.id, .DMABUF_FEEDBACK);

    return info, ok;
}

get_surface_dmabuf_feedback :: (dmabuf: *Zwp_Linux_Dmabuf_V1, surface: *Wl_Surface) -> Dmabuf_Feedback_Info, bool {
    global, found := get_global("zwp_linux_dmabuf_v1");
    if !found || global.version < 4  return .{}, false;

    feedback := Zwp_Linux_Dmabuf_Feedback_V1.{ id = allocate_id() };

    display := Wl_Display.{ id = 1 };
    batch: MessageBuilder;
    zwp_linux_dmabuf_v1_get_surface_feedback(*batch, dmabuf, feedback.id, surface);
    sync_id := allocate_id();
    wl_display_sync(*batch, *display, sync_id);
    wayland_send(*batch);

    info, ok := collect_dmabuf_feedback(feedback, sync_id);

    destroy_batch: MessageBuilder;
    zwp_linux_dmabuf_feedback_v1_destroy(*destroy_batch, *feedback);
    wayland_send(*destroy_batch);
    note_zombie(feedback.id, .DMABUF_FEEDBACK);

    return info, ok;
}

collect_dmabuf_feedback :: (feedback: Zwp_Linux_Dmabuf_Feedback_V1, sync_id: u32) -> Dmabuf_Feedback_Info, bool {
    info: Dmabuf_Feedback_Info;
    info.feedback = feedback;

    current: Dmabuf_Feedback_Tranche;

    for session() {
        if it.object_id == sync_id  break;

        if it.object_id == feedback.id {
            event: Zwp_Linux_Dmabuf_Feedback_V1_Event;
            unmarshal_event(*event, it.opcode, it.payload, recv);

            if event.kind == {
              case .FORMAT_TABLE;
                append_feedback_format_table(*info.format_table, event.format_table.fd, event.format_table.size);

              case .MAIN_DEVICE;
                copy_bytes(*info.main_device, event.main_device.device);

              case .TRANCHE_TARGET_DEVICE;
                current = .{};
                copy_bytes(*current.target_device, event.tranche_target_device.device);

              case .TRANCHE_FORMATS;
                append_feedback_indices(*current.formats, info.format_table, event.tranche_formats.indices);

              case .TRANCHE_FLAGS;
                current.flags = event.tranche_flags.flags;

              case .TRANCHE_DONE;
                array_add(*info.tranches, current);
                current = .{};

              case .DONE;
                info.complete = true;
            }
        } else {
            // Not ours: an interleaved wl_keyboard.keymap would otherwise leave
            // its fd ahead of FORMAT_TABLE's in the fd FIFO.
            route_foreign(*it);
        }
    }

    return info, info.complete;
}

// Maps the size-byte format table a dmabuf feedback sent in fd and appends its
// (format, modifier) entries to out. Closes fd. A table that cannot be read is
// logged as an error and adds nothing.
append_feedback_format_table :: (out: *[..] Format_Modifier, fd: Fd, size: u32) {
    defer close(cast(s32) fd);
    if size == 0  return;

    data, mapped, file_size := mmap_fd_readonly(cast(s32) fd, size);
    if !mapped {
        err := errno();
        if file_size < 0
            log_error("Wayland dmabuf format table: fstat of fd % failed (errno=%); table ignored", fd, err);
        else if file_size < size
            log_error("Wayland dmabuf format table: fd % holds % bytes, fewer than the advertised %; table ignored", fd, file_size, size);
        else
            log_error("Wayland dmabuf format table: mmap of % bytes from fd % failed (errno=%); table ignored", size, fd, err);
        return;
    }
    defer munmap(data, cast(u64) size);

    bytes := cast(*u8) data;
    entry_count := size / 16;
    if entry_count == 0  return;

    for 0..entry_count - 1 {
        entry := bytes + it * 16;
        format := read_u32(entry);
        modifier_lo := read_u32(entry + 8);
        modifier_hi := read_u32(entry + 12);
        array_add(out, .{
            format = format,
            modifier = make_drm_modifier(modifier_hi, modifier_lo),
        });
    }
}

append_feedback_indices :: (out: *[..] Format_Modifier, table: [] Format_Modifier, indices: [] u8) {
    if indices.count < 2  return;

    count := indices.count / 2;
    for 0..count - 1 {
        base := it * 2;
        index := cast(u32) indices[base] | ((cast(u32) indices[base + 1]) << 8);
        if index < table.count  array_add(out, table[index]);
    }
}

copy_bytes :: (dst: *[..] u8, src: [] u8) {
    dst.count = 0;
    for src  array_add(dst, it);
}

// The DRM major:minor that a compositor-sent dev_t names. main_device and each
// tranche's target_device carry the raw bytes of the compositor's dev_t, which on
// Linux is a native-endian u64 in glibc's makedev() layout: minor in bits 0-7 and
// 20-43, major in bits 8-19 and 44-63. ok is false unless the array is exactly
// eight bytes, so a caller treats the device as unknown rather than guessing.
dev_major_minor :: (dev: [] u8) -> major: u32, minor: u32, ok: bool {
    if dev.count != size_of(u64)  return 0, 0, false;
    d: u64;
    memcpy(*d, dev.data, size_of(u64));
    major := ((d & 0x00000000000fff00) >> 8) | ((d & 0xfffff00000000000) >> 32);
    minor :=  (d & 0x00000000000000ff)       | ((d & 0x00000ffffff00000) >> 12);
    return cast(u32) major, cast(u32) minor, true;
}

// Pick the first matching format in compositor tranche order. This does not
// apply renderer-specific capability checks; callers that own GBM/Vulkan state
// should filter tranche entries before committing to the result.
pick_format_from_feedback :: (feedback: Dmabuf_Feedback_Info, preferred_fourcc: u32) -> format: u32, modifier: u64, found: bool {
    if !feedback.complete  return 0, 0, false;

    for tranche: feedback.tranches {
        for fm: tranche.formats {
            if fm.format == preferred_fourcc  return fm.format, fm.modifier, true;
        }
    }

    return 0, 0, false;
}

// Pick a (format, modifier) pair from the compositor's advertised set that
// matches the requested fourcc. Preference order:
//   1. LINEAR modifier for the preferred format (CPU-mappable, simplest)
//   2. INVALID modifier for the preferred format (driver-default tiling)
//   3. any modifier for the preferred format
//
// Returns (format, modifier, true) on success; (0, 0, false) if the
// compositor doesn't advertise the requested format at all.
pick_format :: (info: Dmabuf_Info, preferred_fourcc: u32) -> format: u32, modifier: u64, found: bool {
    // Pass 1: LINEAR
    for info.supported {
        if it.format == preferred_fourcc && it.modifier == DRM_FORMAT_MOD_LINEAR
            return it.format, it.modifier, true;
    }
    // Pass 2: INVALID (driver-implicit)
    for info.supported {
        if it.format == preferred_fourcc && it.modifier == DRM_FORMAT_MOD_INVALID
            return it.format, it.modifier, true;
    }
    // Pass 3: anything matching the format
    for info.supported {
        if it.format == preferred_fourcc
            return it.format, it.modifier, true;
    }
    return 0, 0, false;
}
