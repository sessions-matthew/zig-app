//! Native Skia Vector Mermaid Diagram Parser & Two-Phase Renderer (`src/ui/mermaid.zig`).
//!
//! Supported diagram types:
//!   - **Flowcharts & Directed Graphs** (`flowchart TD`/`TB`/`BT`/`LR`/`RL`, `graph TD`/`LR`/...)
//!   - **State Diagrams** (`stateDiagram`, `stateDiagram-v2`)
//!   - **Sequence Diagrams** (`sequenceDiagram` with `participant`, `actor`, `loop`/`alt`/`opt`/`par`, `Note`, and self-messages)
//!
//! Enforces strict two-phase (`Pass.input` == `Pass.paint`) layout determinism, uses `uic.arena`
//! for per-frame parsed ASTs, and falls back gracefully to `renderCodeBlock` when a diagram
//! cannot be parsed or uses an unsupported Mermaid dialect.

const std = @import("std");
const skia = @import("skia");
const root = @import("root.zig");
const c = skia.c;
const Color = skia.Color;
const Rect = skia.Rect;
const Font = skia.Font;
const PathBuilder = skia.PathBuilder;
const Context = root.Context;

pub const MaxNodes: usize = 48;
pub const MaxEdges: usize = 96;
pub const MaxSubgraphs: usize = 12;
pub const MaxParticipants: usize = 16;
pub const MaxSeqEvents: usize = 64;
pub const MaxSeqFrames: usize = 16;

pub const DiagramKind = enum {
    flowchart,
    state_diagram,
    sequence,

    pub fn badge(self: DiagramKind) []const u8 {
        return switch (self) {
            .flowchart => "FLOWCHART",
            .state_diagram => "STATE",
            .sequence => "SEQUENCE",
        };
    }
};

pub const FlowDirection = enum {
    td,
    bt,
    lr,
    rl,
};

pub const NodeShape = enum {
    rect,
    round_rect,
    stadium,
    diamond,
    circle,
    start_end,
};

pub const EdgeStyle = enum {
    solid_arrow,
    solid_line,
    dashed_arrow,
    thick_arrow,
};

pub const FlowNode = struct {
    id: []const u8,
    label: []const u8,
    shape: NodeShape = .round_rect,
    subgraph_idx: ?usize = null,
    rank: u16 = 0,
    order_in_rank: u16 = 0,
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,
};

pub const FlowEdge = struct {
    from_idx: usize,
    to_idx: usize,
    label: []const u8 = "",
    style: EdgeStyle = .solid_arrow,
};

pub const FlowSubgraph = struct {
    id: []const u8,
    title: []const u8,
    rect: c.sk_rect_t = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    has_nodes: bool = false,
};

pub const FlowDiagram = struct {
    kind: DiagramKind,
    dir: FlowDirection = .td,
    nodes: []FlowNode,
    edges: []const FlowEdge,
    subgraphs: []FlowSubgraph,
};

pub const SeqParticipant = struct {
    id: []const u8,
    label: []const u8,
    is_actor: bool = false,
    center_x: f32 = 0.0,
    box_w: f32 = 96.0,
};

pub const SeqArrowKind = enum {
    solid_filled,
    dashed_filled,
    solid_open,
    dashed_open,
    solid_cross,
    dashed_cross,

    pub fn isDashed(self: SeqArrowKind) bool {
        return switch (self) {
            .dashed_filled, .dashed_open, .dashed_cross => true,
            else => false,
        };
    }
};

pub const SeqNotePlacement = enum {
    over,
    left_of,
    right_of,
};

pub const SeqEvent = union(enum) {
    message: struct {
        from_idx: usize,
        to_idx: usize,
        arrow: SeqArrowKind,
        text: []const u8,
        y: f32 = 0.0,
        h: f32 = 44.0,
        lines: []const []const u8 = &.{},
    },
    note: struct {
        placement: SeqNotePlacement,
        p1_idx: usize,
        p2_idx: usize,
        text: []const u8,
        y: f32 = 0.0,
        h: f32 = 34.0,
        lines: []const []const u8 = &.{},
    },
};

pub const SeqFrameDivider = struct {
    event_idx: usize,
    label: []const u8,
    y: f32 = 0.0,
};

pub const SeqFrame = struct {
    kind: []const u8,
    label: []const u8,
    depth: u8 = 0,
    start_event_idx: usize = 0,
    end_event_idx: usize = 0,
    min_p_idx: usize = 0,
    max_p_idx: usize = 0,
    top_y: f32 = 0.0,
    bottom_y: f32 = 0.0,
    dividers: []SeqFrameDivider = &.{},
};

pub const SequenceDiagram = struct {
    participants: []SeqParticipant,
    events: []SeqEvent,
    frames: []SeqFrame,
};

pub const ParsedMermaid = union(enum) {
    flow: FlowDiagram,
    sequence: SequenceDiagram,

    pub fn diagramKind(self: ParsedMermaid) DiagramKind {
        return switch (self) {
            .flow => |f| f.kind,
            .sequence => .sequence,
        };
    }
};

pub const MermaidRenderResult = struct {
    rendered: bool = false,
    copied_code: bool = false,
};

// ============================================================================
// Mermaid Parser
// ============================================================================

fn stripMermaidComment(line: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (std.mem.startsWith(u8, trimmed, "%%")) return "";
    if (std.mem.indexOf(u8, trimmed, "%%")) |idx| {
        return std.mem.trimEnd(u8, trimmed[0..idx], " \t");
    }
    return trimmed;
}

fn unquoteLabel(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\''))) {
        return t[1 .. t.len - 1];
    }
    return t;
}

fn cleanDisplayText(arena: std.mem.Allocator, raw: []const u8) []const u8 {
    const unq = unquoteLabel(raw);
    if (std.mem.indexOf(u8, unq, "<br") == null and std.mem.indexOf(u8, unq, "\\n") == null) {
        return unq;
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < unq.len) {
        if (i + 3 < unq.len and std.ascii.startsWithIgnoreCase(unq[i..], "<br")) {
            if (std.mem.indexOfScalarPos(u8, unq, i + 3, '>')) |gt| {
                if (gt - i <= 5) {
                    out.appendSlice(arena, " / ") catch return unq;
                    i = gt + 1;
                    continue;
                }
            }
        }
        if (i + 1 < unq.len and unq[i] == '\\' and unq[i + 1] == 'n') {
            out.appendSlice(arena, " / ") catch return unq;
            i += 2;
            continue;
        }
        out.append(arena, unq[i]) catch return unq;
        i += 1;
    }
    return out.items;
}

pub fn parseMermaid(arena: std.mem.Allocator, lines: []const []const u8) ?ParsedMermaid {
    var first_idx: ?usize = null;
    for (lines, 0..) |raw, idx| {
        const clean = stripMermaidComment(raw);
        if (clean.len > 0) {
            first_idx = idx;
            break;
        }
    }
    const header_idx = first_idx orelse return null;
    const header = stripMermaidComment(lines[header_idx]);

    if (std.ascii.startsWithIgnoreCase(header, "sequenceDiagram")) {
        return parseSequenceDiagram(arena, lines[header_idx + 1 ..]);
    }
    if (std.ascii.startsWithIgnoreCase(header, "stateDiagram")) {
        return parseFlowOrStateDiagram(arena, .state_diagram, .td, lines[header_idx + 1 ..]);
    }
    if (std.ascii.startsWithIgnoreCase(header, "flowchart") or std.ascii.startsWithIgnoreCase(header, "graph")) {
        var dir: FlowDirection = .td;
        var it = std.mem.tokenizeAny(u8, header, " \t;");
        _ = it.next();
        if (it.next()) |dir_tok| {
            if (std.ascii.eqlIgnoreCase(dir_tok, "LR")) dir = .lr else if (std.ascii.eqlIgnoreCase(dir_tok, "RL")) dir = .rl else if (std.ascii.eqlIgnoreCase(dir_tok, "BT")) dir = .bt else dir = .td;
        }
        return parseFlowOrStateDiagram(arena, .flowchart, dir, lines[header_idx + 1 ..]);
    }
    return null;
}

// ----------------------------------------------------------------------------
// Sequence Diagram Parser
// ----------------------------------------------------------------------------

fn findOrAddParticipant(
    arena: std.mem.Allocator,
    list: *std.ArrayListUnmanaged(SeqParticipant),
    raw_id: []const u8,
    opt_label: ?[]const u8,
    is_actor: bool,
) usize {
    const id = std.mem.trim(u8, raw_id, " \t");
    for (list.items, 0..) |*p, idx| {
        if (std.mem.eql(u8, p.id, id)) {
            if (opt_label) |lbl| p.label = lbl;
            if (is_actor) p.is_actor = true;
            return idx;
        }
    }
    if (list.items.len >= MaxParticipants) return list.items.len - 1;
    list.append(arena, .{
        .id = id,
        .label = opt_label orelse id,
        .is_actor = is_actor,
    }) catch return 0;
    return list.items.len - 1;
}

const MatchedSeqArrow = struct {
    pos: usize,
    len: usize,
    kind: SeqArrowKind,
};

fn findSequenceArrow(line: []const u8) ?MatchedSeqArrow {
    const patterns = [_]struct { pat: []const u8, kind: SeqArrowKind }{
        .{ .pat = "-->>", .kind = .dashed_filled },
        .{ .pat = "->>", .kind = .solid_filled },
        .{ .pat = "--x", .kind = .dashed_cross },
        .{ .pat = "-x", .kind = .solid_cross },
        .{ .pat = "-->", .kind = .dashed_open },
        .{ .pat = "->", .kind = .solid_open },
    };
    const colon_limit = std.mem.indexOfScalar(u8, line, ':') orelse line.len;
    const prefix = line[0..colon_limit];
    for (patterns) |entry| {
        if (std.mem.indexOf(u8, prefix, entry.pat)) |pos| {
            var len = entry.pat.len;
            // Consume optional activation suffix `+` or `-` right after arrow
            if (pos + len < prefix.len and (prefix[pos + len] == '+' or prefix[pos + len] == '-')) {
                len += 1;
            }
            return .{ .pos = pos, .len = len, .kind = entry.kind };
        }
    }
    return null;
}

fn parseSequenceDiagram(arena: std.mem.Allocator, lines: []const []const u8) ?ParsedMermaid {
    var participants: std.ArrayListUnmanaged(SeqParticipant) = .empty;
    var events: std.ArrayListUnmanaged(SeqEvent) = .empty;
    var frames: std.ArrayListUnmanaged(SeqFrame) = .empty;
    var open_frame_stack: [MaxSeqFrames]usize = undefined;
    var open_frame_dividers: [MaxSeqFrames]std.ArrayListUnmanaged(SeqFrameDivider) = @splat(.empty);
    var open_depth: usize = 0;

    for (lines) |raw_line| {
        const line = stripMermaidComment(raw_line);
        if (line.len == 0) continue;

        if (std.ascii.startsWithIgnoreCase(line, "autonumber") or
            std.ascii.startsWithIgnoreCase(line, "activate ") or
            std.ascii.startsWithIgnoreCase(line, "deactivate ") or
            std.ascii.startsWithIgnoreCase(line, "title ") or
            std.ascii.startsWithIgnoreCase(line, "box ") or
            std.ascii.eqlIgnoreCase(line, "box"))
        {
            continue;
        }

        // Participant / Actor declaration
        if (std.ascii.startsWithIgnoreCase(line, "participant ") or std.ascii.startsWithIgnoreCase(line, "actor ")) {
            const is_actor = std.ascii.startsWithIgnoreCase(line, "actor ");
            const rest = std.mem.trim(u8, line[if (is_actor) 6 else 12..], " \t");
            if (rest.len == 0) continue;
            if (root.indexOfIgnoreCasePos(rest, 0, " as ")) |as_pos| {
                const pid = std.mem.trim(u8, rest[0..as_pos], " \t");
                const plabel = cleanDisplayText(arena, rest[as_pos + 4 ..]);
                _ = findOrAddParticipant(arena, &participants, pid, plabel, is_actor);
            } else {
                _ = findOrAddParticipant(arena, &participants, rest, null, is_actor);
            }
            continue;
        }

        // Control frames: loop / alt / opt / par / critical / break
        const frame_prefixes = [_][]const u8{ "loop ", "alt ", "opt ", "par ", "critical ", "break " };
        var matched_frame_kind: ?[]const u8 = null;
        for (frame_prefixes) |fp| {
            if (std.ascii.startsWithIgnoreCase(line, fp)) {
                matched_frame_kind = fp[0 .. fp.len - 1];
                break;
            }
        }
        if (matched_frame_kind) |fk| {
            if (frames.items.len < MaxSeqFrames and open_depth < MaxSeqFrames) {
                const flabel = std.mem.trim(u8, line[fk.len..], " \t");
                const f_idx = frames.items.len;
                frames.append(arena, .{
                    .kind = fk,
                    .label = flabel,
                    .depth = @intCast(open_depth),
                    .start_event_idx = events.items.len,
                    .end_event_idx = events.items.len,
                }) catch {};
                open_frame_dividers[open_depth] = .empty;
                open_frame_stack[open_depth] = f_idx;
                open_depth += 1;
            }
            continue;
        }

        if (std.ascii.startsWithIgnoreCase(line, "else") or std.ascii.startsWithIgnoreCase(line, "and ")) {
            if (open_depth > 0) {
                const is_and = std.ascii.startsWithIgnoreCase(line, "and ");
                const div_lbl = std.mem.trim(u8, line[if (is_and) 3 else 4..], " \t");
                open_frame_dividers[open_depth - 1].append(arena, .{
                    .event_idx = events.items.len,
                    .label = div_lbl,
                }) catch {};
            }
            continue;
        }

        if (std.ascii.eqlIgnoreCase(line, "end")) {
            if (open_depth > 0) {
                open_depth -= 1;
                const f_idx = open_frame_stack[open_depth];
                frames.items[f_idx].end_event_idx = events.items.len;
                frames.items[f_idx].dividers = open_frame_dividers[open_depth].items;
            }
            continue;
        }

        // Note over / left of / right of
        if (std.ascii.startsWithIgnoreCase(line, "note ")) {
            if (events.items.len >= MaxSeqEvents) continue;
            const after_note = std.mem.trim(u8, line[5..], " \t");
            const colon_idx = std.mem.indexOfScalar(u8, after_note, ':') orelse continue;
            const target_spec = std.mem.trim(u8, after_note[0..colon_idx], " \t");
            const note_text = cleanDisplayText(arena, after_note[colon_idx + 1 ..]);
            var placement: SeqNotePlacement = .over;
            var actors_part = target_spec;
            if (std.ascii.startsWithIgnoreCase(target_spec, "over ")) {
                placement = .over;
                actors_part = std.mem.trim(u8, target_spec[5..], " \t");
            } else if (std.ascii.startsWithIgnoreCase(target_spec, "left of ")) {
                placement = .left_of;
                actors_part = std.mem.trim(u8, target_spec[8..], " \t");
            } else if (std.ascii.startsWithIgnoreCase(target_spec, "right of ")) {
                placement = .right_of;
                actors_part = std.mem.trim(u8, target_spec[9..], " \t");
            }
            if (std.mem.indexOfScalar(u8, actors_part, ',')) |comma| {
                const a1 = findOrAddParticipant(arena, &participants, actors_part[0..comma], null, false);
                const a2 = findOrAddParticipant(arena, &participants, actors_part[comma + 1 ..], null, false);
                events.append(arena, .{
                    .note = .{
                        .placement = placement,
                        .p1_idx = @min(a1, a2),
                        .p2_idx = @max(a1, a2),
                        .text = note_text,
                    },
                }) catch {};
            } else {
                const a1 = findOrAddParticipant(arena, &participants, actors_part, null, false);
                events.append(arena, .{
                    .note = .{
                        .placement = placement,
                        .p1_idx = a1,
                        .p2_idx = a1,
                        .text = note_text,
                    },
                }) catch {};
            }
            continue;
        }

        // Message arrow (`A->>B: Text`)
        if (findSequenceArrow(line)) |arrow| {
            if (events.items.len >= MaxSeqEvents) continue;
            const from_raw = std.mem.trim(u8, line[0..arrow.pos], " \t");
            const after_arrow = std.mem.trim(u8, line[arrow.pos + arrow.len ..], " \t");
            const colon_idx = std.mem.indexOfScalar(u8, after_arrow, ':') orelse after_arrow.len;
            const to_raw = std.mem.trim(u8, after_arrow[0..colon_idx], " \t");
            const msg_text = if (colon_idx < after_arrow.len)
                cleanDisplayText(arena, after_arrow[colon_idx + 1 ..])
            else
                "";
            if (from_raw.len == 0 or to_raw.len == 0) continue;
            const from_idx = findOrAddParticipant(arena, &participants, from_raw, null, false);
            const to_idx = findOrAddParticipant(arena, &participants, to_raw, null, false);
            events.append(arena, .{
                .message = .{
                    .from_idx = from_idx,
                    .to_idx = to_idx,
                    .arrow = arrow.kind,
                    .text = msg_text,
                },
            }) catch {};
            continue;
        }
    }

    while (open_depth > 0) {
        open_depth -= 1;
        const f_idx = open_frame_stack[open_depth];
        frames.items[f_idx].end_event_idx = events.items.len;
        frames.items[f_idx].dividers = open_frame_dividers[open_depth].items;
    }

    if (participants.items.len == 0) return null;
    return .{
        .sequence = .{
            .participants = participants.items,
            .events = events.items,
            .frames = frames.items,
        },
    };
}

// ----------------------------------------------------------------------------
// Flowchart & State Diagram Parser
// ----------------------------------------------------------------------------

const ParsedNodeToken = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    shape: ?NodeShape = null,
};

fn parseNodeToken(arena: std.mem.Allocator, raw_tok: []const u8, is_target: bool) ?ParsedNodeToken {
    const t = std.mem.trim(u8, raw_tok, " \t;");
    if (t.len == 0) return null;

    if (std.mem.eql(u8, t, "[*]")) {
        return .{
            .id = if (is_target) "__end__" else "__start__",
            .label = "",
            .shape = .start_end,
        };
    }

    // Check shape delimiters in decreasing specificity
    const delimiters = [_]struct { open: []const u8, close: []const u8, shape: NodeShape }{
        .{ .open = "([", .close = "])", .shape = .stadium },
        .{ .open = "((", .close = "))", .shape = .circle },
        .{ .open = "[[", .close = "]]", .shape = .rect },
        .{ .open = "[(", .close = ")]", .shape = .round_rect },
        .{ .open = "[", .close = "]", .shape = .rect },
        .{ .open = "(", .close = ")", .shape = .round_rect },
        .{ .open = "{", .close = "}", .shape = .diamond },
    };

    // Find earliest shape delimiter outside quotes
    var best_pos: usize = t.len;
    var best_delim_idx: ?usize = null;
    for (delimiters, 0..) |d, d_idx| {
        if (std.mem.indexOf(u8, t, d.open)) |pos| {
            if (pos > 0 and pos < best_pos) {
                best_pos = pos;
                best_delim_idx = d_idx;
            }
        }
    }

    if (best_delim_idx) |d_idx| {
        const d = delimiters[d_idx];
        const id = std.mem.trim(u8, t[0..best_pos], " \t");
        if (id.len == 0) return null;
        if (std.mem.endsWith(u8, t, d.close) and t.len >= best_pos + d.open.len + d.close.len) {
            const inner = t[best_pos + d.open.len .. t.len - d.close.len];
            return .{
                .id = id,
                .label = cleanDisplayText(arena, inner),
                .shape = d.shape,
            };
        }
        return .{ .id = id };
    }

    // Bare identifier (strip trailing `:::class` if present)
    const class_sep = std.mem.indexOf(u8, t, ":::");
    const clean_id = std.mem.trim(u8, if (class_sep) |cs| t[0..cs] else t, " \t");
    if (clean_id.len == 0) return null;
    return .{ .id = clean_id };
}

fn findOrAddFlowNode(
    arena: std.mem.Allocator,
    nodes: *std.ArrayListUnmanaged(FlowNode),
    tok: ParsedNodeToken,
    subgraph_idx: ?usize,
) usize {
    for (nodes.items, 0..) |*n, idx| {
        if (std.mem.eql(u8, n.id, tok.id)) {
            if (tok.label) |lbl| n.label = lbl;
            if (tok.shape) |sh| n.shape = sh;
            if (n.subgraph_idx == null) n.subgraph_idx = subgraph_idx;
            return idx;
        }
    }
    if (nodes.items.len >= MaxNodes) return nodes.items.len - 1;
    nodes.append(arena, .{
        .id = tok.id,
        .label = tok.label orelse tok.id,
        .shape = tok.shape orelse .round_rect,
        .subgraph_idx = subgraph_idx,
    }) catch return 0;
    return nodes.items.len - 1;
}

const MatchedFlowLink = struct {
    start: usize,
    end: usize,
    style: EdgeStyle,
    label: []const u8,
};

fn findNextFlowLink(arena: std.mem.Allocator, stmt: []const u8, from: usize) ?MatchedFlowLink {
    var i = from;
    var in_quotes = false;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;

    while (i < stmt.len) : (i += 1) {
        const ch = stmt[i];
        if (ch == '"' and (i == 0 or stmt[i - 1] != '\\')) {
            in_quotes = !in_quotes;
            continue;
        }
        if (in_quotes) continue;
        switch (ch) {
            '(' => paren_depth += 1,
            ')' => if (paren_depth > 0) {
                paren_depth -= 1;
            },
            '[' => bracket_depth += 1,
            ']' => if (bracket_depth > 0) {
                bracket_depth -= 1;
            },
            '{' => brace_depth += 1,
            '}' => if (brace_depth > 0) {
                brace_depth -= 1;
            },
            else => {},
        }
        if (paren_depth > 0 or bracket_depth > 0 or brace_depth > 0) continue;

        // 1. Standard operators: `-.->`, `==>`, `-->`, `---`, `-.-`, `===`
        const ops = [_]struct { tok: []const u8, style: EdgeStyle }{
            .{ .tok = "-.->", .style = .dashed_arrow },
            .{ .tok = "==>", .style = .thick_arrow },
            .{ .tok = "-->", .style = .solid_arrow },
            .{ .tok = "-.-", .style = .dashed_arrow },
            .{ .tok = "===", .style = .thick_arrow },
            .{ .tok = "---", .style = .solid_line },
        };
        for (ops) |op| {
            if (std.mem.startsWith(u8, stmt[i..], op.tok)) {
                var end_pos = i + op.tok.len;
                var lbl: []const u8 = "";
                var k = end_pos;
                while (k < stmt.len and (stmt[k] == ' ' or stmt[k] == '\t')) : (k += 1) {}
                if (k < stmt.len and stmt[k] == '|') {
                    if (std.mem.indexOfScalarPos(u8, stmt, k + 1, '|')) |close_pipe| {
                        lbl = cleanDisplayText(arena, stmt[k + 1 .. close_pipe]);
                        end_pos = close_pipe + 1;
                    }
                }
                return .{ .start = i, .end = end_pos, .style = op.style, .label = lbl };
            }
        }

        // 2. Inline-labeled operators: `-- text -->`, `-. text .->`, `== text ==>`
        if (i + 3 < stmt.len and stmt[i] == '-' and stmt[i + 1] == '-' and stmt[i + 2] == ' ') {
            if (std.mem.indexOfPos(u8, stmt, i + 3, " -->")) |close_idx| {
                const lbl = cleanDisplayText(arena, stmt[i + 3 .. close_idx]);
                return .{ .start = i, .end = close_idx + 4, .style = .solid_arrow, .label = lbl };
            }
        }
        if (i + 3 < stmt.len and stmt[i] == '-' and stmt[i + 1] == '.' and stmt[i + 2] == ' ') {
            if (std.mem.indexOfPos(u8, stmt, i + 3, " .->")) |close_idx| {
                const lbl = cleanDisplayText(arena, stmt[i + 3 .. close_idx]);
                return .{ .start = i, .end = close_idx + 4, .style = .dashed_arrow, .label = lbl };
            }
        }
        if (i + 3 < stmt.len and stmt[i] == '=' and stmt[i + 1] == '=' and stmt[i + 2] == ' ') {
            if (std.mem.indexOfPos(u8, stmt, i + 3, " ==>")) |close_idx| {
                const lbl = cleanDisplayText(arena, stmt[i + 3 .. close_idx]);
                return .{ .start = i, .end = close_idx + 4, .style = .thick_arrow, .label = lbl };
            }
        }
    }
    return null;
}

fn parseFlowOrStateDiagram(
    arena: std.mem.Allocator,
    kind: DiagramKind,
    initial_dir: FlowDirection,
    lines: []const []const u8,
) ?ParsedMermaid {
    var dir = initial_dir;
    var nodes: std.ArrayListUnmanaged(FlowNode) = .empty;
    var edges: std.ArrayListUnmanaged(FlowEdge) = .empty;
    var subgraphs: std.ArrayListUnmanaged(FlowSubgraph) = .empty;
    var sg_stack: [MaxSubgraphs]usize = undefined;
    var sg_depth: usize = 0;

    for (lines) |raw_line| {
        const clean_line = stripMermaidComment(raw_line);
        if (clean_line.len == 0) continue;

        var stmt_it = std.mem.splitScalar(u8, clean_line, ';');
        while (stmt_it.next()) |raw_stmt| {
            const stmt = std.mem.trim(u8, raw_stmt, " \t\r");
            if (stmt.len == 0) continue;

            if (std.ascii.startsWithIgnoreCase(stmt, "classDef ") or
                std.ascii.startsWithIgnoreCase(stmt, "class ") or
                std.ascii.startsWithIgnoreCase(stmt, "style ") or
                std.ascii.startsWithIgnoreCase(stmt, "linkStyle ") or
                std.ascii.startsWithIgnoreCase(stmt, "click ") or
                std.ascii.startsWithIgnoreCase(stmt, "note "))
            {
                continue;
            }

            if (std.ascii.startsWithIgnoreCase(stmt, "direction ")) {
                const dtok = std.mem.trim(u8, stmt[10..], " \t");
                if (std.ascii.eqlIgnoreCase(dtok, "LR")) dir = .lr else if (std.ascii.eqlIgnoreCase(dtok, "RL")) dir = .rl else if (std.ascii.eqlIgnoreCase(dtok, "BT")) dir = .bt else dir = .td;
                continue;
            }

            if (std.ascii.startsWithIgnoreCase(stmt, "subgraph ")) {
                if (subgraphs.items.len < MaxSubgraphs and sg_depth < MaxSubgraphs) {
                    const rest = std.mem.trim(u8, stmt[9..], " \t");
                    var sg_id = rest;
                    var sg_title = rest;
                    if (std.mem.indexOfScalar(u8, rest, '[')) |b_pos| {
                        if (std.mem.endsWith(u8, rest, "]")) {
                            sg_id = std.mem.trim(u8, rest[0..b_pos], " \t");
                            sg_title = cleanDisplayText(arena, rest[b_pos + 1 .. rest.len - 1]);
                        }
                    } else {
                        sg_title = cleanDisplayText(arena, rest);
                    }
                    const sg_idx = subgraphs.items.len;
                    subgraphs.append(arena, .{ .id = sg_id, .title = sg_title }) catch {};
                    sg_stack[sg_depth] = sg_idx;
                    sg_depth += 1;
                }
                continue;
            }

            if (std.ascii.eqlIgnoreCase(stmt, "end")) {
                if (sg_depth > 0) sg_depth -= 1;
                continue;
            }

            const cur_sg: ?usize = if (sg_depth > 0) sg_stack[sg_depth - 1] else null;

            // `state "Label" as Id`
            if (kind == .state_diagram and std.ascii.startsWithIgnoreCase(stmt, "state ")) {
                const rest = std.mem.trim(u8, stmt[6..], " \t");
                if (root.indexOfIgnoreCasePos(rest, 0, " as ")) |as_pos| {
                    const lbl = cleanDisplayText(arena, rest[0..as_pos]);
                    const nid = std.mem.trim(u8, rest[as_pos + 4 ..], " \t");
                    _ = findOrAddFlowNode(arena, &nodes, .{ .id = nid, .label = lbl, .shape = .round_rect }, cur_sg);
                    continue;
                }
            }

            // Parse chained edges (`A --> B --> C`) or single node declaration
            if (findNextFlowLink(arena, stmt, 0)) |first_link| {
                const lhs_raw = std.mem.trim(u8, stmt[0..first_link.start], " \t");
                const lhs_tok = parseNodeToken(arena, lhs_raw, false) orelse continue;
                var prev_idx = findOrAddFlowNode(arena, &nodes, lhs_tok, cur_sg);
                var link_cur: ?MatchedFlowLink = first_link;

                while (link_cur) |lnk| {
                    const after_pos = lnk.end;
                    const next_lnk = findNextFlowLink(arena, stmt, after_pos);
                    const rhs_end = if (next_lnk) |nl| nl.start else stmt.len;
                    var rhs_raw = std.mem.trim(u8, stmt[after_pos..rhs_end], " \t");
                    var edge_label = lnk.label;
                    if (next_lnk == null) {
                        // Trailing `: label` on last segment (common in stateDiagram-v2)
                        if (std.mem.indexOfScalar(u8, rhs_raw, ':')) |colon_pos| {
                            if (colon_pos > 0 and (colon_pos + 1 >= rhs_raw.len or rhs_raw[colon_pos + 1] != ':')) {
                                if (edge_label.len == 0) {
                                    edge_label = cleanDisplayText(arena, rhs_raw[colon_pos + 1 ..]);
                                }
                                rhs_raw = std.mem.trim(u8, rhs_raw[0..colon_pos], " \t");
                            }
                        }
                    }
                    if (parseNodeToken(arena, rhs_raw, true)) |rhs_tok| {
                        const next_idx = findOrAddFlowNode(arena, &nodes, rhs_tok, cur_sg);
                        if (edges.items.len < MaxEdges) {
                            edges.append(arena, .{
                                .from_idx = prev_idx,
                                .to_idx = next_idx,
                                .label = edge_label,
                                .style = lnk.style,
                            }) catch {};
                        }
                        prev_idx = next_idx;
                    }
                    link_cur = next_lnk;
                }
            } else {
                if (kind == .state_diagram) {
                    if (std.mem.indexOfScalar(u8, stmt, ':')) |colon_pos| {
                        const nid = std.mem.trim(u8, stmt[0..colon_pos], " \t");
                        const desc = cleanDisplayText(arena, stmt[colon_pos + 1 ..]);
                        if (nid.len > 0) {
                            _ = findOrAddFlowNode(arena, &nodes, .{ .id = nid, .label = desc, .shape = .round_rect }, cur_sg);
                        }
                        continue;
                    }
                }
                if (parseNodeToken(arena, stmt, false)) |tok| {
                    _ = findOrAddFlowNode(arena, &nodes, tok, cur_sg);
                }
            }
        }
    }

    if (nodes.items.len == 0) return null;
    return .{
        .flow = .{
            .kind = kind,
            .dir = dir,
            .nodes = nodes.items,
            .edges = edges.items,
            .subgraphs = subgraphs.items,
        },
    };
}

// ============================================================================
// Sequence Diagram Layout & Renderer
// ============================================================================

fn wrapPlainDiagramLines(
    uic: *Context,
    font: Font,
    text: []const u8,
    max_w: f32,
    max_lines: usize,
) []const []const u8 {
    if (text.len == 0) return &.{};
    if (uic.measureTextCached(font, text) <= max_w) {
        const single = uic.arena.alloc([]const u8, 1) catch return &.{};
        single[0] = text;
        return single;
    }
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    var start: usize = 0;
    while (start < text.len and out.items.len < max_lines) {
        while (start < text.len and text[start] == ' ') : (start += 1) {}
        if (start >= text.len) break;
        const rem = text[start..];
        if (out.items.len + 1 == max_lines) {
            out.append(uic.arena, root.elideTextToWidth(uic, font, rem, max_w)) catch break;
            break;
        }
        if (uic.measureTextCached(font, rem) <= max_w) {
            out.append(uic.arena, rem) catch break;
            break;
        }
        var last_space: ?usize = null;
        var pos = start;
        var fit_end = start;
        while (pos < text.len) {
            const next_p = root.code_editor_mod.nextGraphemeBoundary(text, pos);
            const slice_w = uic.measureTextCached(font, text[start..next_p]);
            if (slice_w > max_w) break;
            fit_end = next_p;
            if (text[pos] == ' ') last_space = pos;
            pos = next_p;
        }
        if (fit_end == start) {
            fit_end = root.code_editor_mod.nextGraphemeBoundary(text, start);
        } else if (last_space) |sp| {
            if (sp > start) fit_end = sp;
        }
        out.append(uic.arena, std.mem.trimEnd(u8, text[start..fit_end], " ")) catch break;
        start = fit_end;
    }
    return out.items;
}

const SeqLayoutResult = struct {
    content_w: f32,
    content_h: f32,
    top_box_y: f32,
    bot_box_y: f32,
    box_h: f32,
};

fn layoutSequenceDiagram(uic: *Context, seq: *SequenceDiagram, font_body: Font, font_mono: Font, avail_w: f32) SeqLayoutResult {
    const p_count = seq.participants.len;
    const box_h: f32 = 32.0;
    const pad_x: f32 = 24.0;
    const pad_y: f32 = 16.0;

    for (seq.participants) |*p| {
        const tw = uic.measureTextCached(font_body, p.label);
        p.box_w = std.math.clamp(tw + 28.0, 96.0, 180.0);
    }

    // Compute pairwise minimum column spacing
    var adj_gaps: [MaxParticipants]f32 = @splat(0.0);
    for (0..p_count) |i| {
        if (i + 1 < p_count) {
            adj_gaps[i] = (seq.participants[i].box_w + seq.participants[i + 1].box_w) * 0.5 + 34.0;
        }
    }

    for (seq.events) |*ev| {
        switch (ev.*) {
            .message => |*m| {
                const span_cols = if (m.from_idx == m.to_idx) 1 else @max(m.from_idx, m.to_idx) - @min(m.from_idx, m.to_idx);
                const raw_w = uic.measureTextCached(font_mono, m.text);
                const desired = @min(raw_w + 38.0, 230.0);
                if (span_cols == 1 and m.from_idx != m.to_idx) {
                    const lo = @min(m.from_idx, m.to_idx);
                    adj_gaps[lo] = @max(adj_gaps[lo], desired);
                }
            },
            .note => {},
        }
    }

    var total_span_w: f32 = 0.0;
    if (p_count > 0) {
        total_span_w += seq.participants[0].box_w * 0.5;
        for (0..p_count - 1) |i| {
            total_span_w += adj_gaps[i];
        }
        total_span_w += seq.participants[p_count - 1].box_w * 0.5;
    }

    const inner_avail = @max(220.0, avail_w - pad_x * 2.0);
    if (p_count > 1 and total_span_w < inner_avail) {
        const extra_each = (inner_avail - total_span_w) / @as(f32, @floatFromInt(p_count - 1));
        const capped_extra = @min(extra_each, 90.0);
        for (0..p_count - 1) |i| {
            adj_gaps[i] += capped_extra;
        }
        total_span_w += capped_extra * @as(f32, @floatFromInt(p_count - 1));
    }

    var cur_cx: f32 = pad_x + (if (p_count > 0) seq.participants[0].box_w * 0.5 else 0.0);
    for (seq.participants, 0..) |*p, idx| {
        p.center_x = cur_cx;
        if (idx + 1 < p_count) {
            cur_cx += adj_gaps[idx];
        }
    }
    const content_w = @max(avail_w, total_span_w + pad_x * 2.0);

    // Compute vertical Y for events and frame margins
    var cur_y: f32 = pad_y + box_h + 18.0;
    for (seq.events, 0..) |*ev, ev_idx| {
        // Reserve top header padding for any frames starting at `ev_idx`
        for (seq.frames) |fr| {
            if (fr.start_event_idx == ev_idx) {
                cur_y += 24.0;
            }
            for (fr.dividers) |div| {
                if (div.event_idx == ev_idx) cur_y += 20.0;
            }
        }
        switch (ev.*) {
            .message => |*m| {
                const span_w: f32 = if (m.from_idx == m.to_idx)
                    170.0
                else
                    @max(110.0, @abs(seq.participants[m.to_idx].center_x - seq.participants[m.from_idx].center_x) - 18.0);
                m.lines = wrapPlainDiagramLines(uic, font_mono, m.text, span_w, 2);
                const line_cnt = @max(m.lines.len, 1);
                m.h = if (m.from_idx == m.to_idx)
                    34.0 + @as(f32, @floatFromInt(line_cnt)) * 14.0
                else
                    22.0 + @as(f32, @floatFromInt(line_cnt)) * 14.0;
                m.y = cur_y;
                cur_y += m.h + 8.0;
            },
            .note => |*n| {
                const note_max_w: f32 = if (n.p1_idx == n.p2_idx)
                    220.0
                else
                    @max(180.0, (seq.participants[n.p2_idx].center_x - seq.participants[n.p1_idx].center_x) + 120.0);
                n.lines = wrapPlainDiagramLines(uic, font_body, n.text, note_max_w - 20.0, 3);
                const line_cnt = @max(n.lines.len, 1);
                n.h = 12.0 + @as(f32, @floatFromInt(line_cnt)) * 16.0;
                n.y = cur_y;
                cur_y += n.h + 10.0;
            },
        }
        // Reserve bottom padding for frames ending at `ev_idx + 1`
        for (seq.frames) |fr| {
            if (fr.end_event_idx == ev_idx + 1) {
                cur_y += 10.0;
            }
        }
    }

    // Compute frame vertical & horizontal bounds
    for (seq.frames) |*fr| {
        var min_p: usize = p_count - 1;
        var max_p: usize = 0;
        if (fr.start_event_idx < fr.end_event_idx and fr.end_event_idx <= seq.events.len) {
            for (seq.events[fr.start_event_idx..fr.end_event_idx]) |ev| {
                switch (ev) {
                    .message => |m| {
                        min_p = @min(min_p, @min(m.from_idx, m.to_idx));
                        max_p = @max(max_p, @max(m.from_idx, m.to_idx));
                    },
                    .note => |n| {
                        min_p = @min(min_p, n.p1_idx);
                        max_p = @max(max_p, n.p2_idx);
                    },
                }
            }
        } else {
            min_p = 0;
            max_p = p_count - 1;
        }
        fr.min_p_idx = min_p;
        fr.max_p_idx = max_p;

        if (fr.start_event_idx < seq.events.len) {
            const first_y = switch (seq.events[fr.start_event_idx]) {
                .message => |m| m.y,
                .note => |n| n.y,
            };
            fr.top_y = first_y - 22.0 - @as(f32, @floatFromInt(fr.depth)) * 2.0;
        } else {
            fr.top_y = pad_y + box_h + 12.0;
        }
        if (fr.end_event_idx > fr.start_event_idx and fr.end_event_idx <= seq.events.len) {
            const last_ev = seq.events[fr.end_event_idx - 1];
            const last_bot = switch (last_ev) {
                .message => |m| m.y + m.h,
                .note => |n| n.y + n.h,
            };
            fr.bottom_y = last_bot + 8.0 + @as(f32, @floatFromInt(fr.depth)) * 2.0;
        } else {
            fr.bottom_y = fr.top_y + 36.0;
        }
        for (fr.dividers) |*div| {
            if (div.event_idx < seq.events.len) {
                const ey = switch (seq.events[div.event_idx]) {
                    .message => |m| m.y,
                    .note => |n| n.y,
                };
                div.y = ey - 16.0;
            } else {
                div.y = fr.bottom_y - 14.0;
            }
        }
    }

    const bot_box_y = cur_y + 10.0;
    return .{
        .content_w = content_w,
        .content_h = bot_box_y + box_h + pad_y,
        .top_box_y = pad_y,
        .bot_box_y = bot_box_y,
        .box_h = box_h,
    };
}

fn drawArrowHead(canvas: skia.Canvas, paint: skia.Paint, tip_x: f32, tip_y: f32, dir_x: f32, dir_y: f32, size: f32, filled: bool, color: u32) void {
    const len = @sqrt(dir_x * dir_x + dir_y * dir_y);
    if (len < 0.001) return;
    const ux = dir_x / len;
    const uy = dir_y / len;
    const px = -uy;
    const py = ux;

    const b1x = tip_x - ux * size + px * (size * 0.55);
    const b1y = tip_y - uy * size + py * (size * 0.55);
    const b2x = tip_x - ux * size - px * (size * 0.55);
    const b2y = tip_y - uy * size - py * (size * 0.55);

    if (filled) {
        if (PathBuilder.init()) |pb| {
            defer pb.deinit();
            pb.moveTo(tip_x, tip_y);
            pb.lineTo(b1x, b1y);
            pb.lineTo(b2x, b2y);
            pb.close();
            if (pb.detach()) |p| {
                defer p.deinit();
                paint.setStyle(.fill);
                paint.setColor(color);
                canvas.drawPath(p, paint);
            } else |_| {}
        } else |_| {}
    } else {
        paint.setStyle(.stroke);
        paint.setStrokeWidth(1.5);
        paint.setColor(color);
        canvas.drawLine(tip_x, tip_y, b1x, b1y, paint);
        canvas.drawLine(tip_x, tip_y, b2x, b2y, paint);
    }
}

fn drawDashedLine(canvas: skia.Canvas, paint: skia.Paint, x0: f32, y0: f32, x1: f32, y1: f32, dash: f32, gap: f32) void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const total = @sqrt(dx * dx + dy * dy);
    if (total < 0.5) return;
    const ux = dx / total;
    const uy = dy / total;
    var t: f32 = 0.0;
    while (t < total) {
        const seg_end = @min(total, t + dash);
        canvas.drawLine(x0 + ux * t, y0 + uy * t, x0 + ux * seg_end, y0 + uy * seg_end, paint);
        t += dash + gap;
    }
}

fn drawSequenceDiagram(
    uic: *Context,
    seq: *const SequenceDiagram,
    layout_res: SeqLayoutResult,
    origin_x: f32,
    origin_y: f32,
    font_body: Font,
    font_mono: Font,
) void {
    const paint = uic.paint;
    const canvas = uic.canvas;

    // 1. Control frames (`loop`, `alt`, `opt`, `par`) behind lifelines
    for (seq.frames) |fr| {
        const inset = @as(f32, @floatFromInt(fr.depth)) * 8.0;
        const left_p = seq.participants[fr.min_p_idx];
        const right_p = seq.participants[fr.max_p_idx];
        const raw_fx = origin_x + left_p.center_x - left_p.box_w * 0.5 - 16.0 + inset;
        const fx = @max(origin_x + 8.0, raw_fx);
        const right_edge = @max(fx + 120.0, origin_x + right_p.center_x + right_p.box_w * 0.5 + 16.0 - inset);
        const fw = right_edge - fx;
        const fr_r = Rect.xywh(fx, origin_y + fr.top_y, fw, @max(32.0, fr.bottom_y - fr.top_y));

        paint.setStyle(.fill);
        paint.setColor(Color.argb(26, 56, 139, 253));
        canvas.drawRoundRect(fr_r, 6.0, 6.0, paint);

        paint.setStyle(.stroke);
        paint.setStrokeWidth(1.0);
        paint.setColor(Color.argb(120, 74, 96, 128));
        canvas.drawRoundRect(fr_r, 6.0, 6.0, paint);

        // Kind badge pill (`loop`, `opt`, `alt`)
        const kind_w = @max(36.0, uic.measureTextCached(font_mono, fr.kind) + 14.0);
        const tab_r = Rect.xywh(fr_r.left, fr_r.top, kind_w, 18.0);
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(34, 48, 68));
        canvas.drawRoundRect(tab_r, 4.0, 4.0, paint);
        paint.setColor(Color.rgb(125, 211, 252));
        uic.drawTextCached(font_mono, fr.kind, tab_r.left + 7.0, tab_r.top + 13.0);

        if (fr.label.len > 0) {
            const avail_lbl_w = @max(20.0, (fr_r.right - (tab_r.right + 10.0)) - 6.0);
            const disp_lbl = root.elideTextToWidth(uic, font_mono, fr.label, avail_lbl_w);
            paint.setColor(Color.rgb(186, 200, 218));
            uic.drawTextCached(font_mono, disp_lbl, tab_r.right + 8.0, tab_r.top + 13.0);
        }

        for (fr.dividers) |div| {
            const dy = origin_y + div.y;
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.0);
            paint.setColor(Color.argb(120, 100, 116, 139));
            drawDashedLine(canvas, paint, fr_r.left, dy, fr_r.right, dy, 5.0, 4.0);
            if (div.label.len > 0) {
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(186, 200, 218));
                uic.drawTextCached(font_mono, uic.fmt("[{s}]", .{div.label}), fr_r.left + 8.0, dy + 13.0);
            }
        }
    }

    // 2. Vertical dashed lifelines
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.2);
    paint.setColor(Color.rgb(68, 74, 84));
    for (seq.participants) |p| {
        const lx = origin_x + p.center_x;
        drawDashedLine(
            canvas,
            paint,
            lx,
            origin_y + layout_res.top_box_y + layout_res.box_h,
            lx,
            origin_y + layout_res.bot_box_y,
            5.0,
            4.0,
        );
    }

    // 3. Top & Bottom Participant Cards
    for (seq.participants, 0..) |p, p_idx| {
        const box_x = origin_x + p.center_x - p.box_w * 0.5;
        const accent = if (p_idx % 3 == 0)
            Color.rgb(56, 189, 248)
        else if (p_idx % 3 == 1)
            Color.rgb(52, 211, 153)
        else
            Color.rgb(168, 85, 247);

        for ([_]f32{ layout_res.top_box_y, layout_res.bot_box_y }) |by| {
            const br = Rect.xywh(box_x, origin_y + by, p.box_w, layout_res.box_h);
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(29, 32, 37));
            canvas.drawRoundRect(br, 6.0, 6.0, paint);

            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.2);
            paint.setColor(accent);
            canvas.drawRoundRect(br, 6.0, 6.0, paint);

            paint.setStyle(.fill);
            paint.setColor(uic.theme.text_primary);
            const tw = uic.measureTextCached(font_body, p.label);
            uic.drawTextCached(font_body, p.label, br.left + (p.box_w - tw) * 0.5, br.top + 20.5);
        }
    }

    // 4. Messages & Notes
    for (seq.events) |ev| {
        switch (ev) {
            .message => |m| {
                const x_from = origin_x + seq.participants[m.from_idx].center_x;
                const x_to = origin_x + seq.participants[m.to_idx].center_x;
                const line_cnt = @max(m.lines.len, 1);
                const text_h = @as(f32, @floatFromInt(line_cnt)) * 14.0;
                const arrow_y = origin_y + m.y + text_h + 6.0;
                const stroke_col = if (m.arrow.isDashed()) Color.rgb(148, 163, 184) else Color.rgb(125, 211, 252);

                if (m.from_idx == m.to_idx) {
                    // Self-message loop
                    const loop_w: f32 = 34.0;
                    const loop_h: f32 = 18.0;
                    const top_y = arrow_y - 6.0;
                    const bot_y = top_y + loop_h;
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.5);
                    paint.setColor(stroke_col);
                    canvas.drawLine(x_from, top_y, x_from + loop_w, top_y, paint);
                    canvas.drawLine(x_from + loop_w, top_y, x_from + loop_w, bot_y, paint);
                    canvas.drawLine(x_from + loop_w, bot_y, x_from + 2.0, bot_y, paint);
                    drawArrowHead(canvas, paint, x_from + 1.0, bot_y, -1.0, 0.0, 6.5, true, stroke_col);

                    paint.setStyle(.fill);
                    paint.setColor(uic.theme.text_primary);
                    for (m.lines, 0..) |ln, li| {
                        uic.drawTextCached(font_mono, ln, x_from + loop_w + 8.0, origin_y + m.y + 12.0 + @as(f32, @floatFromInt(li)) * 14.0);
                    }
                } else {
                    const dir_x: f32 = if (x_to > x_from) 1.0 else -1.0;
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.5);
                    paint.setColor(stroke_col);
                    if (m.arrow.isDashed()) {
                        drawDashedLine(canvas, paint, x_from, arrow_y, x_to - dir_x * 4.0, arrow_y, 5.0, 3.5);
                    } else {
                        canvas.drawLine(x_from, arrow_y, x_to - dir_x * 4.0, arrow_y, paint);
                    }
                    const is_filled = (m.arrow == .solid_filled or m.arrow == .dashed_filled);
                    if (m.arrow == .solid_cross or m.arrow == .dashed_cross) {
                        const tx = x_to - dir_x * 5.0;
                        canvas.drawLine(tx - 4.0, arrow_y - 4.0, tx + 4.0, arrow_y + 4.0, paint);
                        canvas.drawLine(tx - 4.0, arrow_y + 4.0, tx + 4.0, arrow_y - 4.0, paint);
                    } else {
                        drawArrowHead(canvas, paint, x_to - dir_x * 1.5, arrow_y, dir_x, 0.0, 7.0, is_filled, stroke_col);
                    }

                    const mid_x = (x_from + x_to) * 0.5;
                    for (m.lines, 0..) |ln, li| {
                        const tw = uic.measureTextCached(font_mono, ln);
                        const ly = origin_y + m.y + 12.0 + @as(f32, @floatFromInt(li)) * 14.0;
                        paint.setStyle(.fill);
                        paint.setColor(Color.argb(215, 16, 17, 19));
                        canvas.drawRoundRect(Rect.xywh(mid_x - tw * 0.5 - 4.0, ly - 10.5, tw + 8.0, 14.0), 3.0, 3.0, paint);
                        paint.setColor(uic.theme.text_primary);
                        uic.drawTextCached(font_mono, ln, mid_x - tw * 0.5, ly);
                    }
                }
            },
            .note => |n| {
                const p1x = origin_x + seq.participants[n.p1_idx].center_x;
                const p2x = origin_x + seq.participants[n.p2_idx].center_x;
                var max_lw: f32 = 80.0;
                for (n.lines) |ln| max_lw = @max(max_lw, uic.measureTextCached(font_body, ln));
                const span_min: f32 = if (n.p1_idx != n.p2_idx) (p2x - p1x) + 32.0 else 0.0;
                const note_w = @max(span_min, max_lw + 22.0);
                const raw_note_x: f32 = switch (n.placement) {
                    .over => (p1x + p2x) * 0.5 - note_w * 0.5,
                    .left_of => p1x - note_w - 14.0,
                    .right_of => p1x + 14.0,
                };
                const min_note_x = origin_x + 10.0;
                const max_note_x = @max(min_note_x, origin_x + layout_res.content_w - 10.0 - note_w);
                const note_x = std.math.clamp(raw_note_x, min_note_x, max_note_x);
                const nr = Rect.xywh(note_x, origin_y + n.y, note_w, n.h);
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(38, 34, 22));
                canvas.drawRoundRect(nr, 5.0, 5.0, paint);

                paint.setStyle(.stroke);
                paint.setStrokeWidth(1.0);
                paint.setColor(Color.rgb(204, 167, 0));
                canvas.drawRoundRect(nr, 5.0, 5.0, paint);

                paint.setStyle(.fill);
                paint.setColor(Color.rgb(251, 191, 36));
                canvas.drawRoundRect(Rect.xywh(nr.left, nr.top, 3.0, n.h), 1.5, 1.5, paint);

                paint.setColor(Color.rgb(238, 228, 200));
                for (n.lines, 0..) |ln, li| {
                    const tw = uic.measureTextCached(font_body, ln);
                    const tx = if (n.lines.len == 1) nr.left + (note_w - tw) * 0.5 else nr.left + 11.0;
                    uic.drawTextCached(font_body, ln, tx, nr.top + 17.0 + @as(f32, @floatFromInt(li)) * 16.0);
                }
            },
        }
    }
}

// ============================================================================
// Flowchart / State Diagram Layout & Renderer
// ============================================================================

const FlowLayoutResult = struct {
    content_w: f32,
    content_h: f32,
};

fn layoutFlowDiagram(uic: *Context, flow: *FlowDiagram, font_body: Font, font_mono: Font, avail_w: f32) FlowLayoutResult {
    const n_count = flow.nodes.len;
    if (n_count == 0) return .{ .content_w = avail_w, .content_h = 80.0 };

    // 1. Measure node boxes
    for (flow.nodes) |*node| {
        if (node.shape == .start_end) {
            node.w = 24.0;
            node.h = 24.0;
            continue;
        }
        const tw = uic.measureTextCached(font_body, node.label);
        switch (node.shape) {
            .diamond => {
                node.w = std.math.clamp(tw + 44.0, 96.0, 220.0);
                node.h = 52.0;
            },
            .circle => {
                const d = std.math.clamp(tw + 26.0, 46.0, 140.0);
                node.w = d;
                node.h = d;
            },
            else => {
                node.w = std.math.clamp(tw + 28.0, 84.0, 240.0);
                node.h = 36.0;
            },
        }
    }

    // 2. Assign topological ranks (cycle-safe Bellman-Ford longest path capped at n_count)
    var ranks: [MaxNodes]u16 = @splat(0);
    for (0..n_count) |_| {
        var changed = false;
        for (flow.edges) |e| {
            if (e.from_idx == e.to_idx) continue;
            if (ranks[e.to_idx] <= ranks[e.from_idx]) {
                const cand = ranks[e.from_idx] + 1;
                if (cand < n_count) {
                    ranks[e.to_idx] = cand;
                    changed = true;
                }
            }
        }
        if (!changed) break;
    }

    var max_rank: u16 = 0;
    for (0..n_count) |i| max_rank = @max(max_rank, ranks[i]);

    if (flow.dir == .bt or flow.dir == .rl) {
        for (0..n_count) |i| ranks[i] = max_rank - ranks[i];
    }

    var rank_counts: [MaxNodes]usize = @splat(0);
    for (0..n_count) |i| {
        flow.nodes[i].rank = ranks[i];
        flow.nodes[i].order_in_rank = @intCast(rank_counts[ranks[i]]);
        rank_counts[ranks[i]] += 1;
    }

    const num_ranks: usize = @as(usize, max_rank) + 1;
    const is_horiz = (flow.dir == .lr or flow.dir == .rl);
    const pad_x: f32 = 24.0;
    const pad_y: f32 = if (flow.subgraphs.len > 0) 36.0 else 20.0;
    const default_gap_main: f32 = if (is_horiz) 56.0 else 46.0;
    const gap_cross: f32 = 28.0;

    var rank_gaps: [MaxNodes]f32 = @splat(default_gap_main);
    for (flow.edges) |e| {
        if (e.label.len == 0) continue;
        const r_from = flow.nodes[e.from_idx].rank;
        const r_to = flow.nodes[e.to_idx].rank;
        if (r_from == r_to) continue;
        const lo_r = @min(r_from, r_to);
        const label_w = uic.measureTextCached(font_mono, e.label);
        const req_gap: f32 = if (is_horiz) (label_w + 42.0) else 58.0;
        rank_gaps[lo_r] = @max(rank_gaps[lo_r], req_gap);
    }

    var rank_main_dim: [MaxNodes]f32 = @splat(0.0);
    var rank_cross_dim: [MaxNodes]f32 = @splat(0.0);
    var max_cross_dim: f32 = 0.0;

    for (0..num_ranks) |r| {
        var cnt: usize = 0;
        var cross_sum: f32 = 0.0;
        var main_max: f32 = 0.0;
        for (flow.nodes) |node| {
            if (node.rank != r) continue;
            if (cnt > 0) cross_sum += gap_cross;
            cross_sum += if (is_horiz) node.h else node.w;
            main_max = @max(main_max, if (is_horiz) node.w else node.h);
            cnt += 1;
        }
        rank_main_dim[r] = main_max;
        rank_cross_dim[r] = cross_sum;
        max_cross_dim = @max(max_cross_dim, cross_sum);
    }

    var total_main: f32 = 0.0;
    for (0..num_ranks) |r| {
        if (r > 0) total_main += rank_gaps[r - 1];
        total_main += rank_main_dim[r];
    }

    const inner_w = @max(avail_w - pad_x * 2.0, if (is_horiz) total_main else max_cross_dim);
    const content_w = inner_w + pad_x * 2.0;
    const content_h = (if (is_horiz) max_cross_dim else total_main) + pad_y * 2.0;

    // 3. Position nodes within each rank
    var cur_main: f32 = if (is_horiz)
        pad_x + @max(0.0, (inner_w - total_main) * 0.5)
    else
        pad_y;

    for (0..num_ranks) |r| {
        var cur_cross: f32 = if (is_horiz)
            pad_y + @max(0.0, (max_cross_dim - rank_cross_dim[r]) * 0.5)
        else
            pad_x + @max(0.0, (inner_w - rank_cross_dim[r]) * 0.5);

        for (flow.nodes) |*node| {
            if (node.rank != r) continue;
            if (is_horiz) {
                node.x = cur_main + (rank_main_dim[r] - node.w) * 0.5;
                node.y = cur_cross;
                cur_cross += node.h + gap_cross;
            } else {
                node.x = cur_cross;
                node.y = cur_main + (rank_main_dim[r] - node.h) * 0.5;
                cur_cross += node.w + gap_cross;
            }
        }
        cur_main += rank_main_dim[r] + rank_gaps[r];
    }

    // 4. Compute subgraph bounding boxes
    for (flow.subgraphs, 0..) |*sg, sg_idx| {
        var min_x: f32 = 1e9;
        var min_y: f32 = 1e9;
        var max_x: f32 = -1e9;
        var max_y: f32 = -1e9;
        var has_any = false;
        for (flow.nodes) |node| {
            if (node.subgraph_idx == sg_idx) {
                has_any = true;
                min_x = @min(min_x, node.x);
                min_y = @min(min_y, node.y);
                max_x = @max(max_x, node.x + node.w);
                max_y = @max(max_y, node.y + node.h);
            }
        }
        sg.has_nodes = has_any;
        if (has_any) {
            sg.rect = Rect.ltrb(min_x - 14.0, min_y - 26.0, max_x + 14.0, max_y + 14.0);
        }
    }

    return .{ .content_w = content_w, .content_h = content_h };
}

fn drawFlowDiagram(
    uic: *Context,
    flow: *const FlowDiagram,
    origin_x: f32,
    origin_y: f32,
    font_body: Font,
    font_mono: Font,
) void {
    const paint = uic.paint;
    const canvas = uic.canvas;
    const is_horiz = (flow.dir == .lr or flow.dir == .rl);

    // 1. Subgraph container boxes
    for (flow.subgraphs) |sg| {
        if (!sg.has_nodes) continue;
        const sr = Rect.ltrb(
            origin_x + sg.rect.left,
            origin_y + sg.rect.top,
            origin_x + sg.rect.right,
            origin_y + sg.rect.bottom,
        );
        paint.setStyle(.fill);
        paint.setColor(Color.argb(30, 56, 139, 253));
        canvas.drawRoundRect(sr, 8.0, 8.0, paint);
        paint.setStyle(.stroke);
        paint.setStrokeWidth(1.0);
        paint.setColor(Color.argb(120, 74, 96, 128));
        canvas.drawRoundRect(sr, 8.0, 8.0, paint);
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(125, 211, 252));
        uic.drawTextCached(font_mono, sg.title, sr.left + 10.0, sr.top + 16.0);
    }

    // 2. Edges & labels
    for (flow.edges) |e| {
        const src = flow.nodes[e.from_idx];
        const dst = flow.nodes[e.to_idx];
        const src_cx = origin_x + src.x + src.w * 0.5;
        const src_cy = origin_y + src.y + src.h * 0.5;
        const dst_cx = origin_x + dst.x + dst.w * 0.5;
        const dst_cy = origin_y + dst.y + dst.h * 0.5;

        const stroke_w: f32 = if (e.style == .thick_arrow) 2.4 else 1.5;
        const edge_col = if (e.style == .thick_arrow)
            Color.rgb(56, 189, 248)
        else if (e.style == .dashed_arrow)
            Color.rgb(148, 163, 184)
        else
            Color.rgb(110, 148, 198);

        var sx: f32 = src_cx;
        var sy: f32 = src_cy;
        var tx: f32 = dst_cx;
        var ty: f32 = dst_cy;

        if (is_horiz) {
            if (dst_cx >= src_cx) {
                sx = origin_x + src.x + src.w;
                tx = origin_x + dst.x;
            } else {
                sx = origin_x + src.x;
                tx = origin_x + dst.x + dst.w;
            }
        } else {
            if (dst_cy >= src_cy) {
                sy = origin_y + src.y + src.h;
                ty = origin_y + dst.y;
            } else {
                sy = origin_y + src.y;
                ty = origin_y + dst.y + dst.h;
            }
        }

        paint.setStyle(.stroke);
        paint.setStrokeWidth(stroke_w);
        paint.setColor(edge_col);
        if (e.style == .dashed_arrow) {
            drawDashedLine(canvas, paint, sx, sy, tx, ty, 5.0, 3.5);
        } else {
            if (PathBuilder.init()) |pb| {
                defer pb.deinit();
                pb.moveTo(sx, sy);
                if (is_horiz) {
                    const mx = (sx + tx) * 0.5;
                    pb.cubicTo(mx, sy, mx, ty, tx, ty);
                } else {
                    const my = (sy + ty) * 0.5;
                    pb.cubicTo(sx, my, tx, my, tx, ty);
                }
                if (pb.detach()) |path| {
                    defer path.deinit();
                    canvas.drawPath(path, paint);
                } else |_| {
                    canvas.drawLine(sx, sy, tx, ty, paint);
                }
            } else |_| {
                canvas.drawLine(sx, sy, tx, ty, paint);
            }
        }

        if (e.style != .solid_line) {
            const adx = if (is_horiz) (tx - sx) else 0.0;
            const ady = if (is_horiz) 0.0 else (ty - sy);
            drawArrowHead(canvas, paint, tx, ty, adx, ady, 7.0, true, edge_col);
        }

        if (e.label.len > 0) {
            const lx = (sx + tx) * 0.5;
            const ly = (sy + ty) * 0.5;
            const lw = uic.measureTextCached(font_mono, e.label);
            const pill_r = Rect.xywh(lx - lw * 0.5 - 6.0, ly - 9.0, lw + 12.0, 18.0);
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(22, 24, 28));
            canvas.drawRoundRect(pill_r, 4.0, 4.0, paint);
            paint.setStyle(.stroke);
            paint.setStrokeWidth(1.0);
            paint.setColor(Color.rgb(52, 58, 68));
            canvas.drawRoundRect(pill_r, 4.0, 4.0, paint);
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(203, 213, 225));
            uic.drawTextCached(font_mono, e.label, pill_r.left + 6.0, pill_r.top + 13.0);
        }
    }

    // 3. Nodes
    const palette = [_]u32{
        Color.rgb(56, 189, 248),
        Color.rgb(52, 211, 153),
        Color.rgb(168, 85, 247),
        Color.rgb(245, 158, 11),
    };
    for (flow.nodes, 0..) |node, n_idx| {
        const nr = Rect.xywh(origin_x + node.x, origin_y + node.y, node.w, node.h);
        const accent = palette[n_idx % palette.len];

        switch (node.shape) {
            .start_end => {
                const cx = (nr.left + nr.right) * 0.5;
                const cy = (nr.top + nr.bottom) * 0.5;
                if (std.mem.eql(u8, node.id, "__end__")) {
                    paint.setStyle(.stroke);
                    paint.setStrokeWidth(1.8);
                    paint.setColor(Color.rgb(226, 232, 240));
                    canvas.drawCircle(cx, cy, 10.0, paint);
                    paint.setStyle(.fill);
                    canvas.drawCircle(cx, cy, 5.5, paint);
                } else {
                    paint.setStyle(.fill);
                    paint.setColor(Color.rgb(52, 211, 153));
                    canvas.drawCircle(cx, cy, 9.0, paint);
                }
            },
            .diamond => {
                const cx = (nr.left + nr.right) * 0.5;
                const cy = (nr.top + nr.bottom) * 0.5;
                if (PathBuilder.init()) |pb| {
                    defer pb.deinit();
                    pb.moveTo(cx, nr.top);
                    pb.lineTo(nr.right, cy);
                    pb.lineTo(cx, nr.bottom);
                    pb.lineTo(nr.left, cy);
                    pb.close();
                    if (pb.detach()) |dpath| {
                        defer dpath.deinit();
                        paint.setStyle(.fill);
                        paint.setColor(Color.rgb(30, 33, 39));
                        canvas.drawPath(dpath, paint);
                        paint.setStyle(.stroke);
                        paint.setStrokeWidth(1.4);
                        paint.setColor(accent);
                        canvas.drawPath(dpath, paint);
                    } else |_| {}
                } else |_| {}
                paint.setStyle(.fill);
                paint.setColor(uic.theme.text_primary);
                const tw = uic.measureTextCached(font_body, node.label);
                uic.drawTextCached(font_body, node.label, cx - tw * 0.5, cy + 4.5);
            },
            .circle => {
                const cx = (nr.left + nr.right) * 0.5;
                const cy = (nr.top + nr.bottom) * 0.5;
                const rad = @min(node.w, node.h) * 0.5;
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(30, 33, 39));
                canvas.drawCircle(cx, cy, rad, paint);
                paint.setStyle(.stroke);
                paint.setStrokeWidth(1.4);
                paint.setColor(accent);
                canvas.drawCircle(cx, cy, rad, paint);
                paint.setStyle(.fill);
                paint.setColor(uic.theme.text_primary);
                const tw = uic.measureTextCached(font_body, node.label);
                uic.drawTextCached(font_body, node.label, cx - tw * 0.5, cy + 4.5);
            },
            else => {
                const rad: f32 = switch (node.shape) {
                    .stadium => node.h * 0.5,
                    .round_rect => 8.0,
                    else => 4.0,
                };
                paint.setStyle(.fill);
                paint.setColor(Color.rgb(30, 33, 39));
                canvas.drawRoundRect(nr, rad, rad, paint);
                paint.setStyle(.stroke);
                paint.setStrokeWidth(1.4);
                paint.setColor(accent);
                canvas.drawRoundRect(nr, rad, rad, paint);

                paint.setStyle(.fill);
                paint.setColor(uic.theme.text_primary);
                const tw = uic.measureTextCached(font_body, node.label);
                uic.drawTextCached(font_body, node.label, nr.left + (node.w - tw) * 0.5, nr.top + node.h * 0.63);
            },
        }
    }
}

// ============================================================================
// Public Two-Phase Block Renderer Entrypoint
// ============================================================================

pub fn renderMermaidBlock(
    uic: *Context,
    lines: []const []const u8,
    font_body: Font,
    font_mono: Font,
    id_salt: []const u8,
    block_idx: usize,
    code_line_height: f32,
) MermaidRenderResult {
    var parsed = parseMermaid(uic.arena, lines) orelse return .{ .rendered = false };

    const toggle_key = uic.fmt("{s}_mermaid_code_{d}", .{ id_salt, block_idx });
    var fallback_show_code: u8 = 0;
    const show_code_u8: *u8 = if (uic.platform_ctx != null)
        uic.useState(u8, toggle_key, 0)
    else blk: {
        fallback_show_code = uic.fallback_disclosure_toggles[block_idx % uic.fallback_disclosure_toggles.len];
        break :blk &fallback_show_code;
    };
    const latched_show_code = uic.latch(bool, show_code_u8.* != 0);

    const header_h: f32 = 28.0;
    const avail_w = @max(120.0, uic.availableWidth());

    var content_w: f32 = avail_w;
    var content_h: f32 = 80.0;
    var seq_layout: ?SeqLayoutResult = null;
    var flow_layout: ?FlowLayoutResult = null;

    if (latched_show_code) {
        content_h = @as(f32, @floatFromInt(@max(lines.len, 1))) * code_line_height + 16.0;
    } else {
        switch (parsed) {
            .sequence => |*seq| {
                const sl = layoutSequenceDiagram(uic, seq, font_body, font_mono, avail_w);
                seq_layout = sl;
                content_w = sl.content_w;
                content_h = sl.content_h;
            },
            .flow => |*fl| {
                const fl_lay = layoutFlowDiagram(uic, fl, font_body, font_mono, avail_w);
                flow_layout = fl_lay;
                content_w = fl_lay.content_w;
                content_h = fl_lay.content_h;
            },
        }
    }

    const total_h = header_h + content_h;
    const r = uic.nextRect(0, total_h);
    if (!uic.isRectInViewport(r)) return .{ .rendered = true };
    if (uic.pass == .paint and !uic.shouldPaint(r)) return .{ .rendered = true };

    var res = MermaidRenderResult{ .rendered = true };
    const header_r = Rect.xywh(r.left, r.top, r.right - r.left, header_h);
    const btn_h: f32 = 19.0;
    const btn_y = header_r.top + (header_h - btn_h) * 0.5;

    // Header right actions: `[Diagram]` / `[Code]` toggle + `[Copy]`
    const copy_key = uic.fmt("{s}_mmd_copy_{d}", .{ id_salt, block_idx });
    const copy_wid = uic.resolveIdAndLabel(uic.fmt("##mmd_copy_{s}_{d}", .{ id_salt, block_idx })).wid;
    const copy_state_pre = uic.useCopyFeedbackState(copy_key, copy_wid);
    const copy_tw = uic.measureTextCached(font_mono, "Copy");
    const copied_tw = uic.measureTextCached(font_mono, "✓ Copied");
    const pre_copy_w = if (copy_state_pre.is_active) @max(68.0, copied_tw + 14.0) else @max(56.0, copy_tw + 26.0);
    const pre_copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - pre_copy_w - 8.0), btn_y, pre_copy_w, btn_h);
    const copy_act = uic.pollCopyFeedback(copy_key, copy_wid, pre_copy_r, header_r);
    if (copy_act.hovered) uic.setCursor(.pointing_hand);

    const copy_w = if (copy_act.show_copied) @max(68.0, copied_tw + 14.0) else @max(56.0, copy_tw + 26.0);
    const copy_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - copy_w - 8.0), btn_y, copy_w, btn_h);
    const stable_copy_slot_w = @max(copy_w, @max(68.0, copied_tw + 14.0));

    const toggle_lbl = if (latched_show_code) "Diagram" else "Code";
    const toggle_w = @max(56.0, uic.measureTextCached(font_mono, toggle_lbl) + 16.0);
    const toggle_r = Rect.xywh(@max(header_r.left + 8.0, header_r.right - stable_copy_slot_w - 8.0 - 6.0 - toggle_w), btn_y, toggle_w, btn_h);
    const toggle_wid = uic.resolveIdAndLabel(uic.fmt("##mmd_toggle_{s}_{d}", .{ id_salt, block_idx })).wid;
    const toggle_clicked = uic.trackInteraction(toggle_wid, toggle_r, header_r);
    const toggle_hovered = (uic.hot_id == toggle_wid);
    if (toggle_hovered) uic.setCursor(.pointing_hand);
    if (toggle_clicked) {
        show_code_u8.* = if (show_code_u8.* == 0) 1 else 0;
        if (uic.platform_ctx == null) {
            uic.fallback_disclosure_toggles[block_idx % uic.fallback_disclosure_toggles.len] = show_code_u8.*;
        }
        uic.invalidateWindow();
    }

    if (copy_act.clicked) {
        if (lines.len > 0) {
            var total_bytes: usize = lines.len - 1;
            for (lines) |l| total_bytes += l.len;
            if (uic.arena.alloc(u8, total_bytes)) |buf| {
                var pos: usize = 0;
                for (lines, 0..) |l, li| {
                    if (li > 0) {
                        buf[pos] = '\n';
                        pos += 1;
                    }
                    if (l.len > 0) {
                        @memcpy(buf[pos .. pos + l.len], l);
                        pos += l.len;
                    }
                }
                if (uic.platform_ctx) |pctx| {
                    _ = pctx.setClipboardText(buf[0..pos]);
                }
            } else |_| {}
        }
        res.copied_code = true;
        uic.invalidateWindow();
    }

    // Horizontal scrolling when diagram exceeds card width
    const viewport_w = @max(1.0, r.right - r.left);
    const max_scroll_x = if (latched_show_code) 0.0 else @max(0.0, content_w - viewport_w);
    const scroll_x_ptr: *f32 = if (uic.platform_ctx != null)
        uic.useState(f32, uic.fmt("{s}_mmd_sx_{d}", .{ id_salt, block_idx }), 0.0)
    else
        &uic.fallback_code_block_scroll_state.scroll_x;
    if (uic.pass == .input and max_scroll_x > 0.5) {
        scroll_x_ptr.* = std.math.clamp(scroll_x_ptr.*, 0.0, max_scroll_x);
        if (uic.isHovered(r)) {
            const eff_dx: f32 = if (uic.scroll_dx != 0.0)
                root.snapScrollAxis(uic.scroll_dx, uic.scroll_dy).dx
            else if (uic.mouse_shift and uic.scroll_dy != 0.0)
                uic.scroll_dy
            else
                0.0;
            if (eff_dx != 0.0) {
                const next_sx = std.math.clamp(scroll_x_ptr.* - eff_dx, 0.0, max_scroll_x);
                if (next_sx != scroll_x_ptr.*) {
                    scroll_x_ptr.* = next_sx;
                    uic.markDirty(r);
                }
            }
        }
    }
    const scroll_x = if (max_scroll_x > 0.5) std.math.clamp(scroll_x_ptr.*, 0.0, max_scroll_x) else 0.0;

    if (!uic.shouldPaint(r)) return res;

    const paint = uic.paint;
    const canvas = uic.canvas;

    // 1. Card background & header chrome
    paint.setStyle(.fill);
    paint.setColor(Color.rgb(16, 17, 20));
    canvas.drawRoundRect(r, 8.0, 8.0, paint);

    paint.setColor(Color.rgb(29, 30, 33));
    canvas.drawRoundRect(header_r, 8.0, 8.0, paint);
    canvas.drawRect(Rect.xywh(r.left, r.top + header_h - 8.0, r.right - r.left, 8.0), paint);
    paint.setColor(Color.rgb(44, 46, 50));
    canvas.drawRect(Rect.xywh(r.left, r.top + header_h, r.right - r.left, 1.0), paint);

    paint.setColor(Color.rgb(56, 189, 248));
    canvas.drawCircle(r.left + 14.0, r.top + 14.0, 3.5, paint);
    paint.setColor(uic.theme.text_primary);
    const kind_hdr = uic.fmt("mermaid · {s}", .{parsed.diagramKind().badge()});
    const avail_hdr_w = @max(0.0, toggle_r.left - 8.0 - (r.left + 24.0));
    const disp_hdr = root.elideTextToWidth(uic, font_mono, kind_hdr, avail_hdr_w);
    if (disp_hdr.len > 0) {
        uic.drawTextCached(font_mono, disp_hdr, r.left + 24.0, r.top + 18.5);
    }

    // [Diagram]/[Code] toggle pill
    paint.setStyle(.fill);
    paint.setColor(if (toggle_hovered) uic.theme.control_hover else uic.theme.control_bg);
    canvas.drawRoundRect(toggle_r, 4.0, 4.0, paint);
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (toggle_hovered) uic.theme.accent_hover else Color.rgb(58, 60, 65));
    canvas.drawRoundRect(toggle_r, 4.0, 4.0, paint);
    paint.setStyle(.fill);
    paint.setColor(if (toggle_hovered) uic.theme.text_primary else uic.theme.text_muted);
    const toggle_tw = uic.measureTextCached(font_mono, toggle_lbl);
    uic.drawTextCached(font_mono, toggle_lbl, toggle_r.left + (toggle_w - toggle_tw) * 0.5, toggle_r.top + 13.5);

    // [Copy] button
    paint.setStyle(.fill);
    paint.setColor(if (copy_act.show_copied)
        Color.withAlpha(uic.theme.success, 42)
    else if (copy_act.hovered)
        uic.theme.control_hover
    else
        uic.theme.control_bg);
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);
    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(if (copy_act.show_copied)
        uic.theme.success
    else if (copy_act.hovered)
        Color.rgb(92, 95, 102)
    else
        Color.rgb(58, 60, 65));
    canvas.drawRoundRect(copy_r, 4.0, 4.0, paint);
    if (copy_act.show_copied) {
        paint.setStyle(.fill);
        paint.setColor(Color.rgb(102, 224, 128));
        uic.drawTextCached(font_mono, "✓ Copied", copy_r.left + @max(4.0, (copy_w - copied_tw) * 0.5), copy_r.top + 13.5);
    } else {
        const copy_fg = if (copy_act.hovered) uic.theme.text_primary else uic.theme.text_muted;
        uic.drawIcon(.copy, Rect.xywh(copy_r.left + 4.5, copy_r.top + 2.5, 14.0, 14.0), copy_fg);
        paint.setStyle(.fill);
        paint.setColor(copy_fg);
        uic.drawTextCached(font_mono, "Copy", copy_r.left + 20.0, copy_r.top + 13.5);
    }

    // 2. Diagram body or raw code toggle view
    const body_clip = Rect.ltrb(r.left + 1.0, r.top + header_h + 1.0, r.right - 1.0, r.bottom - 1.0);
    const save_cnt = canvas.save();
    canvas.clipRect(body_clip, .intersect, false);
    if (latched_show_code) {
        for (lines, 0..) |cl, li| {
            const ly = r.top + header_h + 8.0 + @as(f32, @floatFromInt(li)) * code_line_height + code_line_height * 0.74;
            paint.setStyle(.fill);
            paint.setColor(Color.rgb(108, 112, 120));
            uic.drawTextCached(font_mono, uic.fmt("{d:>2}", .{li + 1}), r.left + 12.0, ly);
            paint.setColor(uic.theme.text_primary);
            uic.drawTextCached(font_mono, cl, r.left + 42.0, ly);
        }
    } else {
        const ox = r.left - scroll_x;
        const oy = r.top + header_h;
        switch (parsed) {
            .sequence => |*seq| drawSequenceDiagram(uic, seq, seq_layout.?, ox, oy, font_body, font_mono),
            .flow => |*fl| drawFlowDiagram(uic, fl, ox, oy, font_body, font_mono),
        }
    }
    canvas.restoreToCount(save_cnt);

    if (max_scroll_x > 0.5 and !latched_show_code) {
        const track_r = Rect.xywh(r.left + 12.0, r.bottom - 7.0, @max(16.0, viewport_w - 24.0), 4.0);
        paint.setStyle(.fill);
        paint.setColor(Color.argb(60, 34, 35, 38));
        canvas.drawRoundRect(track_r, 2.0, 2.0, paint);
        const vis_ratio = std.math.clamp(viewport_w / @max(1.0, content_w), 0.1, 1.0);
        const tw = @max(24.0, (track_r.right - track_r.left) * vis_ratio);
        const norm = scroll_x / max_scroll_x;
        const tx = track_r.left + norm * @max(0.0, (track_r.right - track_r.left) - tw);
        paint.setColor(Color.rgb(88, 166, 255));
        canvas.drawRoundRect(Rect.xywh(tx, track_r.top, tw, 4.0), 2.0, 2.0, paint);
    }

    paint.setStyle(.stroke);
    paint.setStrokeWidth(1.0);
    paint.setColor(Color.rgb(44, 46, 50));
    canvas.drawRoundRect(r, 8.0, 8.0, paint);

    return res;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "mermaid: parse and render flowchart, stateDiagram-v2, and sequenceDiagram deterministically" {
    const surface = try skia.Surface.initRasterN32Premul(640, 600);
    defer surface.deinit();
    const paint = try skia.Paint.init();
    defer paint.deinit();
    const font = try Font.init(null, 13.0);
    defer font.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var uic = Context{
        .arena = arena.allocator(),
        .canvas = surface.canvas(),
        .paint = paint,
        .font_title = font,
        .font_body = font,
        .font_mono = font,
    };
    defer uic.deinit();

    // 1. Sequence diagram (matching AGY_PROTOCOL.md constructs)
    const seq_lines = [_][]const u8{
        "sequenceDiagram",
        "    participant Editor as Editor Client",
        "    participant AGY as agy subprocess",
        "    Note over Editor,AGY: Spawn: agy --input-format stream-json",
        "    AGY->>Editor: {\"event\": \"init\"}",
        "    loop Turn Execution",
        "        Editor->>AGY: {\"event\": \"user\"}",
        "        AGY-->>Editor: stream delta",
        "    end",
    };
    const parsed_seq = parseMermaid(arena.allocator(), &seq_lines).?;
    try std.testing.expectEqual(DiagramKind.sequence, parsed_seq.diagramKind());
    try std.testing.expectEqual(@as(usize, 2), parsed_seq.sequence.participants.len);
    try std.testing.expectEqual(@as(usize, 4), parsed_seq.sequence.events.len);
    try std.testing.expectEqual(@as(usize, 1), parsed_seq.sequence.frames.len);

    // 2. Flowchart LR with subgraph and shapes
    const flow_lines = [_][]const u8{
        "flowchart LR",
        "    subgraph Pipeline",
        "        A[\"Pass.input\"] --> B{\"Dirty?\"}",
        "        B -->|Yes| C([\"Pass.paint\"])",
        "        B -.->|No| D((Idle))",
        "    end",
    };
    const parsed_flow = parseMermaid(arena.allocator(), &flow_lines).?;
    try std.testing.expectEqual(DiagramKind.flowchart, parsed_flow.diagramKind());
    try std.testing.expectEqual(@as(usize, 4), parsed_flow.flow.nodes.len);
    try std.testing.expectEqual(@as(usize, 3), parsed_flow.flow.edges.len);
    try std.testing.expectEqual(@as(usize, 1), parsed_flow.flow.subgraphs.len);

    // 3. State diagram
    const state_lines = [_][]const u8{
        "stateDiagram-v2",
        "    [*] --> Idle",
        "    Idle --> Running : start",
        "    Running --> [*]",
    };
    const parsed_state = parseMermaid(arena.allocator(), &state_lines).?;
    try std.testing.expectEqual(DiagramKind.state_diagram, parsed_state.diagramKind());
    try std.testing.expectEqual(@as(usize, 4), parsed_state.flow.nodes.len);

    // 4. Two-phase render determinism across sequence & flowchart
    const win_r = Rect.xywh(0, 0, 640, 600);
    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    const r1 = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    const r2 = renderMermaidBlock(&uic, &flow_lines, font, font, "mmd_t", 1, 20.0);
    uic.endPass();
    try std.testing.expect(r1.rendered and r2.rendered);
    const in_rects = uic.last_input_rect_count;

    uic.clip_damage = win_r;
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, 0, 0, false, false, false);
    _ = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    _ = renderMermaidBlock(&uic, &flow_lines, font, font, "mmd_t", 1, 20.0);
    uic.endPass();
    try std.testing.expectEqual(in_rects, uic.last_paint_rect_count);

    // 5. Click `[Code]` toggle with StateStore bound -> verify latch keeps Pass.input == Pass.paint on toggle frame
    const platform = @import("platform");
    var store = platform.StateStore.init(std.testing.allocator);
    defer store.deinit();
    var snap = platform.SnapshotBuffer.init(std.testing.allocator);
    defer snap.deinit();
    var pctx = platform.PlatformContext{ .width = 640.0, .height = 600.0 };
    pctx.bindHostStores(&store, &snap);
    uic.platform_ctx = &pctx;

    const copied_tw = uic.measureTextCached(font, "✓ Copied");
    const copy_slot_w = @max(68.0, copied_tw + 14.0);
    const toggle_w = @max(56.0, uic.measureTextCached(font, "Code") + 16.0);
    const toggle_cx = 640.0 - copy_slot_w - 8.0 - 6.0 - toggle_w * 0.5;
    const toggle_cy: f32 = 14.0;

    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, toggle_cx, toggle_cy, true, true, false);
    _ = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    uic.endPass();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, toggle_cx, toggle_cy, true, false, false);
    _ = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);

    uic.beginPass(.input, arena.allocator(), surface.canvas(), win_r, toggle_cx, toggle_cy, false, false, true);
    _ = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    uic.endPass();
    uic.beginPass(.paint, arena.allocator(), surface.canvas(), win_r, toggle_cx, toggle_cy, false, false, false);
    _ = renderMermaidBlock(&uic, &seq_lines, font, font, "mmd_t", 0, 20.0);
    uic.endPass();
    try std.testing.expectEqual(uic.last_input_rect_count, uic.last_paint_rect_count);
    try std.testing.expect(uic.useState(u8, "mmd_t_mermaid_code_0", 0).* == 1);
}
