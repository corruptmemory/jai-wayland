// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "POSIX";
Wayland :: #import,dir "../modules/wayland";

main :: () {
    if !Wayland.init_wayland_session() return;
    defer Wayland.end_wayland_session();

    seats := Wayland.get_seats_info();
    keyboards := Wayland.get_keyboards_info(seats);
    // The events each keyboard got during acquisition are not used here.
    for * keyboards  Wayland.free_captured_messages(*it.burst);

    if keyboards.count == 0 {
        print("No keyboards found.\n");
        return;
    }

    // get_keyboards_info parsed the keymap as it arrived and closed its fd.
    kb := *keyboards[0];
    if kb.have_repeat_info  print("Repeat: rate=% keys/sec, delay=% ms\n\n", kb.repeat_rate, kb.repeat_delay);
    else                    print("Repeat: no repeat_info received\n\n");

    if !kb.keymap_valid {
        print("Failed to parse keymap\n");
        return;
    }
    keymap := *kb.keymap;

    // Print mappings for common keys to verify parsing
    Test_Key :: struct { evdev: u32; label: string; }
    test_keys :: Test_Key.[
        .{ 16, "Q" }, .{ 17, "W" }, .{ 18, "E" }, .{ 19, "R" },
        .{ 30, "A" }, .{ 31, "S" }, .{ 32, "D" }, .{ 33, "F" },
        .{ 34, "G" }, .{ 38, "L" }, .{ 48, "B" },
        .{ 1, "ESC" }, .{ 28, "ENTER" }, .{ 57, "SPACE" },
        .{ 2, "1" }, .{ 3, "2" }, .{ 4, "3" },
        .{ 59, "F1" }, .{ 60, "F2" }, .{ 61, "F3" }, .{ 62, "F4" },
        .{ 63, "F5" }, .{ 64, "F6" }, .{ 65, "F7" }, .{ 66, "F8" },
        .{ 67, "F9" }, .{ 68, "F10" }, .{ 87, "F11" }, .{ 88, "F12" },
        .{ 42, "LSHIFT" }, .{ 29, "LCTRL" }, .{ 56, "LALT" },
        .{ 125, "LSUPER" }, .{ 100, "RALT" },
    ];

    print("Evdev → Keysym mappings:\n");
    for test_keys {
        entry := keymap.entries[it.evdev];
        print("  evdev %  (%)\t→ ", it.evdev, it.label);
        if entry.count == 0 {
            print("(none)\n");
        } else {
            for i: 0..cast(int)entry.count-1 {
                ks := entry.keysyms[i];
                if i > 0  print(", ");
                if Wayland.keysym_is_ascii(ks) {
                    print("'");
                    print_character(cast(u8) ks);
                    print("' (0x%)", formatInt(ks, base=16));
                } else {
                    print("0x%", formatInt(ks, base=16));
                }
            }
            print("\n");
        }
    }
}
