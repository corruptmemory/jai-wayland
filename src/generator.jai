// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Jim Powers

// ── Naming utilities for the Wayland code generator ──
//
// All returned strings are temp-allocated.

// Converts snake_case to Title_Snake_Case for Jai type names.
// "wl_surface" → "Wl_Surface", "xdg_toplevel" → "Xdg_Toplevel",
// "zwp_linux_dmabuf_v1" → "Zwp_Linux_Dmabuf_V1"
to_jai_type_name :: (name: string) -> string {
    if name.count == 0 return "";

    sb := String_Builder.{ allocator = temp };

    capitalize_next := true;
    for i: 0..name.count-1 {
        c := name[i];
        if c == #char "_" {
            append(*sb, c);
            capitalize_next = true;
        } else {
            if capitalize_next {
                append(*sb, to_upper(c));
                capitalize_next = false;
            } else {
                append(*sb, c);
            }
        }
    }
    return builder_to_string(*sb,, allocator = temp);
}

// Converts snake_case to UPPER_SNAKE_CASE.
// "wl_surface" → "WL_SURFACE"
// Names starting with a digit get a leading underscore: "90" → "_90"
to_upper_snake :: (name: string) -> string {
    if name.count == 0 return "";

    sb := String_Builder.{ allocator = temp };

    // Prefix underscore if name starts with a digit (not a valid identifier)
    if name[0] >= #char "0" && name[0] <= #char "9" {
        append(*sb, #char "_");
    }

    for i: 0..name.count-1 {
        append(*sb, to_upper(name[i]));
    }
    return builder_to_string(*sb,, allocator = temp);
}

// Builds an opcode constant name from interface and message names.
// ("wl_surface", "attach") → "WL_SURFACE_ATTACH"
opcode_name :: (interface_name: string, message_name: string) -> string {
    return tprint("%_%", to_upper_snake(interface_name), to_upper_snake(message_name));
}

// Builds a Jai enum type name from interface and enum names.
// ("wl_surface", "error") → "Wl_Surface_Error"
to_jai_enum_name :: (interface_name: string, enum_name: string) -> string {
    return tprint("%_%", to_jai_type_name(interface_name), to_jai_type_name(enum_name));
}

// Resolves an enum reference (possibly cross-interface) to a Jai type name.
// "wl_shm.format" → "Wl_Shm_Format" (cross-interface)
// "error" within "wl_display" → "Wl_Display_Error" (local)
resolve_enum_type :: (enum_ref: string, current_interface: string) -> string {
    found, left, right := split_from_left(enum_ref, #char ".");
    if found {
        return to_jai_enum_name(left, right);
    }
    return to_jai_enum_name(current_interface, enum_ref);
}

// Collapses a multi-line string into a single line by replacing newlines
// and collapsing runs of whitespace into a single space.  Used to sanitize
// XML attribute values (like entry summaries) that may span lines.
single_line :: (s: string) -> string {
    sb := String_Builder.{ allocator = temp };
    prev_was_space := false;
    for i: 0..s.count-1 {
        c := s[i];
        if c == #char "\n" || c == #char "\r" || c == #char "\t" || c == #char " " {
            if !prev_was_space {
                append(*sb, #char " ");
                prev_was_space = true;
            }
        } else {
            append(*sb, c);
            prev_was_space = false;
        }
    }
    result := builder_to_string(*sb,, allocator = temp);
    return trim(result);
}

// Jai reserved words that cannot be used as identifiers.
// Only listing ones that could plausibly appear as Wayland arg names.
JAI_RESERVED_WORDS :: string.["context", "using", "struct", "enum", "union",
    "if", "else", "for", "while", "return", "break", "continue", "defer",
    "cast", "null", "true", "false", "void", "string", "type", "it",
    "it_index", "size_of", "type_of", "type_info", "is_constant",
    "initializer", "interface", "remove", "push_context", "operator"];

// Returns name_ if the name is a Jai reserved word, otherwise returns name unchanged.
sanitize_arg_name :: (name: string) -> string {
    for JAI_RESERVED_WORDS {
        if name == it return tprint("%_", name);
    }
    return name;
}

// ── Enum generation ──

// Emits a multi-line description body as //-prefixed comment lines.
// Trims each line, skips leading/trailing empty lines, but emits "//"
// for blank lines between paragraphs.
emit_description_body :: (sb: *String_Builder, body: string) {
    remaining := body;
    lines: [..] string;
    lines.allocator = temp;

    while remaining.count > 0 {
        found, left, right := split_from_left(remaining, #char "\n");
        if found {
            array_add(*lines, trim(left));
            remaining = right;
        } else {
            array_add(*lines, trim(remaining));
            break;
        }
    }

    // Trim leading empty lines
    start := 0;
    while start < lines.count && lines[start].count == 0  start += 1;

    // Trim trailing empty lines
    end := lines.count;
    while end > start && lines[end - 1].count == 0  end -= 1;

    for i: start..end-1 {
        if lines[i].count == 0 {
            print_to_builder(sb, "//\n");
        } else {
            print_to_builder(sb, "// %\n", lines[i]);
        }
    }
}

// Generates a Jai enum definition from an Enum_Def.
// Regular enums use "enum u32", bitfield enums use "enum_flags u32".
// Values > 0xFFFF are emitted in hex for readability.
generate_enum :: (e: *Enum_Def, interface_name: string) -> string {
    sb := String_Builder.{ allocator = temp };

    // Doc comment from summary
    if e.description.summary.count > 0 {
        print_to_builder(*sb, "// %\n", single_line(e.description.summary));
    }

    // Doc comment from body
    if e.description.body.count > 0 {
        emit_description_body(*sb, e.description.body);
    }

    // Enum declaration
    type_name := to_jai_enum_name(interface_name, e.name);
    keyword := ifx e.bitfield then "enum_flags" else "enum";
    print_to_builder(*sb, "% :: % u32 {\n", type_name, keyword);

    // Entries
    for entry: e.entries {
        if entry.summary.count > 0 {
            print_to_builder(*sb, "    // %\n", single_line(entry.summary));
        }
        name := to_upper_snake(entry.name);
        if entry.value > 0xFFFF {
            print_to_builder(*sb, "    % :: 0x%;\n", name, formatInt(entry.value, base = 16));
        } else {
            print_to_builder(*sb, "    % :: %;\n", name, entry.value);
        }
    }

    print_to_builder(*sb, "}\n");
    return builder_to_string(*sb,, allocator = temp);
}

// ── Event generation ──

// Maps a protocol Arg_Type to a Jai type string.
arg_type_to_jai :: (arg: *Arg) -> string {
    if arg.arg_type == {
        case .INT;    return "s32";
        case .UINT;   return "u32";
        case .FIXED;  return "Fixed";
        case .STRING; return "string";
        case .OBJECT;
            if arg.interface_name.count > 0
                return tprint("*%", to_jai_type_name(arg.interface_name));
            return "*void";
        case .NEW_ID;
            if arg.interface_name.count > 0
                return tprint("*%", to_jai_type_name(arg.interface_name));
            return "*void";
        case .ARRAY;  return "[] u8";
        case .FD;     return "Fd";
    }
    assert(false, "unknown arg type"); return "s32";
}

// Maps a protocol Arg_Type to a Jai type string for request arg structs.
// OBJECT args are stored as u32 (just the id) to avoid pointer/null issues
// in the marshal walker.
arg_type_to_jai_request_struct :: (arg: *Arg) -> string {
    if arg.arg_type == {
        case .INT;    return "s32";
        case .UINT;   return "u32";
        case .FIXED;  return "Fixed";
        case .STRING; return "string";
        case .OBJECT; return "u32";  // store object ID directly
        case .NEW_ID; return "u32";  // should not appear (filtered out)
        case .ARRAY;  return "[] u8";
        case .FD;     return "Fd";
    }
    return "u32";
}

// Generates event kind enum + args structs + tagged union for an interface.
// Returns empty string if the interface has no events.
generate_events :: (iface: *Interface) -> string {
    if iface.events.count == 0 return "";

    sb := String_Builder.{ allocator = temp };

    type_prefix := to_jai_type_name(iface.name);

    // Emit args structs (one per event)
    for event: iface.events {
        struct_name := tprint("%_%_Args", type_prefix, to_jai_type_name(event.name));
        if event.description.summary.count > 0 {
            print_to_builder(*sb, "// %\n", single_line(event.description.summary));
        }
        print_to_builder(*sb, "% :: struct {\n", struct_name);
        for arg: event.args {
            print_to_builder(*sb, "    %: %;\n", sanitize_arg_name(arg.name), arg_type_to_jai(*arg));
        }
        print_to_builder(*sb, "}\n\n");
    }

    // Emit event kind enum
    enum_name := tprint("%_Event_Kind", type_prefix);
    print_to_builder(*sb, "% :: enum u8 {\n", enum_name);
    for event, idx: iface.events {
        if event.description.summary.count > 0 {
            print_to_builder(*sb, "    % :: %;  // %\n", to_upper_snake(event.name), idx, single_line(event.description.summary));
        } else {
            print_to_builder(*sb, "    % :: %;\n", to_upper_snake(event.name), idx);
        }
    }
    print_to_builder(*sb, "}\n\n");

    // Emit tagged union
    union_name := tprint("%_Event", type_prefix);
    print_to_builder(*sb, "% :: union kind: % {\n", union_name, enum_name);
    for event: iface.events {
        tag := to_upper_snake(event.name);
        field := event.name;
        args_type := tprint("%_%_Args", type_prefix, to_jai_type_name(event.name));
        print_to_builder(*sb, "    .% ,, %: %;\n", tag, field, args_type);
    }
    print_to_builder(*sb, "}\n");

    return builder_to_string(*sb,, allocator = temp);
}

// ── Request generation ──

// True when ARG, the INDEX-th argument of its request, is a typed new_id that
// the request's args struct carries as a u32 at its position. A typed new_id
// that leads the arguments is not in the struct: marshal_constructor writes it
// straight after the header. An untyped new_id (wl_registry.bind) never is.
new_id_in_args_struct :: (arg: *Arg, index: int) -> bool {
    return arg.arg_type == .NEW_ID && arg.interface_name.count > 0 && index > 0;
}

// Generates request arg structs for all requests of an interface.
// A new_id arg is a field only where new_id_in_args_struct says so.
// OBJECT args are stored as u32 (just the id) in the struct.
generate_request_args :: (iface: *Interface) -> string {
    sb := String_Builder.{ allocator = temp };
    type_prefix := to_jai_type_name(iface.name);

    for req: iface.requests {
        // Always generate the struct (even if empty — marshal needs it)
        struct_name := tprint("%_%_Args", type_prefix, to_jai_type_name(req.name));
        print_to_builder(*sb, "% :: struct {\n", struct_name);
        for * arg: req.args {
            if arg.arg_type == .NEW_ID && !new_id_in_args_struct(arg, it_index)  continue;
            print_to_builder(*sb, "    %: %;\n", sanitize_arg_name(arg.name), arg_type_to_jai_request_struct(arg));
        }
        print_to_builder(*sb, "}\n\n");
    }

    return builder_to_string(*sb,, allocator = temp);
}

// Generates a typed request function for a single interface request.
// A typed new_id is the caller's `new_id: u32` parameter, right after self. On
// the wire it goes where the protocol puts it: marshal_constructor writes a
// leading one straight after the header, and one later in the arguments rides
// the args struct (new_id_in_args_struct). A request with an untyped new_id
// (wl_registry.bind) gets no function ("" is returned): registry.jai has it.
generate_request :: (iface: *Interface, req: *Message, opcode: int) -> string {
    sb := String_Builder.{ allocator = temp };

    // Doc comment
    if req.description.summary.count > 0 {
        summary := single_line(req.description.summary);
        if req.is_destructor {
            print_to_builder(*sb, "// % (destructor)\n", summary);
        } else {
            print_to_builder(*sb, "// %\n", summary);
        }
    } else if req.is_destructor {
        print_to_builder(*sb, "// (destructor)\n");
    }

    if req.description.body.count > 0 {
        emit_description_body(*sb, req.description.body);
    }

    // A leading typed new_id makes a constructor (marshal_constructor); a later
    // one is carried in the args struct.
    is_constructor := false;
    carries_new_id := false;
    has_untyped_new_id := false;

    for * arg: req.args {
        if arg.arg_type == .NEW_ID {
            if arg.interface_name.count == 0     has_untyped_new_id = true;
            else if new_id_in_args_struct(arg, it_index)  carries_new_id = true;
            else                                 is_constructor = true;
        }
    }

    // Untyped new_id (wl_registry.bind) is hand-written in registry.jai
    if has_untyped_new_id  return "";

    // Function name
    func_name := tprint("%_%", iface.name, req.name);
    const_name := opcode_name(iface.name, req.name);
    type_name := to_jai_type_name(iface.name);

    // Build parameter list
    print_to_builder(*sb, "% :: (batch: *MessageBuilder, self: *%", func_name, type_name);

    // A typed new_id is the first param after self, wherever the wire puts it
    if is_constructor || carries_new_id {
        print_to_builder(*sb, ", new_id: u32");
    }

    for * arg: req.args {
        if arg.arg_type == .NEW_ID  continue;  // skip new_id arg in all cases
        print_to_builder(*sb, ", %: %", sanitize_arg_name(arg.name), arg_type_to_jai(arg));
    }

    // For untyped new_id (wl_registry.bind): add interface_name, version, new_id
    if has_untyped_new_id {
        print_to_builder(*sb, ", interface_name: string, version: u32, new_id: u32");
    }

    print_to_builder(*sb, ")");

    // No return type for constructors — caller provides new_id

    // Body
    print_to_builder(*sb, " {\n");

    // Build the args struct name and field initializers
    args_struct_name := tprint("%_%_Args", type_name, to_jai_type_name(req.name));

    if has_untyped_new_id {
        // Special case: untyped new_id (wl_registry.bind) requires special wire encoding
        // Wire format: [name: u32][interface_name: string][version: u32][new_id: u32]
        print_to_builder(*sb, "    _msg_size: u32 = HEADER_SIZE;\n");
        // Emit size computation for each regular arg
        for * arg: req.args {
            if arg.arg_type == .NEW_ID  continue;
            if arg.arg_type == .STRING {
                sname := sanitize_arg_name(arg.name);
                print_to_builder(*sb, "    if %.count > 0  _msg_size += 4 + align4(cast(u32)(%.count + 1));\n", sname, sname);
                print_to_builder(*sb, "    else  _msg_size += 4;\n");
            } else {
                print_to_builder(*sb, "    _msg_size += 4;\n");
            }
        }
        // Add space for interface_name string + version + new_id
        print_to_builder(*sb, "    _msg_size += 4 + align4(cast(u32)(interface_name.count + 1));  // interface_name string\n");
        print_to_builder(*sb, "    _msg_size += 4;  // version\n");
        print_to_builder(*sb, "    _msg_size += 4;  // new_id\n");
        print_to_builder(*sb, "    _buf: [MAX_MESSAGE_SIZE] u8;\n");
        print_to_builder(*sb, "    write_u32(_buf.data, self.id);\n");
        print_to_builder(*sb, "    _offset: u32 = HEADER_SIZE;\n");
        // Write regular args
        for * arg: req.args {
            if arg.arg_type == .NEW_ID  continue;
            sname := sanitize_arg_name(arg.name);
            if arg.arg_type == .STRING {
                print_to_builder(*sb, "    _offset += write_string(_buf.data + _offset, %);\n", sname);
            } else {
                print_to_builder(*sb, "    write_u32(_buf.data + _offset, %); _offset += 4;\n", sname);
            }
        }
        // Write untyped new_id triple: interface_name + version + new_id
        print_to_builder(*sb, "    _offset += write_string(_buf.data + _offset, interface_name);\n");
        print_to_builder(*sb, "    write_u32(_buf.data + _offset, version); _offset += 4;\n");
        print_to_builder(*sb, "    write_u32(_buf.data + _offset, new_id); _offset += 4;\n");
        print_to_builder(*sb, "    write_u32(_buf.data + 4, cast(u32)(cast(u32) _offset << 16) | cast(u32) %);\n", const_name);
        print_to_builder(*sb, "    message_queue(batch, _buf.data, _offset);\n");
    } else if is_constructor {
        // Typed constructor: use marshal_constructor with caller-provided new_id
        print_to_builder(*sb, "    args := %.{", args_struct_name);
        first := true;
        for * arg: req.args {
            if arg.arg_type == .NEW_ID  continue;
            if !first  print_to_builder(*sb, ",");
            first = false;
            sname := sanitize_arg_name(arg.name);
            if arg.arg_type == .OBJECT {
                print_to_builder(*sb, " % = %.id", sname, sname);
            } else {
                print_to_builder(*sb, " % = %", sname, sname);
            }
        }
        if !first  print_to_builder(*sb, " ");
        print_to_builder(*sb, "};\n");
        print_to_builder(*sb, "    marshal_constructor(batch, self.id, %, new_id, *args);\n", const_name);
    } else if req.is_destructor {
        // Destructor: marshal + destroy comment
        print_to_builder(*sb, "    args := %.{", args_struct_name);
        first := true;
        for * arg: req.args {
            if arg.arg_type == .NEW_ID  continue;
            if !first  print_to_builder(*sb, ",");
            first = false;
            sname := sanitize_arg_name(arg.name);
            if arg.arg_type == .OBJECT {
                print_to_builder(*sb, " % = %.id", sname, sname);
            } else {
                print_to_builder(*sb, " % = %", sname, sname);
            }
        }
        if !first  print_to_builder(*sb, " ");
        print_to_builder(*sb, "};\n");
        print_to_builder(*sb, "    marshal(batch, self.id, %, *args);\n", const_name);
        print_to_builder(*sb, "    // TODO(Phase 4): destroy_proxy(self);\n");
    } else {
        // Normal request: marshal (a carried new_id is one of the struct's fields)
        print_to_builder(*sb, "    args := %.{", args_struct_name);
        first := true;
        for * arg: req.args {
            if arg.arg_type == .NEW_ID && !new_id_in_args_struct(arg, it_index)  continue;
            if !first  print_to_builder(*sb, ",");
            first = false;
            sname := sanitize_arg_name(arg.name);
            if arg.arg_type == .NEW_ID {
                print_to_builder(*sb, " % = new_id", sname);
            } else if arg.arg_type == .OBJECT {
                print_to_builder(*sb, " % = %.id", sname, sname);
            } else {
                print_to_builder(*sb, " % = %", sname, sname);
            }
        }
        if !first  print_to_builder(*sb, " ");
        print_to_builder(*sb, "};\n");
        print_to_builder(*sb, "    marshal(batch, self.id, %, *args);\n", const_name);
    }

    print_to_builder(*sb, "}\n");

    return builder_to_string(*sb,, allocator = temp);
}

// ── Interface struct, opcodes, and descriptor generation ──

// Generates the interface struct definition with doc comments.
generate_interface_struct :: (iface: *Interface) -> string {
    sb := String_Builder.{ allocator = temp };

    type_name := to_jai_type_name(iface.name);

    // Header comment block
    print_to_builder(*sb, "//\n");
    if iface.description.summary.count > 0 {
        print_to_builder(*sb, "// % — %\n", iface.name, single_line(iface.description.summary));
    } else {
        print_to_builder(*sb, "// %\n", iface.name);
    }
    print_to_builder(*sb, "//\n");

    if iface.description.body.count > 0 {
        emit_description_body(*sb, iface.description.body);
        print_to_builder(*sb, "//\n");
    }

    print_to_builder(*sb, "% :: struct {\n", type_name);
    print_to_builder(*sb, "    id: u32;\n");
    print_to_builder(*sb, "}\n");

    return builder_to_string(*sb,, allocator = temp);
}

// Generates opcode constants for requests and events.
// Returns empty string if no requests AND no events.
generate_opcodes :: (iface: *Interface) -> string {
    if iface.requests.count == 0 && iface.events.count == 0 return "";

    sb := String_Builder.{ allocator = temp };

    if iface.requests.count > 0 {
        print_to_builder(*sb, "// Request opcodes\n");
        for req, idx: iface.requests {
            print_to_builder(*sb, "% :: %;\n", opcode_name(iface.name, req.name), idx);
        }
    }

    if iface.requests.count > 0 && iface.events.count > 0 {
        print_to_builder(*sb, "\n");
    }

    if iface.events.count > 0 {
        print_to_builder(*sb, "// Event opcodes\n");
        for ev, idx: iface.events {
            print_to_builder(*sb, "% :: %;\n", opcode_name(iface.name, ev.name), idx);
        }
    }

    return builder_to_string(*sb,, allocator = temp);
}

// Generates an interface descriptor constant.
generate_interface_descriptor :: (iface: *Interface) -> string {
    sb := String_Builder.{ allocator = temp };

    descriptor_name := tprint("%_INTERFACE", to_upper_snake(iface.name));
    print_to_builder(*sb, "% :: Interface_Descriptor.{\n", descriptor_name);
    print_to_builder(*sb, "    name = \"%\",\n", iface.name);
    print_to_builder(*sb, "    version = %,\n", iface.version);
    print_to_builder(*sb, "    request_count = %,\n", iface.requests.count);
    print_to_builder(*sb, "    event_count = %,\n", iface.events.count);
    print_to_builder(*sb, "};\n");

    return builder_to_string(*sb,, allocator = temp);
}

// ── Full interface file assembly ──

// Assembles a complete per-interface .jai file by calling all component generators.
// ── Generated-file header (license + provenance) ──

// Emit `text` as a `//` comment block, one line per source line, trimming each
// line so the source XML's indentation doesn't leak into the output.
emit_comment_block :: (sb: *String_Builder, text: string) {
    body := trim(text);
    while body.count > 0 {
        line: string;
        idx := find_index_from_left(body, #char "\n");
        if idx < 0 {
            line = body;
            body.count = 0;
        } else {
            line.data  = body.data;
            line.count = idx;
            advance(*body, idx + 1);
        }
        t := trim(line);
        if t.count == 0  print_to_builder(sb, "//\n");
        else             print_to_builder(sb, "// %\n", t);
    }
}

// Standard header for every generated file: an SPDX tag, a do-not-edit notice,
// and — for files derived from a specific protocol — that protocol's upstream
// copyright/permission notice (the wayland-protocols XML licenses require the
// notice be preserved in copies). `copyright` is the protocol's <copyright> text;
// it is empty for the aggregate files (types.jai / module.jai / type_registry.jai).
emit_generated_header :: (sb: *String_Builder, copyright := "") {
    print_to_builder(sb, "// SPDX-License-Identifier: MIT\n");
    print_to_builder(sb, "//\n");
    print_to_builder(sb, "// Auto-generated by the jai-wayland protocol generator. DO NOT EDIT.\n");
    print_to_builder(sb, "// Regenerate with `./build.sh - generate`; edit src/generator.jai instead.\n");
    co := trim(copyright);
    if co.count > 0 {
        print_to_builder(sb, "//\n");
        print_to_builder(sb, "// Derived from the upstream Wayland protocol definition, whose copyright\n");
        print_to_builder(sb, "// and permission notice are reproduced here:\n");
        print_to_builder(sb, "//\n");
        emit_comment_block(sb, co);
    }
    print_to_builder(sb, "\n");
}

generate_interface_file :: (iface: *Interface, copyright := "") -> string {
    sb := String_Builder.{ allocator = temp };

    // 1. License + provenance header
    emit_generated_header(*sb, copyright);

    // 2. Interface struct
    section := generate_interface_struct(iface);
    if section.count > 0 {
        print_to_builder(*sb, "\n%", section);
    }

    // 3. Opcode constants
    section = generate_opcodes(iface);
    if section.count > 0 {
        print_to_builder(*sb, "\n%", section);
    }

    // 4. Enums
    for * e: iface.enums {
        section = generate_enum(e, iface.name);
        if section.count > 0 {
            print_to_builder(*sb, "\n%", section);
        }
    }

    // 5. Event tagged union
    section = generate_events(iface);
    if section.count > 0 {
        print_to_builder(*sb, "\n%", section);
    }

    // 6. Request arg structs
    section = generate_request_args(iface);
    if section.count > 0 {
        print_to_builder(*sb, "\n%", section);
    }

    // 7. Request functions
    for req, idx: iface.requests {
        section = generate_request(iface, *req, idx);
        if section.count > 0 {
            print_to_builder(*sb, "\n%", section);
        }
    }

    // 8. Interface descriptor
    section = generate_interface_descriptor(iface);
    if section.count > 0 {
        print_to_builder(*sb, "\n%", section);
    }

    return builder_to_string(*sb,, allocator = temp);
}

// ── Type registry generation ──

generate_type_registry :: (protocols: [] Protocol) -> string {
    sb := String_Builder.{ allocator = temp };

    emit_generated_header(*sb);
    print_to_builder(*sb, "find_type_metadata :: (ti: *Type_Info) -> TypeMetadata, bool {\n");

    first := true;
    for * proto: protocols {
        for * iface: proto.interfaces {
            type_name := to_jai_type_name(iface.name);
            if first {
                print_to_builder(*sb, "    if ti == type_info(%) ", type_name);
                first = false;
            } else {
                print_to_builder(*sb, "    else if ti == type_info(%) ", type_name);
            }
            print_to_builder(*sb, " return .{ ti = ti, version = %, interface_name = \"%\" }, true;\n",
                iface.version, iface.name);
        }
    }

    print_to_builder(*sb, "    return .{}, false;\n");
    print_to_builder(*sb, "}\n");

    return builder_to_string(*sb,, allocator = temp);
}

// ── Shared types file generation ──

// Returns the content of types.jai — shared type definitions used by all
// generated interface files.
generate_types_file :: () -> string {
    content :: #string DONE
// SPDX-License-Identifier: MIT
//
// Auto-generated by the jai-wayland protocol generator. DO NOT EDIT.
// Regenerate with `./build.sh - generate`; edit src/generator.jai instead.

// Interface metadata for runtime dispatch
Interface_Descriptor :: struct {
    name: string;
    version: u32;
    request_count: u32;
    event_count: u32;
}

// Wire protocol argument types
Wire_Arg_Type :: enum u8 {
    INT;
    UINT;
    FIXED;
    STRING;
    OBJECT;
    NEW_ID;
    ARRAY;
    FD;
}

// Fixed-point 24.8 type used by the Wayland wire protocol
Fixed :: struct {
    raw: s32;
}

fixed_from_float :: (v: float64) -> Fixed {
    return .{ raw = cast(s32)(v * 256.0) };
}

fixed_to_float :: (f: Fixed) -> float64 {
    return cast(float64) f.raw / 256.0;
}

// File descriptor passed via SCM_RIGHTS ancillary data, not in message body.
// #type,distinct ensures the compile-time marshal walker can distinguish Fd from s32.
Fd :: #type,distinct s32;

// Wire message header size in bytes.
HEADER_SIZE :: 8;

// Maximum message size (from libwayland compatibility).
MAX_MESSAGE_SIZE :: 4096;

// Maximum fds per sendmsg call.
MAX_FDS_OUT :: 28;

// Base struct for interface type restriction.
// Any struct with an id: u32 field satisfies $T/interface Versionable.
Versionable :: struct {
    id: u32;
}

// Type metadata for runtime type -> interface mapping.
TypeMetadata :: struct {
    ti: *Type_Info;
    version: u32;
    interface_name: string;
}
DONE;
    return content;
}

// ── Protocol directory and module root generation ──

// Generates a protocol-level loader file that #load's each interface file.
// e.g., wayland/wayland.jai loads wl_display.jai, wl_registry.jai, etc.
generate_protocol_loader :: (proto: *Protocol) -> string {
    sb := String_Builder.{ allocator = temp };

    emit_generated_header(*sb, proto.copyright);
    print_to_builder(*sb, "// Protocol: % (% interfaces)\n", proto.name, proto.interfaces.count);

    for iface: proto.interfaces {
        // Avoid self-referencing #load: if interface name == protocol name,
        // the interface file uses an _interface suffix.
        file_base := ifx iface.name == proto.name then tprint("%_interface", iface.name) else iface.name;
        print_to_builder(*sb, "\n#load \"%.jai\";\n", file_base);
    }

    return builder_to_string(*sb,, allocator = temp);
}

// Generates the top-level module.jai that #load's types.jai, wire infrastructure,
// and each protocol loader.
generate_module_root :: (protocol_names: [] string) -> string {
    sb := String_Builder.{ allocator = temp };

    emit_generated_header(*sb);
    print_to_builder(*sb, "\n#load \"types.jai\";\n");
    print_to_builder(*sb, "#load \"wire.jai\";\n");
    print_to_builder(*sb, "#load \"connection.jai\";\n");
    print_to_builder(*sb, "#load \"marshal.jai\";\n");
    print_to_builder(*sb, "#load \"unmarshal.jai\";\n");
    print_to_builder(*sb, "#load \"shm.jai\";\n");
    print_to_builder(*sb, "#load \"registry.jai\";\n");
    print_to_builder(*sb, "#load \"session.jai\";\n");
    print_to_builder(*sb, "#load \"output.jai\";\n");
    print_to_builder(*sb, "#load \"input.jai\";\n");
    print_to_builder(*sb, "#load \"xkb.jai\";\n");
    print_to_builder(*sb, "#load \"dmabuf.jai\";\n");
    print_to_builder(*sb, "#load \"type_registry.jai\";\n");

    for name: protocol_names {
        print_to_builder(*sb, "\n#load \"%/%.jai\";\n", name, name);
    }

    return builder_to_string(*sb,, allocator = temp);
}
