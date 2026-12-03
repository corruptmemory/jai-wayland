// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

#import "Basic";
#import "String";
#import "Process";
Wayland :: #import,dir "../modules/wayland";

#load "fixtures/xkb_sample_keymap.jai";

test_compact_named_keysyms :: () {
    keymap := Wayland.parse_xkb_keymap(SAMPLE_KEYMAP);

    assert(Wayland.keymap_get_keysym(*keymap, 1) == 0xff1b, "ESC should decode to XK_Escape");
    assert(Wayland.keymap_get_keysym(*keymap, 16, 0) == #char "q", "AD01 level 0 should decode to q");
    assert(Wayland.keymap_get_keysym(*keymap, 16, 1) == #char "Q", "AD01 level 1 should decode to Q");
    assert(Wayland.keymap_get_keysym(*keymap, 56) == 0xffe9, "LALT should decode to XK_Alt_L");

    print("  PASS: test_compact_named_keysyms\n");
}

test_hex_keysyms :: () {
    keymap := Wayland.parse_xkb_keymap(SAMPLE_KEYMAP);

    assert(Wayland.keymap_get_keysym(*keymap, 2, 0) == #char "1", "AE01 level 0 should decode from hex");
    assert(Wayland.keymap_get_keysym(*keymap, 2, 1) == #char "!", "AE01 level 1 should decode from hex");

    print("  PASS: test_hex_keysyms\n");
}

test_symbols_group_form :: () {
    keymap := Wayland.parse_xkb_keymap(SAMPLE_KEYMAP);

    assert(Wayland.keymap_get_keysym(*keymap, 62, 0) == 0xffc1, "FK04 level 0 should decode to XK_F4");
    assert(Wayland.keymap_get_keysym(*keymap, 62, 1) == 0xffc1, "FK04 level 1 should decode to XK_F4");

    print("  PASS: test_symbols_group_form\n");
}

test_parse_accepts_sample_keymap :: () {
    keymap, ok, failure := Wayland.parse_xkb_keymap(SAMPLE_KEYMAP);
    assert(ok, "the sample keymap was rejected: %", failure);
    assert(failure == "", "an accepted keymap carries a failure: %", failure);
    print("  PASS: test_parse_accepts_sample_keymap\n");
}

// The bytes a desynced fd delivers instead of a keymap (here, the head of a
// binary file) must be rejected with the first bytes quoted, not parsed into an
// empty keymap that decodes every key as 0.
test_parse_rejects_binary_bytes :: () {
    bytes: [32] u8;
    memcpy(bytes.data, "AB4H".data, 4);
    keymap, ok, failure := Wayland.parse_xkb_keymap(string.{ count = bytes.count, data = bytes.data });
    assert(!ok, "binary bytes parsed as a keymap");
    assert(contains(failure, "xkb_keycodes"), "the failure should name the missing section: %", failure);
    assert(contains(failure, "\"AB4H\\x00\\x00"), "the failure should quote the first bytes: %", failure);
    print("  PASS: test_parse_rejects_binary_bytes\n");
}

test_parse_rejects_missing_symbols :: () {
    keymap, ok, failure := Wayland.parse_xkb_keymap("xkb_keymap { xkb_keycodes { <AD01> = 24; }; };");
    assert(!ok, "a keymap without xkb_symbols was accepted");
    assert(contains(failure, "xkb_symbols"), "the failure should name the missing section: %", failure);
    print("  PASS: test_parse_rejects_missing_symbols\n");
}

test_parse_rejects_keymap_without_keysyms :: () {
    keymap, ok, failure := Wayland.parse_xkb_keymap("xkb_keymap { xkb_keycodes { <AD01> = 24; }; xkb_symbols { }; };");
    assert(!ok, "a keymap giving no key a keysym was accepted");
    assert(contains(failure, "no key"), "the failure should say no key has a keysym: %", failure);
    print("  PASS: test_parse_rejects_keymap_without_keysyms\n");
}

test_keymap_text_start_escapes :: () {
    raw: [3] u8 = .[#char "a", #char "b", 1];
    quoted := Wayland.keymap_text_start(string.{ count = raw.count, data = raw.data });
    assert(quoted == "ab\\x01", "a control byte should be escaped: %", quoted);

    long := Wayland.keymap_text_start("abcdefghijklmnopqrst");
    assert(long == "abcdefghijklmnop...", "text past 16 bytes should be cut with ...: %", long);
    print("  PASS: test_keymap_text_start_escapes\n");
}

main :: () {
    print("=== XKB Parser Tests ===\n\n");

    test_compact_named_keysyms();
    test_hex_keysyms();
    test_symbols_group_form();
    test_parse_accepts_sample_keymap();
    test_parse_rejects_binary_bytes();
    test_parse_rejects_missing_symbols();
    test_parse_rejects_keymap_without_keysyms();
    test_keymap_text_start_escapes();
    test_parse_accepts_real_layouts();

    print("\n=== All XKB tests passed ===\n");
}

// Keymaps xkbcommon compiles for eleven layouts parse as valid: evdev 59
// decodes to F1 on every one, and evdev 16 has a level-0 keysym on the Latin
// ones. (The parser's keysym-name table has no Cyrillic_* or Hebrew names, so
// ru's and il's letters decode to 0 while their named keys resolve.) Prints
// SKIP when xkbcli is missing, and for a layout xkbcli itself rejects.
test_parse_accepts_real_layouts :: () {
    Layout :: struct { layout: string; variant: string; latin: bool; }
    LAYOUTS :: Layout.[
        .{ "us", "",        true  },
        .{ "us", "dvorak",  true  },
        .{ "us", "colemak", true  },
        .{ "de", "",        true  },
        .{ "fr", "",        true  },
        .{ "fr", "bepo",    true  },
        .{ "gb", "",        true  },
        .{ "es", "",        true  },
        .{ "ru", "",        false },
        .{ "jp", "",        true  },
        .{ "il", "",        false },
    ];
    XK_F1 :: 0xffbe;

    for LAYOUTS {
        name := ifx it.variant then tprint("%(%)", it.layout, it.variant) else it.layout;
        args: [..] string;
        args.allocator = temp;
        array_add(*args, "xkbcli", "compile-keymap", "--layout", it.layout);
        if it.variant  array_add(*args, "--variant", it.variant);

        result, text := run_command(..args, capture_and_return_output = true);
        if result.type == .FAILED_TO_LAUNCH {
            print("  SKIP: xkbcli not found\n");
            return;
        }
        if result.type != .EXITED || result.exit_code != 0 || text.count == 0 {
            print("  SKIP: %\n", name);
            continue;
        }

        keymap, ok, failure := Wayland.parse_xkb_keymap(text);
        assert(ok, "xkbcommon's keymap for % was refused: %", name, failure);
        f1 := Wayland.keymap_get_keysym(*keymap, 59, 0);
        assert(f1 == XK_F1, "% decodes evdev 59 to 0x%, not F1", name, formatInt(f1, base = 16));
        if it.latin {
            letter := Wayland.keymap_get_keysym(*keymap, 16, 0);
            assert(letter != 0, "% decodes evdev 16 to no keysym", name);
        }
    }

    print("  PASS: test_parse_accepts_real_layouts\n");
}
