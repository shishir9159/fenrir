//! The editing model behind a text field: a caret, a selection, and the eight
//! operations that move them.
//!
//! Split from the widget that draws it, and deliberately: everything here is
//! arithmetic over bytes, so all of it is testable with no UI, no font and no
//! window, which is where the awkward cases live. Where a caret lands after
//! backspacing over an accented letter is not a question anyone should have
//! to open a window to answer.
//!
//! ## It owns no string
//!
//! `Field.bytes` is the caller's storage and nothing here ever allocates.
//! `checkbox` takes a `*bool` for the same reason: a control whose value
//! lived inside the box would be a value nothing else could read, and a
//! search box the reader cannot read the query out of is not a search box.
//!
//! A fixed buffer rather than a list also settles the per-frame allocation
//! rule by construction. Every field in this program is bounded -- a page
//! number, a search query, a `:` line -- so `insert` returning false when it
//! is full is the whole of the overflow policy.
//!
//! ## Byte offsets, on character boundaries
//!
//! `caret` and `anchor` are offsets into the bytes, not character counts,
//! because every operation that uses them -- insert, remove, measure a prefix
//! -- wants a byte offset, and a count would be converted at each one. They
//! are kept on a boundary instead, by `before` and `after`, so no operation
//! can cut a character in half.

const std = @import("std");

/// A line of text being edited, and where the caret is in it.
pub const Field = struct {
    /// The caller's storage. Never reallocated, never freed here.
    bytes: []u8,
    len: u32 = 0,

    /// Byte offsets into `bytes[0..len]`, always on a character boundary.
    caret: u32 = 0,

    /// The other end of the selection; equal to `caret` when there is none.
    anchor: u32 = 0,

    /// How far the text is scrolled left under the caret, in pixels. Here
    /// rather than on the box because it has to survive the field losing
    /// focus and getting it back.
    offset: f32 = 0,
    /// When the caret last moved, so that the blink restarts on a keystroke
    /// rather than keeping its own phase.
    blink_from: f64 = 0,
    /// Counts every change to the bytes, so a line break worked out from
    /// them (`Area`) can tell it is stale without comparing the text.
    edits: u32 = 0,
    /// The x a run of up and down keys is trying to stay at, in pixels from
    /// the line's start, or negative when there is no run. Only `Area` sets
    /// it; any other motion or edit ends the run (`moveTo`).
    goal: f32 = -1,

    pub fn init(storage: []u8) Field {
        return .{ .bytes = storage };
    }

    pub fn slice(f: Field) []const u8 {
        return f.bytes[0..f.len];
    }

    pub fn isEmpty(f: Field) bool {
        return f.len == 0;
    }

    pub fn hasSelection(f: Field) bool {
        return f.caret != f.anchor;
    }

    /// The selection, low end first.
    pub fn selection(f: Field) [2]u32 {
        return if (f.caret < f.anchor) .{ f.caret, f.anchor } else .{ f.anchor, f.caret };
    }

    /// Replaces the contents and puts the caret at the end, which is where
    /// someone who has just opened a field on existing text wants it.
    ///
    /// Text too long for the storage is cut, and the cut is walked back to a
    /// character boundary. Without that the invariant at the top of this
    /// struct is broken before anyone has pressed a key, and `before` goes
    /// looking for the lead byte of a character whose tail is not there.
    pub fn set(f: *Field, text: []const u8) void {
        var take: u32 = @intCast(@min(text.len, f.bytes.len));
        if (take < text.len) take = before(text, take + 1);

        @memcpy(f.bytes[0..take], text[0..take]);
        f.len = take;
        f.caret = take;
        f.offset = 0;
        f.anchor = take;
        f.goal = -1;
        f.edits +%= 1;
    }

    pub fn clear(f: *Field) void {
        f.len = 0;
        f.caret = 0;
        f.anchor = 0;
        f.offset = 0;
        f.goal = -1;
        f.edits +%= 1;
    }

    pub fn selectAll(f: *Field) void {
        f.anchor = 0;
        f.caret = f.len;
    }

    /// Inserts at the caret, replacing the selection. False when the text
    /// would not fit, in which case nothing at all is inserted -- a partial
    /// insert would cut a character in half.
    pub fn insert(f: *Field, text: []const u8) bool {
        f.deleteSelection();
        if (f.len + text.len > f.bytes.len) return false;

        const at = f.caret;
        std.mem.copyBackwards(u8, f.bytes[at + text.len .. f.len + text.len], f.bytes[at..f.len]);
        @memcpy(f.bytes[at..][0..text.len], text);
        f.len += @intCast(text.len);
        f.caret = at + @as(u32, @intCast(text.len));
        f.anchor = f.caret;
        f.goal = -1;
        f.edits +%= 1;
        return true;
    }

    pub fn deleteSelection(f: *Field) void {
        if (!f.hasSelection()) return;
        const sel = f.selection();
        f.removeRange(sel[0], sel[1]);
    }

    /// The character before the caret, or the selection if there is one.
    pub fn backspace(f: *Field) void {
        if (f.hasSelection()) return f.deleteSelection();
        if (f.caret == 0) return;
        f.removeRange(before(f.slice(), f.caret), f.caret);
    }

    /// The character after the caret, or the selection if there is one.
    pub fn deleteForward(f: *Field) void {
        if (f.hasSelection()) return f.deleteSelection();
        if (f.caret >= f.len) return;
        f.removeRange(f.caret, after(f.slice(), f.caret));
    }

    fn removeRange(f: *Field, from: u32, to: u32) void {
        std.mem.copyForwards(u8, f.bytes[from..], f.bytes[to..f.len]);
        f.len -= to - from;
        f.caret = from;
        f.anchor = from;
        f.goal = -1;
        f.edits +%= 1;
    }

    /// Puts the caret somewhere, extending the selection or collapsing it.
    pub fn moveTo(f: *Field, at: u32, extend: bool) void {
        f.goal = -1;
        f.caret = at;
        if (!extend) f.anchor = at;
    }

    /// One character left.
    ///
    /// Collapsing to the *near end* of a selection rather than stepping from
    /// the caret is the detail every text field has and nobody notices until
    /// it is missing: with three words selected, left goes to the start of
    /// the selection and right to the end, not one character either side of
    /// wherever the drag happened to finish.
    pub fn moveLeft(f: *Field, extend: bool) void {
        if (!extend and f.hasSelection()) {
            const sel = f.selection();
            f.caret = sel[0];
            f.anchor = sel[0];
            return;
        }
        f.moveTo(before(f.slice(), f.caret), extend);
    }

    pub fn moveRight(f: *Field, extend: bool) void {
        if (!extend and f.hasSelection()) {
            const sel = f.selection();
            f.caret = sel[1];
            f.anchor = sel[1];
            return;
        }
        f.moveTo(after(f.slice(), f.caret), extend);
    }

    pub fn moveHome(f: *Field, extend: bool) void {
        f.moveTo(0, extend);
    }

    pub fn moveEnd(f: *Field, extend: bool) void {
        f.moveTo(f.len, extend);
    }
};

// -- character boundaries -----------------------------------------------------

/// The start of the character before `at`. Continuation bytes are `10xxxxxx`,
/// so walking back over them lands on a lead byte -- which is the whole of
/// what is needed here, and needs no decoding.
pub fn before(text: []const u8, at: u32) u32 {
    if (at == 0) return 0;
    var i = at - 1;
    while (i > 0 and text[i] & 0xc0 == 0x80) i -= 1;
    return i;
}

/// The start of the character after `at`.
pub fn after(text: []const u8, at: u32) u32 {
    if (at >= text.len) return @intCast(text.len);
    const n = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
    return @min(at + n, @as(u32, @intCast(text.len)));
}


// -- several lines ------------------------------------------------------------
//
// The same `Field`, with its bytes laid out as rows. Everything in this
// section is arithmetic over the bytes and a ruler, so it is tested with no
// UI and no font, as the one-line model above is.
//
// ## Rows are worked out on change
//
// `Area.rebreak` runs when the text or the width differs from what the rows
// were last made from, never per frame. A comment on a card is typed at the
// speed of a hand, and a card that is not being edited has no `Area` at all.
//
// ## A caret at the seam
//
// A row that ended at a space, not at a newline, is followed by a row that
// starts where it ended. A caret there belongs to the *later* row, and
// `lineOf` says so; it is the only reading that keeps a caret from being on
// two rows at once. End on the earlier row is therefore one character short
// of the seam (`lineEnd`).

/// A row: bytes `from..to` of the field. A hard-ended row stops short of its
/// newline, which is the byte at `to`; a soft-ended row stops where the next
/// begins.
pub const Line = struct { from: u32, to: u32 };

/// How wide a run of text is, in pixels. A pointer and a function rather than
/// a font so that the model is testable with a ruler that counts bytes. It
/// cannot fail: a face that cannot measure a run draws nothing for it either,
/// and a line break that is wrong for a frame is better than an editor that
/// stops answering.
pub const Ruler = struct {
    ptr: *const anyopaque,
    call: *const fn (ptr: *const anyopaque, text: []const u8) f32,

    pub fn width(r: Ruler, text: []const u8) f32 {
        if (text.len == 0) return 0;
        return r.call(r.ptr, text);
    }
};

/// Breaks `text` into rows no wider than `room`, replacing what `out` held.
///
/// Greedy, by word: a word goes on the row while it fits, with the spaces
/// after it, which may hang past the edge as they do in every editor. A word
/// wider than a row on its own is cut by bytes, at a character boundary, by
/// bisection -- a long run of one character is the one input where walking
/// would cost a measure of a longer prefix at every step.
pub fn breakInto(gpa: std.mem.Allocator, out: *std.ArrayList(Line), text: []const u8, room: f32, ruler: Ruler) !void {
    out.clearRetainingCapacity();
    var paragraph: u32 = 0;
    while (true) {
        const end: u32 = @intCast(std.mem.indexOfScalarPos(u8, text, paragraph, '\n') orelse text.len);
        try breakParagraph(gpa, out, text, paragraph, end, room, ruler);
        if (end >= text.len) break;
        paragraph = end + 1;
    }
}

fn breakParagraph(gpa: std.mem.Allocator, out: *std.ArrayList(Line), text: []const u8, from: u32, to: u32, room: f32, ruler: Ruler) !void {
    var line_from = from;
    var at = from;
    var used: f32 = 0;
    while (at < to) {
        var word_end = at;
        while (word_end < to and text[word_end] != ' ') word_end += 1;
        var after_spaces = word_end;
        while (after_spaces < to and text[after_spaces] == ' ') after_spaces += 1;

        const fit = ruler.width(text[at..word_end]);
        const starts_row = at == line_from;
        if (starts_row and fit > room) {
            // Wider than a row by itself: as much as fits, and at least a
            // character, or a narrow field would never advance.
            const cut = fitting(text, at, word_end, room, ruler);
            // The last piece of the paragraph is the row appended below, not
            // a row of its own followed by an empty one.
            if (cut >= to) {
                at = to;
                break;
            }
            try out.append(gpa, .{ .from = line_from, .to = cut });
            line_from = cut;
            at = cut;
            used = 0;
            continue;
        }
        if (!starts_row and used + fit > room) {
            try out.append(gpa, .{ .from = line_from, .to = at });
            line_from = at;
            used = 0;
            continue;
        }
        used += ruler.width(text[at..after_spaces]);
        at = after_spaces;
    }
    try out.append(gpa, .{ .from = line_from, .to = to });
}

/// The longest prefix of `text[from..to]` that fits `room`, as an offset on a
/// character boundary, and never `from` itself.
fn fitting(text: []const u8, from: u32, to: u32, room: f32, ruler: Ruler) u32 {
    var lo = after(text, from); // taken whether it fits or not
    var hi = to;
    while (lo < hi) {
        var mid = lo + (hi - lo + 1) / 2;
        while (mid > lo and mid < text.len and text[mid] & 0xc0 == 0x80) mid -= 1;
        if (mid <= lo) break;
        if (ruler.width(text[from..mid]) <= room) lo = mid else hi = mid - 1;
    }
    return lo;
}

/// A field with its rows, and the state of looking at them.
pub const Area = struct {
    field: Field,
    lines: std.ArrayList(Line) = .empty,
    /// How far the rows are scrolled up under the top edge, in pixels.
    scroll: f32 = 0,
    /// What `lines` was made from; any difference means it is stale.
    made_edits: u32 = std.math.maxInt(u32),
    made_room: f32 = -1,
    made_px: f32 = -1,

    pub fn deinit(a: *Area, gpa: std.mem.Allocator) void {
        a.lines.deinit(gpa);
    }

    /// Breaks the rows again if the text, the width or the size has moved.
    pub fn rebreak(a: *Area, gpa: std.mem.Allocator, room: f32, px: f32, ruler: Ruler) !void {
        if (a.made_edits == a.field.edits and a.made_room == room and a.made_px == px and a.lines.items.len != 0) return;
        try breakInto(gpa, &a.lines, a.field.slice(), room, ruler);
        a.made_edits = a.field.edits;
        a.made_room = room;
        a.made_px = px;
    }

    /// The row a caret at `at` is on: the last that starts at or before it.
    pub fn lineOf(a: *const Area, at: u32) u32 {
        var lo: usize = 0;
        var hi: usize = a.lines.items.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (a.lines.items[mid].from <= at) lo = mid else hi = mid;
        }
        return @intCast(lo);
    }

    /// Where a caret can reach on row `i`: its end, less the one place that is
    /// the next row's start.
    pub fn lineEnd(a: *const Area, i: u32) u32 {
        const l = a.lines.items[i];
        const text = a.field.slice();
        const soft = l.to < text.len and text[l.to] != '\n';
        return if (soft and l.to > l.from) before(text, l.to) else l.to;
    }

    /// How far along row `i` the byte offset `at` is, in pixels.
    pub fn xOf(a: *const Area, i: u32, at: u32, ruler: Ruler) f32 {
        const l = a.lines.items[i];
        return ruler.width(a.field.slice()[l.from..@min(at, a.field.len)]);
    }

    /// The offset on row `i` nearest to `x`, past the middle of a character
    /// meaning after it, as `indexAt` does for one line.
    pub fn indexIn(a: *const Area, i: u32, x: f32, ruler: Ruler) u32 {
        const text = a.field.slice();
        const l = a.lines.items[i];
        const end = a.lineEnd(i);
        var at = l.from;
        var behind: f32 = 0;
        while (at < end) {
            const next = after(text, at);
            const ahead = ruler.width(text[l.from..next]);
            if ((behind + ahead) * 0.5 > x) return at;
            behind = ahead;
            at = next;
        }
        return end;
    }

    /// The offset under a point `x` from the rows' left edge and `y` from the
    /// top of the first row, scrolled or not. Above the first row is the
    /// start of it and below the last is the end.
    pub fn indexAt(a: *const Area, x: f32, y: f32, row_h: f32, ruler: Ruler) u32 {
        const row = (y + a.scroll) / row_h;
        const last: f32 = @floatFromInt(a.lines.items.len - 1);
        const i: u32 = @intFromFloat(std.math.clamp(@floor(row), 0, last));
        return a.indexIn(i, x, ruler);
    }

    /// Up and down keep to the x the run began at, so a caret passing through a
    /// short row comes back out at its old column rather than at the short
    /// row's end. Without it every pass through a blank line moves you left.
    pub fn moveVertical(a: *Area, down: bool, extend: bool, ruler: Ruler) void {
        const f = &a.field;
        const row = a.lineOf(f.caret);
        if (f.goal < 0) f.goal = a.xOf(row, f.caret, ruler);
        const goal = f.goal;

        const last: u32 = @intCast(a.lines.items.len - 1);
        const to: u32 = if (down)
            (if (row == last) f.len else a.indexIn(row + 1, goal, ruler))
        else
            (if (row == 0) 0 else a.indexIn(row - 1, goal, ruler));
        // Past the first or last row the caret goes to that end and the run
        // is over, which is where a one-line field's up and down would land.
        const edge = (down and row == last) or (!down and row == 0);
        f.moveTo(to, extend);
        if (!edge) f.goal = goal;
    }

    /// Home and end belong to the row on screen, not the paragraph: with a
    /// long comment wrapped to six rows, "the start of the line" is the one
    /// under the caret.
    pub fn moveLineHome(a: *Area, extend: bool) void {
        a.field.moveTo(a.lines.items[a.lineOf(a.field.caret)].from, extend);
    }

    pub fn moveLineEnd(a: *Area, extend: bool) void {
        a.field.moveTo(a.lineEnd(a.lineOf(a.field.caret)), extend);
    }

    /// The span of row `i` that the selection covers, as x from its start, or
    /// null if it covers none. A selection that takes the newline gets a
    /// stub of `stub` pixels so a blank row selected is visible as one.
    pub fn selectedOn(a: *const Area, i: u32, ruler: Ruler, stub: f32) ?[2]f32 {
        if (!a.field.hasSelection()) return null;
        const sel = a.field.selection();
        const l = a.lines.items[i];
        const text = a.field.slice();
        const hard = l.to < text.len and text[l.to] == '\n';
        const lo = @max(sel[0], l.from);
        const hi = @min(sel[1], l.to);
        const takes_break = hard and sel[0] <= l.to and sel[1] > l.to;
        if (lo >= hi and !takes_break) return null;
        const x0 = ruler.width(text[l.from..@max(lo, l.from)]);
        const x1 = ruler.width(text[l.from..@max(hi, lo)]);
        return .{ x0, x1 + (if (takes_break) stub else 0) };
    }
};


// -- the widget ---------------------------------------------------------------

const Box = @import("../Box.zig");
const UI = @import("../UI.zig");
const paint = @import("../../gelgja/paint.zig");

const Color = paint.Color;
const Signal = UI.Signal;
const Size = Box.Size;
const Style = Box.Style;

pub const Error = UI.Error;

/// Room either side of the text. The caret sits inside it, so a caret at the
/// start of the text is not flush against the border.
pub const pad: f32 = 6;
/// Caret width. One pixel reads as a hair at any size; two is a cursor.
pub const caret_width: f32 = 2;
/// A whole blink, and how much of it the caret is visible for.
pub const blink_period: f64 = 1.06;
pub const blink_on: f64 = 0.62;

pub const Options = struct {
    w: ?Size = null,
    h: ?Size = null,
    /// Drawn dimmed while the field is empty and unfocused.
    placeholder: []const u8 = "",
    /// The selection band. Defaults to a mix of the style's own two colours,
    /// which lands the right way up on a dark theme and on a light one --
    /// the same argument `hot_lift` makes.
    selection: ?Color = null,
};

pub const Result = struct {
    signal: Signal,
    /// The text changed this frame.
    edited: bool = false,
    /// Enter was pressed while focused.
    submitted: bool = false,
    /// Escape was pressed while focused.
    cancelled: bool = false,
};

/// A one-line text field.
///
/// Three measures of a prefix per frame -- to the caret, and to each end of
/// the selection -- plus one of the whole string. Týr caches shaped runs, so
/// each is a hash lookup and a sum over the run; a field holds a few dozen
/// characters and this is not where a frame goes.
pub fn textField(ui: *UI, name: []const u8, f: *Field, opts: Options) Error!Result {
    const outer = ui.style();
    const line = ui.metrics.lineHeight(outer.font, outer.font_size);

    ui.nextDefaults(.{
        .w = opts.w orelse .fill,
        .h = opts.h orelse .px(@round(line + pad * 2)),
        .axis = .x,
        .child_align = .center,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .draw_background = true,
            .draw_border = true,
            .clip = true,
        },
    });
    const b = try ui.open(name);
    defer ui.close(b);

    var out: Result = .{ .signal = ui.signal(b) };
    if (out.signal.focused) keys(ui, f, &out);

    const st = b.style;
    const text = f.slice();

    // A press puts the caret where it was pressed and a drag from there
    // selects. Both read last frame's rectangle, which is the one that was
    // under the pointer when it was pressed.
    const left = b.rect.min_x + pad - f.offset;
    if (out.signal.pressed) {
        f.moveTo(try indexAt(ui, f, st, left, ui.in.mouse.x), false);
        f.blink_from = ui.time;
    } else if (out.signal.dragging) {
        f.moveTo(try indexAt(ui, f, st, left, ui.in.mouse.x), true);
    }

    const total = if (text.len == 0) 0 else (try ui.metrics.measure(text, st.font, st.font_size)).x;
    const caret_x = try widthTo(ui, f, st, f.caret);

    // Keep the caret in view, against last frame's width -- like everything
    // else a call site needs geometry for. A field that has just appeared
    // scrolls right on its second frame, and a field being typed into has
    // been on screen a while.
    const inner = b.rect.width() - pad * 2;
    if (inner > 0) {
        if (caret_x - f.offset > inner) f.offset = caret_x - inner;
        if (caret_x - f.offset < 0) f.offset = caret_x;
        f.offset = std.math.clamp(f.offset, 0, @max(total - inner, 0));
    }

    if (f.hasSelection()) {
        const sel = f.selection();
        const x0 = try widthTo(ui, f, st, sel[0]);
        const x1 = try widthTo(ui, f, st, sel[1]);
        ui.next(.{
            .w = .px(x1 - x0),
            .h = .px(line),
            .fixed_x = pad - f.offset + x0,
            .flags = .{ .floating_x = true, .draw_background = true },
            .bg = opts.selection orelse mix(st.bg, st.fg, 0.28),
        });
        _ = try ui.box("selection");
    }

    const empty = f.isEmpty();
    const showing = if (empty and !out.signal.focused) opts.placeholder else text;
    ui.next(.{
        .w = .px(@max(total, 1)),
        .h = .px(line),
        .fixed_x = pad - f.offset,
        .text_align = .start,
        .fg = if (empty) mix(st.bg, st.fg, 0.55) else st.fg,
        .flags = .{ .floating_x = true, .draw_text = true },
    });
    _ = try ui.boxText("text", showing);

    // Solid while the caret is moving and blinking once it settles: a caret
    // that keeps its own phase is invisible for half of every keystroke,
    // which reads as dropped input.
    if (out.signal.focused and @mod(ui.time - f.blink_from, blink_period) < blink_on) {
        ui.next(.{
            .w = .px(caret_width),
            .h = .px(line),
            .fixed_x = pad - f.offset + caret_x,
            .flags = .{ .floating_x = true, .draw_background = true },
            .bg = st.fg,
        });
        _ = try ui.box("caret");
    }

    return out;
}

/// One frame's keys, in the order the platform saw them.
///
/// `Signal.text` is every character typed this frame, flattened, which is
/// enough for a box that only appends and wrong for one that edits: typing
/// `a`, backspace, `a` leaves the text unchanged, and a field that saw the
/// three out of order would disagree.
///
/// Tab is deliberately not read. `UI.end` moves focus along the ring with it
/// after the tree is built, and a field that swallowed tab would trap the
/// keyboard inside itself.
fn keys(ui: *UI, f: *Field, out: *Result) void {
    for (ui.in.events) |e| switch (e) {
        .text => |t| {
            if (typeInto(f, t)) {
                out.edited = true;
                f.blink_from = ui.time;
            }
        },
        .key_down => |k| {
            if (k.modifiers.ctrl) {
                if ((k.char | 0x20) == 'a') f.selectAll();
                continue;
            }
            const extend = k.modifiers.shift;
            switch (k.code) {
                .left => f.moveLeft(extend),
                .right => f.moveRight(extend),
                .home => f.moveHome(extend),
                .end => f.moveEnd(extend),
                .backspace => {
                    f.backspace();
                    out.edited = true;
                },
                .delete => {
                    f.deleteForward();
                    out.edited = true;
                },
                .enter => out.submitted = true,
                .escape => out.cancelled = true,
                else => continue,
            }
            f.blink_from = ui.time;
        },
        else => {},
    };
}

/// Inserts a text event, minus anything that is not text.
///
/// Enter, tab and escape arrive as keys, and several platforms put them in
/// the text stream as well, as `\r`, `\t` and `\x1b`. A field that took them
/// would hold a control character it can neither draw nor measure.
fn typeInto(f: *Field, t: []const u8) bool {
    var changed = false;
    var i: usize = 0;
    while (i < t.len) {
        if (isControl(t[i])) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < t.len and !isControl(t[j])) j += 1;
        if (f.insert(t[i..j])) changed = true;
        i = j;
    }
    return changed;
}

fn isControl(c: u8) bool {
    return c < 0x20 or c == 0x7f;
}

/// How wide the text is up to a byte offset.
fn widthTo(ui: *UI, f: *Field, st: Style, at: u32) Error!f32 {
    if (at == 0) return 0;
    return (try ui.metrics.measure(f.bytes[0..at], st.font, st.font_size)).x;
}


/// The offset a pointer at `x` is nearest to, `left` being where the text
/// starts on screen.
///
/// Past the *middle* of a character means the caret belongs after it, which
/// is what makes clicking between two letters land where the eye expects
/// rather than always to the left of it. Walks forward and stops at the
/// answer, so a click near the start of a long line costs a couple of
/// measures rather than one per character.
fn indexAt(ui: *UI, f: *Field, st: Style, left: f32, x: f32) Error!u32 {
    const text = f.slice();
    var i: u32 = 0;
    var behind: f32 = 0;
    while (i < f.len) {
        const next = after(text, i);
        const ahead = (try ui.metrics.measure(text[0..next], st.font, st.font_size)).x;
        if (left + (behind + ahead) * 0.5 > x) return i;
        behind = ahead;
        i = next;
    }
    return f.len;
}
fn mix(a: Color, b: Color, k: f32) Color {
    const t = std.math.clamp(k, 0, 1);
    return .{
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
        .a = a.a + (b.a - a.a) * t,
    };
}

// -- the widget over several lines -----------------------------------------------

pub const AreaOptions = struct {
    w: ?Size = null,
    h: ?Size = null,
    /// Drawn dimmed while the area is empty and unfocused.
    placeholder: []const u8 = "",
    selection: ?Color = null,
};

/// What the ruler measures with: the style the area is drawn in.
const Gauge = struct { metrics: UI.Metrics, font: u16, px: f32 };

fn gaugeWidth(ptr: *const anyopaque, text: []const u8) f32 {
    const g: *const Gauge = @ptrCast(@alignCast(ptr));
    return (g.metrics.measure(text, g.font, g.px) catch return 0).x;
}

/// What a frame's key handling needs besides the area: where to put new rows
/// and how to measure them.
const Frame = struct {
    gpa: std.mem.Allocator,
    room: f32,
    px: f32,
    ruler: Ruler,

    fn rebreak(fr: Frame, a: *Area) Error!void {
        try a.rebreak(fr.gpa, fr.room, fr.px, fr.ruler);
    }
};

/// A text field over several lines.
///
/// Enter makes a new line and **ctrl-enter submits**: the other way round
/// would make a comment impossible to write in two paragraphs, which is what
/// this exists for. Escape cancels, as in the one-line field. The rows come
/// from `Area.rebreak` at last frame's width -- the same latency every
/// geometry-dependent control here has -- and are redone only on a change.
pub fn textArea(ui: *UI, gpa: std.mem.Allocator, name: []const u8, a: *Area, opts: AreaOptions) Error!Result {
    const outer = ui.style();
    const line = ui.metrics.lineHeight(outer.font, outer.font_size);

    ui.nextDefaults(.{
        .w = opts.w orelse .fill,
        .h = opts.h orelse .fill,
        .flags = .{
            .clickable = true,
            .focusable = true,
            .draw_background = true,
            .draw_border = true,
            .clip = true,
        },
    });
    const b = try ui.open(name);
    defer ui.close(b);

    var out: Result = .{ .signal = ui.signal(b) };
    const st = b.style;
    const gauge: Gauge = .{ .metrics = ui.metrics, .font = st.font, .px = st.font_size };
    const inner_w = b.rect.width() - pad * 2;
    const inner_h = b.rect.height() - pad * 2;
    const fr: Frame = .{
        .gpa = gpa,
        // Before the first layout there is no width to break at, and rows
        // broken at none are one per paragraph: the next frame redoes them.
        .room = if (inner_w > 0) inner_w else 1e9,
        .px = st.font_size,
        .ruler = .{ .ptr = &gauge, .call = gaugeWidth },
    };
    try fr.rebreak(a);
    if (out.signal.focused) try areaKeys(ui, a, fr, &out);

    const left = b.rect.min_x + pad;
    const top = b.rect.min_y + pad;
    if (out.signal.pressed) {
        a.field.moveTo(a.indexAt(ui.in.mouse.x - left, ui.in.mouse.y - top, line, fr.ruler), false);
        a.field.blink_from = ui.time;
    } else if (out.signal.dragging) {
        a.field.moveTo(a.indexAt(ui.in.mouse.x - left, ui.in.mouse.y - top, line, fr.ruler), true);
    }
    try fr.rebreak(a);

    // The caret's row stays in view, against last frame's height.
    const rows: f32 = @floatFromInt(a.lines.items.len);
    const caret_row = a.lineOf(a.field.caret);
    const caret_top = @as(f32, @floatFromInt(caret_row)) * line;
    if (inner_h > 0) {
        if (caret_top + line - a.scroll > inner_h) a.scroll = caret_top + line - inner_h;
        if (caret_top - a.scroll < 0) a.scroll = caret_top;
        a.scroll = std.math.clamp(a.scroll, 0, @max(rows * line - inner_h, 0));
    }

    // Only the rows on screen get a box: a long comment is a few dozen
    // boxes however long it is.
    const first: u32 = @intFromFloat(@max(@floor(a.scroll / line), 0));
    const shown: u32 = if (inner_h > 0) @as(u32, @intFromFloat(@ceil(inner_h / line))) + 1 else 1;
    const last = @min(first + shown, @as(u32, @intCast(a.lines.items.len)));
    const text = a.field.slice();
    const band = opts.selection orelse mix(st.bg, st.fg, 0.28);
    const stub = fr.ruler.width(" ");
    var buf: [16]u8 = undefined;

    var row = first;
    while (row < last) : (row += 1) {
        const y = pad + @as(f32, @floatFromInt(row)) * line - a.scroll;
        if (a.selectedOn(row, fr.ruler, stub)) |span| {
            ui.next(.{
                .w = .px(@max(span[1] - span[0], 1)),
                .h = .px(line),
                .fixed_x = pad + span[0],
                .fixed_y = y,
                .flags = .{ .floating_x = true, .floating_y = true, .draw_background = true },
                .bg = band,
            });
            _ = try ui.box(std.fmt.bufPrint(&buf, "s{d}", .{row}) catch "s");
        }
        const l = a.lines.items[row];
        if (l.to > l.from) {
            ui.next(.{
                .w = .px(@max(fr.ruler.width(text[l.from..l.to]), 1)),
                .h = .px(line),
                .fixed_x = pad,
                .fixed_y = y,
                .text_align = .start,
                .fg = st.fg,
                .flags = .{ .floating_x = true, .floating_y = true, .draw_text = true },
            });
            _ = try ui.boxText(std.fmt.bufPrint(&buf, "r{d}", .{row}) catch "r", text[l.from..l.to]);
        }
    }

    if (a.field.isEmpty() and !out.signal.focused and opts.placeholder.len != 0) {
        ui.next(.{
            .w = .px(@max(fr.ruler.width(opts.placeholder), 1)),
            .h = .px(line),
            .fixed_x = pad,
            .fixed_y = pad,
            .text_align = .start,
            .fg = mix(st.bg, st.fg, 0.55),
            .flags = .{ .floating_x = true, .floating_y = true, .draw_text = true },
        });
        _ = try ui.boxText("placeholder", opts.placeholder);
    }

    if (out.signal.focused and @mod(ui.time - a.field.blink_from, blink_period) < blink_on) {
        ui.next(.{
            .w = .px(caret_width),
            .h = .px(line),
            .fixed_x = pad + a.xOf(caret_row, a.field.caret, fr.ruler),
            .fixed_y = pad + caret_top - a.scroll,
            .flags = .{ .floating_x = true, .floating_y = true, .draw_background = true },
            .bg = st.fg,
        });
        _ = try ui.box("caret");
    }
    return out;
}

/// One frame's keys for an area. The rows are made again before each key
/// that reads them: a key after an edit in the same frame has to move over
/// the text as it now is.
fn areaKeys(ui: *UI, a: *Area, fr: Frame, out: *Result) Error!void {
    const f = &a.field;
    for (ui.in.events) |e| switch (e) {
        .text => |t| {
            if (typeInto(f, t)) {
                out.edited = true;
                f.blink_from = ui.time;
            }
        },
        .key_down => |k| {
            try fr.rebreak(a);
            const extend = k.modifiers.shift;
            if (k.modifiers.ctrl) {
                switch (k.code) {
                    .enter => out.submitted = true,
                    .home => f.moveHome(extend),
                    .end => f.moveEnd(extend),
                    else => if ((k.char | 0x20) == 'a') f.selectAll(),
                }
                continue;
            }
            switch (k.code) {
                .left => f.moveLeft(extend),
                .right => f.moveRight(extend),
                .up => a.moveVertical(false, extend, fr.ruler),
                .down => a.moveVertical(true, extend, fr.ruler),
                .home => a.moveLineHome(extend),
                .end => a.moveLineEnd(extend),
                .backspace => {
                    f.backspace();
                    out.edited = true;
                },
                .delete => {
                    f.deleteForward();
                    out.edited = true;
                },
                .enter => {
                    if (f.insert("\n")) out.edited = true;
                },
                .escape => out.cancelled = true,
                else => continue,
            }
            f.blink_from = ui.time;
        },
        else => {},
    };
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;

fn scratch(storage: []u8, text: []const u8) Field {
    var f: Field = .init(storage);
    f.set(text);
    return f;
}

test "typing inserts at the caret and pushes the rest along" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "ac");

    f.moveLeft(false);
    try testing.expect(f.insert("b"));
    try testing.expectEqualStrings("abc", f.slice());
    try testing.expectEqual(@as(u32, 2), f.caret);
}

test "a field that is full takes nothing rather than half a character" {
    var store: [4]u8 = undefined;
    var f = scratch(&store, "abc");

    // Two bytes into one byte of room: refused whole.
    try testing.expect(!f.insert("é"));
    try testing.expectEqualStrings("abc", f.slice());
    try testing.expect(f.insert("d"));
    try testing.expectEqualStrings("abcd", f.slice());
}

test "backspace removes a character, not a byte" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "aé");

    f.backspace();
    try testing.expectEqualStrings("a", f.slice());
    try testing.expectEqual(@as(u32, 1), f.caret);
}

test "the caret steps over a character at a time in both directions" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "aéb");

    f.moveHome(false);
    f.moveRight(false);
    try testing.expectEqual(@as(u32, 1), f.caret);
    f.moveRight(false);
    try testing.expectEqual(@as(u32, 3), f.caret); // over both bytes of é
    f.moveLeft(false);
    try testing.expectEqual(@as(u32, 1), f.caret);
}

test "a selection is replaced by what is typed over it" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "hello");

    f.selectAll();
    try testing.expect(f.hasSelection());
    try testing.expect(f.insert("bye"));
    try testing.expectEqualStrings("bye", f.slice());
    try testing.expect(!f.hasSelection());
}

test "an unextended motion collapses to the near end of the selection" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "hello");

    f.selectAll();
    f.moveLeft(false);
    try testing.expectEqual(@as(u32, 0), f.caret);

    f.selectAll();
    f.moveRight(false);
    try testing.expectEqual(@as(u32, 5), f.caret);
}

test "shift extends from the anchor and leaves it alone" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "hello");

    f.moveHome(false);
    f.moveRight(true);
    f.moveRight(true);
    try testing.expectEqual(@as(u32, 0), f.anchor);
    try testing.expectEqual(@as(u32, 2), f.caret);
    try testing.expectEqualSlices(u32, &.{ 0, 2 }, &f.selection());

    // Backwards past the anchor: the selection is still low end first.
    f.moveEnd(false);
    f.moveLeft(true);
    try testing.expectEqualSlices(u32, &.{ 4, 5 }, &f.selection());
}

test "delete forward takes the character after the caret" {
    var store: [32]u8 = undefined;
    var f = scratch(&store, "abc");

    f.moveHome(false);
    f.deleteForward();
    try testing.expectEqualStrings("bc", f.slice());
    f.moveEnd(false);
    f.deleteForward();
    try testing.expectEqualStrings("bc", f.slice());
}

test "setting the text puts the caret where someone would carry on typing" {
    var store: [32]u8 = undefined;
    var f: Field = .init(&store);

    f.set("48");
    try testing.expectEqual(@as(u32, 2), f.caret);
    try testing.expect(!f.hasSelection());

    f.clear();
    try testing.expect(f.isEmpty());
    try testing.expectEqual(@as(u32, 0), f.caret);
}

test "text longer than the storage is truncated rather than overrunning it" {
    var store: [4]u8 = undefined;
    var f: Field = .init(&store);

    f.set("abcdefgh");
    try testing.expectEqual(@as(u32, 4), f.len);
    try testing.expectEqual(@as(u32, 4), f.caret);
}

test "a cut that lands inside a character is walked back to its start" {
    var store: [4]u8 = undefined;
    var f: Field = .init(&store);

    // Three bytes, then a two-byte character that will not fit whole.
    f.set("abcé");
    try testing.expectEqualStrings("abc", f.slice());
    try testing.expectEqual(@as(u32, 3), f.caret);

    // And the invariant holds afterwards: backspace takes a character.
    f.backspace();
    try testing.expectEqualStrings("ab", f.slice());
}

// -- the widget, with a UI but no font and no window --------------------------

const input = @import("../input.zig");

/// One frame with the field in it. `UI.fixed_metrics` advances half an em per
/// byte, so at the default fourteen pixels every character is seven wide and
/// the geometry below is arithmetic rather than a typeface's opinion.
fn oneFrame(ui: *UI, f: *Field, in: input.Input) !Result {
    try ui.begin(.fromRect(0, 0, 300, 60), in);
    const r = try textField(ui, "q", f, .{});
    ui.end();
    return r;
}

fn focusIt(ui: *UI) void {
    ui.setFocus(@import("../key.zig").make(ui.root.key, "q"));
}

fn typing(text: []const u8) [1]input.Event {
    return .{.{ .text = text }};
}

fn pressing(code: input.KeyCode) [1]input.Event {
    return .{.{ .key_down = .{ .code = code } }};
}

test "an unfocused field ignores typing and a focused one takes it" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);

    var hi = typing("hi");
    _ = try oneFrame(&ui, &f, .{ .events = &hi });
    try testing.expect(f.isEmpty());

    focusIt(&ui);
    const r = try oneFrame(&ui, &f, .{ .events = &hi });
    try testing.expectEqualStrings("hi", f.slice());
    try testing.expect(r.edited);
}

test "a backspace between two keystrokes is applied between them" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);

    _ = try oneFrame(&ui, &f, .{});
    focusIt(&ui);

    // The whole reason this walks `ui.in.events` instead of `Signal.text`:
    // flattened, these three are "aa" and the answer would be wrong.
    var mixed = [_]input.Event{
        .{ .text = "a" },
        .{ .key_down = .{ .code = .backspace } },
        .{ .text = "b" },
    };
    _ = try oneFrame(&ui, &f, .{ .events = &mixed });
    try testing.expectEqualStrings("b", f.slice());
}

test "enter submits and escape cancels, and neither changes the text" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);
    f.set("48");

    _ = try oneFrame(&ui, &f, .{});
    focusIt(&ui);

    var enter = pressing(.enter);
    const submitted = try oneFrame(&ui, &f, .{ .events = &enter });
    try testing.expect(submitted.submitted and !submitted.cancelled);

    var escape = pressing(.escape);
    const cancelled = try oneFrame(&ui, &f, .{ .events = &escape });
    try testing.expect(cancelled.cancelled and !cancelled.submitted);

    try testing.expectEqualStrings("48", f.slice());
}

test "a carriage return in the text stream is not text" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);

    _ = try oneFrame(&ui, &f, .{});
    focusIt(&ui);

    // Windows sends enter as a key *and* as `\r`; a field that took it would
    // hold a character it can neither draw nor measure.
    var stream = typing("a\r\tb\x1b");
    _ = try oneFrame(&ui, &f, .{ .events = &stream });
    try testing.expectEqualStrings("ab", f.slice());
}

test "shift with a motion extends the selection through the widget" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);
    f.set("hello");

    _ = try oneFrame(&ui, &f, .{});
    focusIt(&ui);

    var shift_left = [_]input.Event{
        .{ .key_down = .{ .code = .left, .modifiers = .{ .shift = true } } },
        .{ .key_down = .{ .code = .left, .modifiers = .{ .shift = true } } },
    };
    _ = try oneFrame(&ui, &f, .{ .events = &shift_left });
    try testing.expectEqualSlices(u32, &.{ 3, 5 }, &f.selection());
}


test "the caret scrolls into view when the text is longer than the field" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [256]u8 = undefined;
    var f: Field = .init(&store);

    // Sixty characters at seven pixels is far wider than three hundred.
    const sixty: [60]u8 = @splat('x');
    f.set(&sixty);
    _ = try oneFrame(&ui, &f, .{});
    _ = try oneFrame(&ui, &f, .{});
    try testing.expect(f.offset > 0);

    // Home brings it back to the start, and the offset follows the caret
    // rather than being reset by hand anywhere.
    focusIt(&ui);
    var home = pressing(.home);
    _ = try oneFrame(&ui, &f, .{ .events = &home });
    _ = try oneFrame(&ui, &f, .{});
    try testing.expectEqual(@as(f32, 0), f.offset);
}

test "a focused field with a selection draws a band, the text and a caret" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);
    f.set("hello");

    _ = try oneFrame(&ui, &f, .{});
    focusIt(&ui);
    f.selectAll();
    _ = try oneFrame(&ui, &f, .{});

    const box_of = @import("../key.zig").make;
    const field_key = box_of(ui.root.key, "q");

    const band = ui.find(box_of(field_key, "selection")).?;
    const shown = ui.find(box_of(field_key, "text")).?;
    const caret = ui.find(box_of(field_key, "caret")).?;

    // Five characters at seven pixels, starting a pad in.
    try testing.expectEqualStrings("hello", shown.text);
    try testing.expectApproxEqAbs(@as(f32, 35), band.rect.width(), 0.01);
    try testing.expectApproxEqAbs(@as(f32, pad), band.rect.min_x, 0.01);
    try testing.expectApproxEqAbs(@as(f32, caret_width), caret.rect.width(), 0.01);
    // The caret is at the end, which is where `selectAll` leaves it.
    try testing.expectApproxEqAbs(@as(f32, pad + 35), caret.rect.min_x, 0.01);
}

test "a press puts the caret at the character it landed nearest" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);
    f.set("hello");

    // The text starts at `pad` and every character is seven wide, so sixteen
    // is past the middle of the second one: the caret belongs after the
    // first, not before it, which is what a field that rounded down does.
    const at: @import("../../gelgja/geom.zig").Point = .{ .x = 16, .y = 20 };

    // Over it first. A press only reaches a box the pointer was already on,
    // which is true of a real mouse and is where the frame of latency in
    // hover resolution shows.
    _ = try oneFrame(&ui, &f, .{ .mouse = at });
    _ = try oneFrame(&ui, &f, .{ .mouse = at, .buttons = .{ .left = true } });

    try testing.expectEqual(@as(u32, 1), f.caret);
    try testing.expect(!f.hasSelection());
}

test "dragging from a press selects between the two" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var f: Field = .init(&store);
    f.set("hello");

    // Just past the middle of the first character, which sits at 9.5.
    const start: @import("../../gelgja/geom.zig").Point = .{ .x = 12, .y = 20 };
    _ = try oneFrame(&ui, &f, .{ .mouse = start });
    _ = try oneFrame(&ui, &f, .{ .mouse = start, .buttons = .{ .left = true } });
    try testing.expectEqual(@as(u32, 1), f.anchor);

    // Still held, three characters along.
    const along: @import("../../gelgja/geom.zig").Point = .{ .x = 30, .y = 20 };
    _ = try oneFrame(&ui, &f, .{ .mouse = along, .buttons = .{ .left = true } });

    try testing.expectEqual(@as(u32, 1), f.anchor);
    try testing.expect(f.caret > 1);
    try testing.expect(f.hasSelection());
}

// -- several lines, with no UI ------------------------------------------------

/// Ten pixels a byte, so a row of room 50 holds five bytes and every sum
/// below is arithmetic.
fn tenPerByte(_: *const anyopaque, text: []const u8) f32 {
    return @as(f32, @floatFromInt(text.len)) * 10;
}

const ten_tag: u8 = 0;
const ten: Ruler = .{ .ptr = &ten_tag, .call = tenPerByte };

fn expectRows(text: []const u8, room: f32, want: []const []const u8) !void {
    var out: std.ArrayList(Line) = .empty;
    defer out.deinit(testing.allocator);
    try breakInto(testing.allocator, &out, text, room, ten);
    try testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, l| try testing.expectEqualStrings(w, text[l.from..l.to]);
}

/// An area over `text`, broken at `room`, caret at `caret`.
fn areaOf(storage: []u8, text: []const u8, room: f32, caret: u32) !Area {
    var a: Area = .{ .field = .init(storage) };
    a.field.set(text);
    a.field.moveTo(caret, false);
    try a.rebreak(testing.allocator, room, 14, ten);
    return a;
}

test "a paragraph breaks at the last word that fits, spaces hanging" {
    try expectRows("hello world", 70, &.{ "hello ", "world" });
    try expectRows("hello world", 200, &.{"hello world"});
}

test "newlines are rows of their own, and a blank row is a row" {
    try expectRows("a\n\nb", 100, &.{ "a", "", "b" });
    // A trailing newline leaves the caret a row to be on.
    try expectRows("a\n", 100, &.{ "a", "" });
    try expectRows("", 100, &.{""});
}

test "a word wider than the row is cut, at a character boundary" {
    try expectRows("abcdefghij", 40, &.{ "abcd", "efgh", "ij" });

    // Twenty pixels an é, room for one and a half: one a row, never a
    // half of one.
    var out: std.ArrayList(Line) = .empty;
    defer out.deinit(testing.allocator);
    const text = "éééé";
    try breakInto(testing.allocator, &out, text, 25, ten);
    try testing.expectEqual(@as(usize, 4), out.items.len);
    for (out.items) |l| try testing.expect(std.unicode.utf8ValidateSlice(text[l.from..l.to]));
}

test "a room narrower than a character still advances" {
    try expectRows("abc", 1, &.{ "a", "b", "c" });
}

test "rows tile the text, and none is wider than the room but a lone character" {
    var prng: std.Random.DefaultPrng = .init(0x7e57);
    const rng = prng.random();
    const alphabet = [_][]const u8{ "a", "b", "c", " ", " ", "\n", "é" };

    var out: std.ArrayList(Line) = .empty;
    defer out.deinit(testing.allocator);

    var round: usize = 0;
    while (round < 300) : (round += 1) {
        var buf: [96]u8 = undefined;
        var n: usize = 0;
        const pieces = rng.intRangeAtMost(usize, 0, 40);
        for (0..pieces) |_| {
            const piece = alphabet[rng.uintLessThan(usize, alphabet.len)];
            @memcpy(buf[n..][0..piece.len], piece);
            n += piece.len;
        }
        const text = buf[0..n];
        const room: f32 = @floatFromInt(rng.intRangeAtMost(u32, 1, 12) * 10);
        try breakInto(testing.allocator, &out, text, room, ten);

        try testing.expect(out.items.len >= 1);
        try testing.expectEqual(@as(u32, 0), out.items[0].from);
        try testing.expectEqual(@as(u32, @intCast(text.len)), out.items[out.items.len - 1].to);
        for (out.items, 0..) |l, i| {
            const row = text[l.from..l.to];
            try testing.expect(std.mem.indexOfScalar(u8, row, '\n') == null);
            try testing.expect(std.unicode.utf8ValidateSlice(row));
            if (i + 1 < out.items.len) {
                const next = out.items[i + 1].from;
                const hard = l.to < text.len and text[l.to] == '\n';
                try testing.expectEqual(if (hard) l.to + 1 else l.to, next);
            }
            // Trailing spaces hang; what they hang from fits, unless it is a
            // single character wider than the room.
            var trimmed = row.len;
            while (trimmed > 0 and row[trimmed - 1] == ' ') trimmed -= 1;
            const chars = std.unicode.utf8CountCodepoints(row[0..trimmed]) catch unreachable;
            if (chars > 1) try testing.expect(ten.width(row[0..trimmed]) <= room);
        }
    }
}

test "a caret at a soft seam is on the later row, and end stops short of it" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "hello world", 70, 0);
    defer a.deinit(testing.allocator);

    try testing.expectEqual(@as(u32, 0), a.lineOf(5));
    try testing.expectEqual(@as(u32, 1), a.lineOf(6));
    try testing.expectEqual(@as(u32, 1), a.lineOf(11));
    try testing.expectEqual(@as(u32, 5), a.lineEnd(0));
    try testing.expectEqual(@as(u32, 11), a.lineEnd(1));

    // At a newline the caret is on the row the newline ends.
    var store2: [8]u8 = undefined;
    var b = try areaOf(&store2, "a\nb", 100, 0);
    defer b.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), b.lineOf(1));
    try testing.expectEqual(@as(u32, 1), b.lineOf(2));
    try testing.expectEqual(@as(u32, 1), b.lineEnd(0));
}

test "home and end belong to the row on screen" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "hello world", 70, 8);
    defer a.deinit(testing.allocator);

    a.moveLineHome(false);
    try testing.expectEqual(@as(u32, 6), a.field.caret);
    a.moveLineEnd(false);
    try testing.expectEqual(@as(u32, 11), a.field.caret);

    a.field.moveTo(2, false);
    a.moveLineEnd(false);
    try testing.expectEqual(@as(u32, 5), a.field.caret);
    a.moveLineEnd(true);
    a.moveLineHome(true);
    try testing.expectEqual(@as(u32, 0), a.field.caret);
    try testing.expectEqual(@as(u32, 5), a.field.anchor);
}

test "up and down keep the column through a short row" {
    var store: [64]u8 = undefined;
    // Four along "abcdef", a blank row, then another six.
    var a = try areaOf(&store, "abcdef\n\nabcdef", 200, 4);
    defer a.deinit(testing.allocator);

    a.moveVertical(true, false, ten);
    try testing.expectEqual(@as(u32, 7), a.field.caret);
    a.moveVertical(true, false, ten);
    // Not at the start of the row: the column the run began in.
    try testing.expectEqual(@as(u32, 12), a.field.caret);

    a.moveVertical(false, false, ten);
    a.moveVertical(false, false, ten);
    try testing.expectEqual(@as(u32, 4), a.field.caret);

    // Past the first row is its start, and past the last is the end.
    a.moveVertical(false, false, ten);
    try testing.expectEqual(@as(u32, 0), a.field.caret);
    a.moveVertical(true, false, ten);
    a.moveVertical(true, false, ten);
    a.moveVertical(true, false, ten);
    try testing.expectEqual(@as(u32, 14), a.field.caret);
}

test "typing ends a run of up and down, and so does any other motion" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "abcdef\n\nabcdef", 200, 4);
    defer a.deinit(testing.allocator);

    a.moveVertical(true, false, ten);
    try testing.expect(a.field.goal >= 0);
    a.field.moveRight(false);
    try testing.expect(a.field.goal < 0);

    a.moveVertical(false, false, ten);
    try testing.expect(a.field.goal >= 0);
    _ = a.field.insert("x");
    try testing.expect(a.field.goal < 0);
}

test "shift with up and down selects across rows" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "ab\ncd", 100, 1);
    defer a.deinit(testing.allocator);

    a.moveVertical(true, true, ten);
    try testing.expectEqualSlices(u32, &.{ 1, 4 }, &a.field.selection());
}

test "a selection over several rows is a span on each, and a blank row shows" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "ab\ncd", 100, 0);
    defer a.deinit(testing.allocator);
    a.field.moveTo(1, false);
    a.field.moveTo(4, true);

    const first = a.selectedOn(0, ten, 5).?;
    const second = a.selectedOn(1, ten, 5).?;
    // The first row from after the a, and the newline as a stub.
    try testing.expectEqualSlices(f32, &.{ 10, 25 }, &first);
    try testing.expectEqualSlices(f32, &.{ 0, 10 }, &second);

    var store2: [8]u8 = undefined;
    var b = try areaOf(&store2, "a\n\nb", 100, 0);
    defer b.deinit(testing.allocator);
    b.field.selectAll();
    try testing.expectEqualSlices(f32, &.{ 0, 5 }, &b.selectedOn(1, ten, 5).?);

    b.field.moveTo(0, false);
    try testing.expect(b.selectedOn(1, ten, 5) == null);
}

test "a point finds the row under it, scrolled or not, and the character in it" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "hello world", 70, 0);
    defer a.deinit(testing.allocator);

    // The second row, past the middle of its third character.
    try testing.expectEqual(@as(u32, 8), a.indexAt(24, 25, 20, ten));
    try testing.expectEqual(@as(u32, 1), a.indexAt(6, -30, 20, ten));
    try testing.expectEqual(@as(u32, 11), a.indexAt(900, 900, 20, ten));

    a.scroll = 20;
    try testing.expectEqual(@as(u32, 6), a.indexAt(2, 5, 20, ten));
}

test "rows are made again only when something they came from has moved" {
    var store: [64]u8 = undefined;
    var a = try areaOf(&store, "hello world", 70, 0);
    defer a.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), a.lines.items.len);

    // A stale answer is kept while nothing changes, and a changed width or
    // text gets a fresh one.
    try a.rebreak(testing.allocator, 70, 14, ten);
    try testing.expectEqual(@as(usize, 2), a.lines.items.len);
    try a.rebreak(testing.allocator, 200, 14, ten);
    try testing.expectEqual(@as(usize, 1), a.lines.items.len);
    _ = a.field.insert("\nx");
    try a.rebreak(testing.allocator, 200, 14, ten);
    try testing.expectEqual(@as(usize, 2), a.lines.items.len);
}

// -- the area, with a UI but no font and no window ----------------------------

/// One frame with a 120 by 60 area in it: at the default size, fifteen
/// characters to a row and two and a bit rows high.
fn areaFrame(ui: *UI, a: *Area, in: input.Input) !Result {
    try ui.begin(.fromRect(0, 0, 120, 60), in);
    const r = try textArea(ui, testing.allocator, "q", a, .{});
    ui.end();
    return r;
}

test "enter makes a new line and ctrl-enter submits" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var a: Area = .{ .field = .init(&store) };
    defer a.deinit(testing.allocator);

    _ = try areaFrame(&ui, &a, .{});
    focusIt(&ui);

    var typed = [_]input.Event{
        .{ .text = "ab" },
        .{ .key_down = .{ .code = .enter } },
        .{ .text = "c" },
    };
    const r = try areaFrame(&ui, &a, .{ .events = &typed });
    try testing.expectEqualStrings("ab\nc", a.field.slice());
    try testing.expect(r.edited and !r.submitted);

    var chord = [_]input.Event{.{ .key_down = .{ .code = .enter, .modifiers = .{ .ctrl = true } } }};
    const sent = try areaFrame(&ui, &a, .{ .events = &chord });
    try testing.expect(sent.submitted and !sent.edited);
    try testing.expectEqualStrings("ab\nc", a.field.slice());

    var escape = pressing(.escape);
    const off = try areaFrame(&ui, &a, .{ .events = &escape });
    try testing.expect(off.cancelled);
}

test "text wraps at the box, and a row is a box" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [128]u8 = undefined;
    var a: Area = .{ .field = .init(&store) };
    defer a.deinit(testing.allocator);
    a.field.set("aaaa bbbb cccc dddd eeee");

    // The first frame has no width to wrap at; the second does.
    _ = try areaFrame(&ui, &a, .{});
    _ = try areaFrame(&ui, &a, .{});
    try testing.expectEqual(@as(usize, 2), a.lines.items.len);

    const make = @import("../key.zig").make;
    const field_key = make(ui.root.key, "q");
    const first = ui.find(make(field_key, "r0")).?;
    const second = ui.find(make(field_key, "r1")).?;
    try testing.expectEqualStrings("aaaa bbbb cccc ", first.text);
    try testing.expectEqualStrings("dddd eeee", second.text);
    try testing.expect(second.rect.min_y > first.rect.min_y);
}

test "up moves to the row above at the same column" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var a: Area = .{ .field = .init(&store) };
    defer a.deinit(testing.allocator);
    a.field.set("abcd\nef");

    _ = try areaFrame(&ui, &a, .{});
    _ = try areaFrame(&ui, &a, .{});
    focusIt(&ui);

    // At the end of "ef", two along; the row above has four.
    var up = pressing(.up);
    _ = try areaFrame(&ui, &a, .{ .events = &up });
    try testing.expectEqual(@as(u32, 2), a.field.caret);
}

/// Whether a box was built this frame. A box that was not is kept for a few
/// frames in case it comes back, and `find` will still return it.
fn drawn(ui: *const UI, k: @import("../key.zig").Key) bool {
    const b = ui.find(k) orelse return false;
    return b.last_frame == ui.frame_index;
}

test "a long text scrolls to the caret, and only the rows in view are boxes" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [256]u8 = undefined;
    var a: Area = .{ .field = .init(&store) };
    defer a.deinit(testing.allocator);

    var text: [80]u8 = undefined;
    for (0..40) |i| {
        text[i * 2] = 'a' + @as(u8, @intCast(i % 26));
        text[i * 2 + 1] = '\n';
    }
    a.field.set(&text);

    _ = try areaFrame(&ui, &a, .{});
    _ = try areaFrame(&ui, &a, .{});
    try testing.expect(a.scroll > 0);

    const make = @import("../key.zig").make;
    const field_key = make(ui.root.key, "q");
    try testing.expect(!drawn(&ui, make(field_key, "r0")));
    try testing.expect(drawn(&ui, make(field_key, "r39")));

    focusIt(&ui);
    var top = [_]input.Event{.{ .key_down = .{ .code = .home, .modifiers = .{ .ctrl = true } } }};
    _ = try areaFrame(&ui, &a, .{ .events = &top });
    _ = try areaFrame(&ui, &a, .{});
    try testing.expectEqual(@as(f32, 0), a.scroll);
    try testing.expect(drawn(&ui, make(field_key, "r0")));
    try testing.expect(!drawn(&ui, make(field_key, "r39")));
}

test "a press in the second row puts the caret there" {
    var ui: UI = .init(testing.allocator, UI.fixed_metrics);
    defer ui.deinit();
    var store: [64]u8 = undefined;
    var a: Area = .{ .field = .init(&store) };
    defer a.deinit(testing.allocator);
    a.field.set("abcd\nefgh");

    // Seven pixels a character, sixteen and eight tenths a row, a pad in:
    // the second row's third character is nearest here.
    const at: @import("../../gelgja/geom.zig").Point = .{ .x = 6 + 17, .y = 6 + 16.8 + 8 };
    _ = try areaFrame(&ui, &a, .{ .mouse = at });
    _ = try areaFrame(&ui, &a, .{ .mouse = at });
    _ = try areaFrame(&ui, &a, .{ .mouse = at, .buttons = .{ .left = true } });
    try testing.expectEqual(@as(u32, 7), a.field.caret);
}
