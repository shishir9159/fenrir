//! The canvas pane: a document's comments as cards on a plane, drawn beside
//! the page they are about.
//!
//! The model is `hlidskjalf.Canvas`; this file is what the reader does with
//! it -- gives every comment a card, draws the cards that are in view, and
//! turns the pointer and the scroll and zoom keys into a camera and a drag.
//!
//! ## What is drawn, and when it is worked out
//!
//! Only the cards the pane shows get a box (`Canvas.visible`), as `list.zig`
//! culls rows. What is worked out on change and held, not per frame:
//!
//!   * a card for every comment, and which comment each card is (`sync`);
//!   * where each card's text breaks into lines (`wrap`), measured at one
//!     nominal size in canvas points. The breaks are therefore the same at
//!     every zoom, and zooming re-places glyphs and re-breaks nothing.
//!
//! Per frame, a visible card places its lines' glyphs at the zoomed size into
//! a list the session keeps (`State.glyphs`), cleared and reused. Below
//! about six pixels a line is a grey bar instead of glyphs.
//!
//! ## Focus
//!
//! The canvas can have the focus, but `Layout.current` stays the document it
//! is the canvas of, so everything that asks "which document" -- the status
//! bar, the title, a plugin -- goes on meaning it. What the focus changes is
//! where the scroll, zoom and fit commands go: to the camera. **A click, or
//! a drag of a card, never scrolls the page**; that is the author's rule,
//! and following a card to its anchor is a command of its own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fenrir = @import("fenrir");

const Session = @import("Session.zig");
const chrome_mod = @import("../chrome.zig");
const marks = @import("marks.zig");

const gelgja = fenrir.gelgja;
const hlidskjalf = fenrir.hlidskjalf;
const lyngvi = fenrir.lyngvi;
const thviti = fenrir.thviti;
const tyr = fenrir.tyr;

const field_mod = thviti.widgets.field;
const Area = field_mod.Area;

const Bounds = gelgja.Bounds;
const Point = gelgja.Point;
const Buffer = hlidskjalf.Buffer;
const Canvas = hlidskjalf.Canvas;
const DrawList = fenrir.gleipnir.DrawList;
const Fonts = tyr.Fonts;
const Name = hlidskjalf.pagedata.Name;

/// A card's text is set at this size in canvas points, and its edge is this
/// far from it.
const text_size: f32 = 13;
const pad: f32 = 8;
/// Smaller than this and a line is a bar: the glyphs would be unreadable
/// and cost an instance each.
const legible: f32 = 6;
/// A comment longer than this many lines shows its first. The card is a
/// fixed size and clips the rest; a thousand-line comment costs a thousand
/// breaks and nothing more is ever shown of it.
const max_lines = 64;

/// What the pane was last worked out from. Any difference redoes it.
const Seen = struct {
    buffer: u32 = std.math.maxInt(u32),
    marks: u64 = 0,
    canvas: u64 = 0,
    /// The glyph atlas the line breaks were measured against; a new one
    /// means the font may have changed under them.
    atlas: u32 = 0,
    chrome: bool = false,
};

/// A line of a card's text: a run of its bytes.
const Line = struct { from: u32, to: u32 };
/// The lines of one card, in `State.lines`.
const Laid = struct { first: u32 = 0, count: u32 = 0 };

/// A card in a drag, held by where on it the pointer took hold, so that it
/// stays under the pointer however far the camera has moved since.
const Grab = struct { card: u32, dx: f32, dy: f32 };

/// A press, for a second one to answer: when, where, and which card it took.
const Press = struct { at: f32, point: Point, card: u32 };

/// Two presses on one card this close in time and place are a double-click.
const double_time: f32 = 0.4;
const double_reach: f32 = 5;

/// The most a card's comment can be while it is edited here. A comment longer
/// than this is not opened: the field would cut it, and keeping the cut would
/// lose the rest.
pub const edit_max = 4096;

/// The comment a card's field is writing, by its key (which survives the marks
/// moving about) and the card it sits on.
const Editing = struct { key: u64, card: u32 };

/// How a card's field ended: `keep` is ctrl-enter, or the keyboard leaving
/// the field; `drop` is escape.
pub const Ended = enum { keep, drop };

/// The least the field is, on screen, however small the card has been zoomed:
/// a field the size of a card at a tenth is a field nobody can type in.
const edit_min_w: f32 = 220;
const edit_min_h: f32 = 96;

pub const State = struct {
    /// The cards in view, in drawing order. Cleared and refilled each frame.
    visible: std.ArrayList(u32) = .empty,
    glyphs: std.ArrayList(Fonts.Placed) = .empty,
    lines: std.ArrayList(Line) = .empty,
    /// A card at a time, by index.
    laid: std.ArrayList(Laid) = .empty,
    /// The comment each card is, by index into the marks' comments, or null
    /// for a card whose comment this document does not have.
    comment_of: std.ArrayList(?u32) = .empty,
    seen: Seen = .{},

    grab: ?Grab = null,
    /// Where the pointer was last frame, while the middle button pans.
    panning: ?Point = null,
    was_down: bool = false,
    was_middle: bool = false,

    /// Seconds, summed from the frames' `dt`, for telling a double-click from
    /// two clicks. The platform layer gives no time of its own.
    clock: f32 = 0,
    last_press: ?Press = null,
    /// `:canvas follow`: the camera goes to the card of the comment `]c`
    /// takes in the document. `followed` is the last it went for.
    follow: bool = false,
    followed: u64 = 0,

    /// The card being written, and the field it is written in. `area.field`
    /// points into `edit_buf` and is re-aimed every frame, so the struct
    /// survives being copied -- as `find.State.field` is.
    editing: ?Editing = null,
    area: Area = .{ .field = .{ .bytes = &.{} } },
    edit_buf: [edit_max]u8 = undefined,
    /// The card's rectangle in the pane as last drawn, and the pane's: where
    /// the field goes. Empty when the card was not drawn.
    edit_at: Bounds = .empty,
    pane_at: Bounds = .empty,
    /// The field has just appeared and wants the keyboard.
    focus_next: bool = false,
    /// The field had the keyboard when it was last built. The question "is
    /// this keystroke the reader's" is asked before the box tree exists, so
    /// it is last frame's answer, as `find.State.typing` is.
    typing: bool = false,

    pub fn deinit(st: *State, gpa: Allocator) void {
        st.area.deinit(gpa);
        st.visible.deinit(gpa);
        st.glyphs.deinit(gpa);
        st.lines.deinit(gpa);
        st.laid.deinit(gpa);
        st.comment_of.deinit(gpa);
    }
};

// -- cards for comments ---------------------------------------------------------

/// How the canvas names a comment: by its `/NM`, the same way the page data
/// does. Null for a comment with no name to hold it by, which has nothing
/// to be written under.
fn nameOf(b: *const Buffer, n: u64) ?Name {
    if (b.marks.spelling(n)) |spelled| return if (spelled.len == 0) null else .{ .other = spelled };
    return .{ .fenrir = n };
}

/// Gives every comment a card, and finds which comment each card is. A
/// comment whose card is off the canvas keeps its place; one with no card
/// is put where the placement rule says.
///
/// Cards for comments that have gone are kept, as stubs: the annotation
/// may come back, and only `:canvas prune` removes a card.
fn sync(s: *Session, b: *Buffer, index: u32) *Canvas {
    const c = b.canvasOf(s.gpa);
    const st = &s.canvas;
    const at = if (s.chrome) |ch| ch.fonts.atlas.generation else 0;
    const want: Seen = .{
        .buffer = index,
        .marks = b.marks.revision,
        .canvas = c.revision,
        .atlas = at,
        .chrome = s.chrome != null,
    };
    if (std.meta.eql(st.seen, want)) return c;

    st.comment_of.clearRetainingCapacity();
    for (b.marks.comments.items, 0..) |cm, ci| {
        const name = nameOf(b, cm.name) orelse continue;
        const first = b.marks.firstLine(s.gpa, cm.anchor) orelse continue;
        const page = b.marks.items()[first].page;
        const k = c.add(page, name) catch continue;
        if (st.comment_of.items.len <= k) {
            st.comment_of.appendNTimes(s.gpa, null, k + 1 - st.comment_of.items.len) catch continue;
        }
        st.comment_of.items[k] = @intCast(ci);
    }
    st.comment_of.appendNTimes(s.gpa, null, c.cards.items.len -| st.comment_of.items.len) catch {};

    wrap(s, b, c);
    // After `add` has had its say: a card made above moved the revision.
    st.seen = want;
    st.seen.canvas = c.revision;
    return c;
}

/// Breaks every card's text into lines that fit it.
fn wrap(s: *Session, b: *const Buffer, c: *const Canvas) void {
    const st = &s.canvas;
    st.lines.clearRetainingCapacity();
    st.laid.clearRetainingCapacity();
    const ch = s.chrome orelse return;
    const fonts = &ch.fonts;
    const space = fonts.measure(ch.face, text_size, " ") catch text_size / 4;

    for (c.cards.items, 0..) |card, i| {
        const first: u32 = @intCast(st.lines.items.len);
        defer st.laid.append(s.gpa, .{ .first = first, .count = @as(u32, @intCast(st.lines.items.len)) - first }) catch {};
        const ci = if (i < st.comment_of.items.len) st.comment_of.items[i] else null;
        const text = if (ci) |k| b.marks.comments.items[k].text else continue;
        const room = @as(f32, @floatFromInt(card.width())) - 2 * pad;

        var paragraph_from: usize = 0;
        while (paragraph_from <= text.len) {
            const paragraph_to = std.mem.indexOfScalarPos(u8, text, paragraph_from, '\n') orelse text.len;
            breakLines(s, fonts, ch.face, text, paragraph_from, paragraph_to, room, space);
            if (st.lines.items.len - first >= max_lines) break;
            paragraph_from = paragraph_to + 1;
        }
    }
}

/// One paragraph, greedily: words go on a line until the next would not fit.
/// A word wider than the card is a line of its own, and the card clips it.
fn breakLines(s: *Session, fonts: *Fonts, face: Fonts.FontId, text: []const u8, from: usize, to: usize, room: f32, space: f32) void {
    const st = &s.canvas;
    var line_from = from;
    var line_to = from;
    var used: f32 = 0;
    var at = from;
    while (at < to) {
        while (at < to and text[at] == ' ') at += 1;
        const word_from = at;
        while (at < to and text[at] != ' ') at += 1;
        if (at == word_from) break;
        const w = fonts.measure(face, text_size, text[word_from..at]) catch 0;
        const need = if (line_to == line_from) w else used + space + w;
        if (need > room and line_to != line_from) {
            st.lines.append(s.gpa, .{ .from = @intCast(line_from), .to = @intCast(line_to) }) catch return;
            line_from = word_from;
            used = w;
        } else {
            if (line_to == line_from) line_from = word_from;
            used = need;
        }
        line_to = at;
    }
    // An empty paragraph is a blank line, which is how a comment shows its
    // gaps.
    st.lines.append(s.gpa, .{ .from = @intCast(line_from), .to = @intCast(line_to) }) catch {};
}

// -- drawing it -------------------------------------------------------------------

/// The canvas of buffer `index`, in `rect`.
pub fn draw(s: *Session, rect: Bounds, index: u32, over: *DrawList) !void {
    const b = s.buffer(index);
    const c = sync(s, b, index);
    const st = &s.canvas;
    const t = s.theme;
    try over.fill(rect, t.ground);
    if (!c.framed and c.shown() != 0) c.fit(rect);

    if (st.follow) follow(s, b, c, rect);
    try c.visible(s.gpa, rect, &st.visible);
    st.pane_at = rect;
    st.edit_at = .empty;
    try leadersUnder(s, b, c, rect, index, over);
    const ch = s.chrome;
    const px = text_size * c.camera.zoom;
    const metrics: ?Fonts.Metrics = if (ch) |k| k.fonts.metrics(k.face, px) else null;

    for (st.visible.items) |i| {
        const card = c.cards.items[i];
        const box = card.box();
        const lo = c.camera.toScreen(rect, .{ .x = box.min_x, .y = box.min_y });
        const hi = c.camera.toScreen(rect, .{ .x = box.max_x, .y = box.max_y });
        const at: Bounds = .fromRect(lo.x, lo.y, hi.x, hi.y);
        const radius = @min(6 * c.camera.zoom, 12);
        try over.rounded(at, .all(radius), t.panel);
        const chosen = c.selected != null and c.selected.? == i;
        if (chosen) {
            try over.border(at, .all(radius), 2, t.accent);
        } else {
            try over.border(at, .all(radius), 1, t.border);
        }
        // The field is built over this card, and draws its text itself.
        if (st.editing) |e| {
            if (e.card == i) {
                st.edit_at = at;
                continue;
            }
        }

        const known = i < st.comment_of.items.len and st.comment_of.items[i] != null;
        const k = ch orelse continue;
        if (k.atlas == 0) continue;
        const m = metrics.?;
        const left = at.min_x + pad * c.camera.zoom;
        over.pushClip(.fromRect(at.min_x + 1, at.min_y + 1, at.max_x - 1, at.max_y - 1));
        defer over.popClip();

        if (!known) {
            // A stub: the comment is not in this document, and the card
            // says so rather than vanishing.
            try placeLine(s, k, px, "comment not found", left, at.min_y + pad * c.camera.zoom + m.ascent, t.text_dim, over);
            continue;
        }
        const laid = if (i < st.laid.items.len) st.laid.items[i] else Laid{};
        const comment = s.buffer(index).marks.comments.items[st.comment_of.items[i].?].text;
        var row: u32 = 0;
        while (row < laid.count) : (row += 1) {
            const line = st.lines.items[laid.first + row];
            const base = at.min_y + pad * c.camera.zoom + m.ascent + @as(f32, @floatFromInt(row)) * m.lineHeight();
            if (base - m.ascent > at.max_y) break;
            const words = comment[line.from..line.to];
            if (words.len == 0) continue;
            if (px < legible) {
                const w = @as(f32, @floatFromInt(words.len)) * px * 0.5;
                try over.fill(.fromRect(left, base - px * 0.6, left + w, base - px * 0.1), .{ .r = t.text_dim.r, .g = t.text_dim.g, .b = t.text_dim.b, .a = 0.5 });
                continue;
            }
            try placeLine(s, k, px, words, left, base, t.text, over);
        }
    }
}

fn placeLine(s: *Session, ch: anytype, px: f32, text: []const u8, x: f32, baseline: f32, color: gelgja.Color, over: *DrawList) !void {
    const st = &s.canvas;
    st.glyphs.clearRetainingCapacity();
    _ = ch.fonts.layout(ch.face, px, text, .{ .x = x, .y = baseline }, &st.glyphs) catch return;
    for (st.glyphs.items) |g| try over.glyph(g.dst, ch.atlas, g.src, color);
}

// -- leader lines, and following either way -------------------------------------

/// Four lanes for the vertical runs, so that cards whose anchors are close do
/// not share one line and read as one.
const lanes = 4;
const lane_gap: f32 = 4;
/// How far into the pane the vertical runs keep from its edge, to the first
/// lane.
const lane_inset: f32 = 6;
/// A lead's end at the page edge: a square this wide, so the line ends in
/// something that says where it is looking.
const dot: f32 = 5;

/// A document window drawn beside a canvas, and which side of it.
const Beside = struct { view: *hlidskjalf.View, left: bool };

/// The first document window onto buffer `index` that sits beside the canvas
/// pane `pane` and not above or below it: an elbow out of a card's side has
/// nowhere to go otherwise, and a canvas with no document draws no leaders.
fn besideDoc(s: *Session, index: u32, pane: Bounds) ?Beside {
    const lay = s.layout();
    for (s.order.items) |leaf| {
        const v = lay.viewAt(lay.nodes.items[leaf].pane.view() orelse continue);
        if (v.buffer != index) continue;
        if (v.rect.max_x <= pane.min_x + 1) return .{ .view = v, .left = true };
        if (v.rect.min_x >= pane.max_x - 1) return .{ .view = v, .left = false };
    }
    return null;
}

/// Where one card's leader goes, in window pixels.
const Lead = struct {
    /// Out of the card's near edge, at its middle height.
    edge: f32,
    cy: f32,
    /// The vertical run's x, in the gutter on the canvas's side of the divider.
    run: f32,
    /// The anchor's line, and the page's edge it ends at.
    ay: f32,
    end: f32,
    chosen: bool,
};

/// The leader for visible card `i` -- the `n`th of those in view, for its lane
/// -- or null when it has none: a stub, an anchor on a page not in view or
/// scrolled off the window.
fn leadOf(s: *Session, b: *Buffer, c: *const Canvas, pane: Bounds, beside: Beside, i: u32, n: usize) ?Lead {
    const st = &s.canvas;
    const v = beside.view;
    const ci = (if (i < st.comment_of.items.len) st.comment_of.items[i] else null) orelse return null;
    const comment = b.marks.comments.items[ci];
    const line = b.marks.firstLine(s.gpa, comment.anchor) orelse return null;
    const mark = b.marks.items()[line];
    const range = v.visiblePages();
    if (mark.page < range.first or mark.page >= range.end) return null;

    const at = v.windowBox(mark.page, mark.box);
    const ay = (at.min_y + at.max_y) / 2;
    if (ay < v.rect.min_y or ay > v.rect.max_y) return null;

    const box = c.cards.items[i].box();
    const lo = c.camera.toScreen(pane, .{ .x = box.min_x, .y = box.min_y });
    const hi = c.camera.toScreen(pane, .{ .x = box.max_x, .y = box.max_y });
    const page = v.pageRect(mark.page);
    const lane: f32 = @floatFromInt(n % lanes);
    return .{
        .edge = if (beside.left) lo.x else hi.x,
        .cy = (lo.y + hi.y) / 2,
        .run = if (beside.left) pane.min_x + lane_inset + lane * lane_gap else pane.max_x - lane_inset - lane * lane_gap,
        .ay = ay,
        .end = if (beside.left) @min(page.max_x, v.rect.max_x - 1) else @max(page.min_x, v.rect.min_x + 1),
        .chosen = c.selected != null and c.selected.? == i,
    };
}

fn leadColors(s: *const Session, chosen: bool) struct { color: gelgja.Color, thick: f32 } {
    if (chosen) return .{ .color = .{ .r = s.accent.r, .g = s.accent.g, .b = s.accent.b, .a = 0.9 }, .thick = 2 };
    const d = s.theme.text_dim;
    return .{ .color = .{ .r = d.r, .g = d.g, .b = d.b, .a = 0.7 }, .thick = 1 };
}

/// A leader line for each card in view whose anchor is on screen in a
/// document window beside the canvas: out of the card's near edge, along to
/// the gutter, up or down to the anchor's line, and across to the page's edge
/// -- three rectangles and a dot, as the elbow lines of the next phase are,
/// because the instance pipeline does not rotate.
///
/// **It stops at the page's edge and does not run to the words.** A line to
/// the anchor's end crosses the rest of that line of text and reads as a
/// strike-through; the anchor is already marked, and the dot says which line.
///
/// It is drawn in two parts. This is the card's side: the run out of the card
/// and the vertical, drawn *before* the cards so that a card in the way hides
/// it -- a leader across the text of the card beside its own was the first
/// thing seen of this. `leaders` is the rest, over both panes.
fn leadersUnder(s: *Session, b: *Buffer, c: *const Canvas, pane: Bounds, index: u32, over: *DrawList) !void {
    const beside = besideDoc(s, index, pane) orelse return;
    for (s.canvas.visible.items, 0..) |i, n| {
        const lead = leadOf(s, b, c, pane, beside, i, n) orelse continue;
        const look = leadColors(s, lead.chosen);
        try hrun(over, lead.edge, lead.run, lead.cy, look.thick, look.color);
        try vrun(over, lead.run, lead.cy, lead.ay, look.thick, look.color);
    }
}

/// The other part of a leader line: from the gutter across the divider to the
/// page's edge, and the dot. After both panes, so it is over the document as
/// well as the canvas.
pub fn leaders(s: *Session, canvas_node: u32, over: *DrawList) !void {
    const lay = s.layout();
    const pane = lay.nodes.items[canvas_node];
    const index = pane.pane.canvas;
    const beside = besideDoc(s, index, pane.rect) orelse return;
    const b = s.buffer(index);
    const c = b.canvasOf(s.gpa);

    over.pushClip(pane.rect.unionWith(beside.view.rect));
    defer over.popClip();
    for (s.canvas.visible.items, 0..) |i, n| {
        const lead = leadOf(s, b, c, pane.rect, beside, i, n) orelse continue;
        const look = leadColors(s, lead.chosen);
        try hrun(over, lead.run, lead.end, lead.ay, look.thick, look.color);
        const x = @round(lead.end - dot / 2);
        const y = @round(lead.ay - dot / 2);
        try over.fill(.fromRect(x, y, x + dot, y + dot), look.color);
    }
}

/// A horizontal run of `thick` pixels from `x0` to `x1`, in either order.
///
/// On whole pixels: a one-pixel line at a half coordinate is two pixels at
/// half the coverage, and on the pane's dark ground that was a line nobody
/// could see.
fn hrun(over: *DrawList, x0: f32, x1: f32, y: f32, thick: f32, color: gelgja.Color) !void {
    const top = @round(y - thick / 2);
    try over.fill(.fromRect(@round(@min(x0, x1)), top, @round(@max(x0, x1)) + thick, top + thick), color);
}

fn vrun(over: *DrawList, x: f32, y0: f32, y1: f32, thick: f32, color: gelgja.Color) !void {
    const left = @round(x - thick / 2);
    try over.fill(.fromRect(left, @round(@min(y0, y1)), left + thick, @round(@max(y0, y1)) + thick), color);
}

/// With `:canvas follow` on, the camera goes to the card of the comment `]c`
/// last took in the document. Once per comment, so that panning the canvas by
/// hand is not undone by the next frame; and a *reveal*, not a recentre: a
/// card already in view stays where it is and is only selected.
fn follow(s: *Session, b: *const Buffer, c: *Canvas, view: Bounds) void {
    const st = &s.canvas;
    const ci = marks.focusedComment(s) orelse return;
    const key = b.marks.comments.items[ci].key;
    if (st.followed == key) return;
    st.followed = key;
    for (st.comment_of.items, 0..) |k, card| {
        if (k == null or k.? != ci) continue;
        if (c.cards.items[card].off) return;
        c.select(@intCast(card));
        c.reveal(view, @intCast(card));
        return;
    }
}

/// Whether a press on card `k` at `at` answers the last: the same card, soon
/// enough, and not far off.
fn doubled(st: *const State, k: u32, at: Point) bool {
    const last = st.last_press orelse return false;
    if (last.card != k or st.clock - last.at > double_time) return false;
    return @abs(at.x - last.point.x) <= double_reach and @abs(at.y - last.point.y) <= double_reach;
}

// -- the pointer ----------------------------------------------------------------

/// A press on a card selects it and a drag moves it; the middle button pans.
/// True when the gesture is the canvas's, and nothing below should see it.
///
/// **Neither selects nor scrolls the page.** A click on a card has no effect
/// on the document's view, and the author asked for it that way: reading
/// the cards must not move the page out from under the reader. Going to the
/// anchor is `o`, and a double-click.
pub fn pointer(s: *Session, in: lyngvi.Input, down: bool) bool {
    const st = &s.canvas;
    const node = s.layout().canvasLeaf() orelse {
        st.grab = null;
        st.panning = null;
        return false;
    };
    const rect = s.layout().nodes.items[node].rect;
    const index = s.layout().nodes.items[node].pane.canvas;
    const c = s.buffer(index).canvasOf(s.gpa);
    const middle = in.buttons.middle;
    st.clock += in.dt;
    defer {
        st.was_down = down;
        st.was_middle = middle;
    }

    if (st.grab) |g| {
        if (down) {
            const at = c.camera.toCanvas(rect, in.mouse);
            c.moveTo(g.card, at.x - g.dx, at.y - g.dy);
        } else st.grab = null;
        s.view().was_down = down;
        return true;
    }
    if (st.panning) |last| {
        if (middle) {
            c.pan(in.mouse.x - last.x, in.mouse.y - last.y);
            st.panning = in.mouse;
        } else st.panning = null;
        return true;
    }

    if (!rect.contains(in.mouse)) return false;
    if (middle and !st.was_middle) {
        st.panning = in.mouse;
        _ = s.layout().focusAt(in.mouse);
        return true;
    }
    if (down and !st.was_down) {
        calm(s);
        _ = s.layout().focusAt(in.mouse);
        s.drag = null;
        const hit = c.hit(rect, in.mouse);
        c.select(hit);
        // A double-click goes to the anchor, as `o` does, and is the other
        // way in the author asked for; a single click never scrolls the page.
        const twice = if (hit) |k| doubled(st, k, in.mouse) else false;
        st.last_press = if (hit != null and !twice) .{ .at = st.clock, .point = in.mouse, .card = hit.? } else null;
        if (twice) gotoAnchor(s);
        if (hit) |k| {
            const at = c.camera.toCanvas(rect, in.mouse);
            const card = c.cards.items[k];
            st.grab = .{ .card = k, .dx = at.x - @as(f32, @floatFromInt(card.x)), .dy = at.y - @as(f32, @floatFromInt(card.y)) };
        }
        s.view().was_down = down;
        return true;
    }
    return false;
}

// -- the keys that mean the canvas when it has the focus ---------------------------

/// The canvas and its pane, when the canvas has the focus.
const Focused = struct { canvas: *Canvas, rect: Bounds };

fn focused(s: *Session) ?Focused {
    const index = s.layout().canvasFocused() orelse return null;
    const rect = s.layout().nodes.items[s.layout().focus].rect;
    return .{ .canvas = s.buffer(index).canvasOf(s.gpa), .rect = rect };
}

/// A scroll in pixels, which on the canvas is a pan.
pub fn scroll(s: *Session, pixels: f32) bool {
    const f = focused(s) orelse return false;
    f.canvas.pan(0, -pixels);
    return true;
}

pub fn scrollScreens(s: *Session, screens: f32) bool {
    const f = focused(s) orelse return false;
    return scroll(s, screens * (f.rect.max_y - f.rect.min_y) * 0.9);
}

/// A zoom, about the middle of the pane.
pub fn zoomBy(s: *Session, factor: f32) bool {
    const f = focused(s) orelse return false;
    f.canvas.zoomAt(f.rect, factor, .{ .x = (f.rect.min_x + f.rect.max_x) / 2, .y = (f.rect.min_y + f.rect.max_y) / 2 });
    return true;
}

/// `0`: every card in view.
pub fn fitAll(s: *Session) bool {
    const f = focused(s) orelse return false;
    f.canvas.fit(f.rect);
    return true;
}

/// Whether the canvas has the focus, for the keys that must then leave the
/// document alone.
pub fn hasFocus(s: *Session) bool {
    return s.layout().canvasFocused() != null;
}

/// `hjkl`: the selection goes to the nearest card that way.
pub fn select(s: *Session, side: Canvas.Side) void {
    const f = focused(s) orelse return;
    _ = f.canvas.selectToward(f.rect, side);
}

/// `HJKL`: the selected card, moved. Nothing selected, nothing moves, and
/// the status line says so rather than leaving a key pressed for nothing.
pub fn moveCard(s: *Session, side: Canvas.Side) void {
    const f = focused(s) orelse return;
    if (!f.canvas.nudgeSelected(f.rect, side)) s.say("no card selected -- hjkl select one", .{});
}

/// The card selected, and the comment it is, or null with the reason said.
fn selectedComment(s: *Session) ?struct { index: u32, card: u32, comment: u32 } {
    const index = s.layout().canvasFocused() orelse return null;
    const b = s.buffer(index);
    const c = sync(s, b, index);
    const card = c.selected orelse {
        s.say("no card selected -- hjkl select one", .{});
        return null;
    };
    const ci = if (card < s.canvas.comment_of.items.len) s.canvas.comment_of.items[card] else null;
    return .{ .index = index, .card = card, .comment = ci orelse {
        s.say("that comment is not in this document -- the card is a stub", .{});
        return null;
    } };
}

/// Enter: the comment on the selected card, written in a field over it that
/// takes several lines. Ctrl-enter keeps what was written and escape drops it;
/// the keyboard is the field's until then (`Session.interfaceHasInput`).
pub fn edit(s: *Session) void {
    const got = selectedComment(s) orelse return;
    const comment = s.buffer(got.index).marks.comments.items[got.comment];
    if (comment.text.len > edit_max) {
        s.say("that comment is longer than a card's field holds ({d} bytes) -- edit it from the page", .{edit_max});
        return;
    }
    const st = &s.canvas;
    st.area.field.bytes = &st.edit_buf;
    st.area.field.set(comment.text);
    st.area.scroll = 0;
    st.editing = .{ .key = comment.key, .card = got.card };
    st.typing = true;
    st.focus_next = true;
    const f = focused(s).?;
    f.canvas.reveal(f.rect, got.card);
    s.say("ctrl-enter keeps the comment, escape leaves it as it was", .{});
}

/// Where the field sits: over its card, and no smaller than a field can be
/// typed in, kept inside the pane. Falls back to the pane's middle for a
/// card that was not drawn, so a field never has the keyboard unseen.
fn fieldRect(st: *const State) Bounds {
    const pane = st.pane_at;
    var w: f32 = edit_min_w;
    var h: f32 = edit_min_h;
    var x: f32 = (pane.min_x + pane.max_x - w) / 2;
    var y: f32 = (pane.min_y + pane.max_y - h) / 2;
    if (!st.edit_at.isEmpty()) {
        w = @max(st.edit_at.width(), edit_min_w);
        h = @max(st.edit_at.height(), edit_min_h);
        x = st.edit_at.min_x;
        y = st.edit_at.min_y;
    }
    w = @min(w, @max(pane.width(), 1));
    h = @min(h, @max(pane.height(), 1));
    x = std.math.clamp(x, pane.min_x, @max(pane.max_x - w, pane.min_x));
    y = std.math.clamp(y, pane.min_y, @max(pane.max_y - h, pane.min_y));
    return .fromRect(x, y, x + w, y + h);
}

fn fieldKey(ui: *const thviti.UI) thviti.key.Key {
    return thviti.key.make(ui.root.key, "card");
}

/// Builds the field over the card being written, when there is one, and says
/// how it ended. After the bars and before the popups, which are over it.
pub fn editor(s: *Session, c: *chrome_mod.Chrome) !?Ended {
    const st = &s.canvas;
    if (st.editing == null) return null;
    // The pane went with the field in it: keep what was written rather than
    // leave the keyboard with a box nobody can see.
    if (s.layout().canvasLeaf() == null) return .keep;

    st.area.field.bytes = &st.edit_buf;
    const ui = &c.ui;
    const key = fieldKey(ui);
    if (st.focus_next) {
        st.focus_next = false;
        ui.setFocus(key);
    }

    const at = fieldRect(st);
    const zoom = if (s.layout().canvasFocused()) |i| s.buffer(i).canvasOf(s.gpa).camera.zoom else 1;
    ui.pushStyle(.{ .font = c.face, .font_size = std.math.clamp(text_size * zoom, 12, 24), .fg = c.theme.text, .bg = c.theme.panel });
    defer ui.popStyle();
    ui.next(.{
        .w = .px(at.width()),
        .h = .px(at.height()),
        .fixed_x = at.min_x,
        .fixed_y = at.min_y,
        .border_color = c.theme.accent,
        .flags = .{ .floating_x = true, .floating_y = true },
    });
    const r = try field_mod.textArea(ui, s.gpa, "card", &st.area, .{});

    st.typing = ui.focus == key and !r.submitted and !r.cancelled;
    if (r.cancelled) return .drop;
    if (r.submitted) return .keep;
    // The keyboard went somewhere else (a click, or tab): that is the
    // comment finished, as it is in any editor that edits in place.
    if (ui.focus != key) return .keep;
    return null;
}

/// The field is done. A kept comment is written the way the note bar writes
/// one, so it is one undo and one journal entry. **An emptied field is not a
/// deletion**: the note bar deletes a comment rubbed out, and a card's field
/// is the wrong place to do that by accident -- the author wants deleting to
/// stay edit mode's. Do not "unify" the two.
pub fn endEdit(s: *Session, how: Ended) void {
    const st = &s.canvas;
    const e = st.editing orelse return;
    st.editing = null;
    st.typing = false;
    st.edit_at = .empty;
    if (how == .drop) return;

    const b = s.buffer(s.view().buffer);
    const at = b.marks.commentIndex(e.key) orelse {
        s.say("that comment has gone from the document", .{});
        return;
    };
    const text = st.area.field.slice();
    if (std.mem.eql(u8, text, b.marks.comments.items[at].text)) return;
    if (text.len == 0) {
        s.say("a comment cannot be emptied from its card -- delete it in edit mode", .{});
        return;
    }
    s.note.clearRetainingCapacity();
    s.note.appendSlice(s.gpa, text) catch return;
    s.typing = .{ .comment = e.key };
    marks.commitNote(s);
}

/// `o`: the page, at the selected card's anchor. The canvas keeps the
/// focus, so the next `hjkl` and `o` read on down the cards without a
/// key to get back; and it is the one way the card scrolls the page.
pub fn gotoAnchor(s: *Session) void {
    const got = selectedComment(s) orelse return;
    const b = s.buffer(got.index);
    const anchor = b.marks.comments.items[got.comment].anchor;
    const line = b.marks.firstLine(s.gpa, anchor) orelse return;
    const mark = b.marks.items()[line];
    const v = s.view();
    if (mark.page >= v.pages.len) return;
    v.scrollToBox(mark.page, mark.box);
    s.dirty_title = true;
}

/// `x`: the selected card off the canvas. **Not a deletion**: the comment
/// is in the PDF still, and a card is a place to see it. Deleting the
/// comment is edit mode's; the status line says which this was, because
/// the key looks like the other.
pub fn takeOff(s: *Session) void {
    const f = focused(s) orelse return;
    const i = f.canvas.selected orelse {
        s.say("no card selected -- hjkl select one", .{});
        return;
    };
    f.canvas.setOff(i, true);
    s.say("took the card off the canvas -- the comment is still in the PDF (:canvas restore)", .{});
}

/// A fraction of the pane, scrolled: `<C-d>` and `<C-u>`.
pub fn scrollFraction(s: *Session, by: f32) bool {
    const f = focused(s) orelse return false;
    return scroll(s, by * (f.rect.max_y - f.rect.min_y));
}

// -- showing it -------------------------------------------------------------------

/// `gc`: the canvas beside the page. Shown and not focused, it takes the
/// focus; focused, it goes away. So the key is "go to the canvas" and a
/// second press is "come back".
pub fn toggle(s: *Session) void {
    const l = s.layout();
    if (l.canvasFocused() != null) {
        l.closeCanvas(s.gpa);
        return;
    }
    calm(s);
    if (l.focusCanvas()) return;
    show(s, false);
}

/// A selection, edit mode or the pen are the page's, and the pane they were
/// begun in is the one being left: the canvas takes the focus in normal
/// mode, as a window moved to does.
fn calm(s: *Session) void {
    if (s.keymap.mode == .normal) return;
    s.keymap.mode = .normal;
    _ = s.apply(.leave_mode);
}

/// The canvas on the left or the right of the window.
pub fn show(s: *Session, left: bool) void {
    const opened = s.layout().openCanvas(s.gpa, s.view().buffer, left) catch false;
    if (!opened) s.say("no room for the canvas", .{});
}

/// `:canvas [left|right|off|only|restore]`. Returns false for a word it does
/// not know.
pub fn command(s: *Session, args: []const u8) bool {
    if (args.len == 0) {
        toggle(s);
    } else if (std.mem.eql(u8, args, "left")) {
        show(s, true);
    } else if (std.mem.eql(u8, args, "right")) {
        show(s, false);
    } else if (std.mem.eql(u8, args, "off")) {
        s.layout().closeCanvas(s.gpa);
    } else if (std.mem.eql(u8, args, "follow")) {
        s.canvas.follow = !s.canvas.follow;
        s.canvas.followed = 0;
        s.say("the canvas {s} the comment ]c takes", .{if (s.canvas.follow) "follows" else "no longer follows"});
    } else if (std.mem.eql(u8, args, "restore")) {
        const n = s.buffer(s.view().buffer).canvasOf(s.gpa).restore();
        if (n == 0) s.say("no card was taken off", .{}) else s.say("{d} cards back on the canvas", .{n});
    } else if (std.mem.eql(u8, args, "only")) {
        if (s.layout().canvasLeaf() == null) show(s, false);
        if (s.layout().canvasLeaf() != null) {
            _ = s.layout().focusCanvas();
            s.layout().only(s.gpa);
        }
    } else {
        s.say(":canvas takes left, right, off, only, restore or follow", .{});
        return false;
    }
    return true;
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;
const fixtures = @import("fixtures.zig");
const closeSession = fixtures.closeSession;
const fakePages = fixtures.fakePages;
const sessionOf = fixtures.sessionOf;

/// An anchor on page `page` with a comment on it.
fn commented(s: *Session, page: u32, text: []const u8) !u64 {
    const b = s.buffer(0);
    const anchor = b.marks.newName();
    _ = try b.marks.add(s.gpa, .{ .page = page, .box = .fromRect(10, 10, 100, 24), .anchor = anchor }, false);
    _ = try b.marks.addComment(s.gpa, .{ .anchor = anchor, .text = text }, false);
    return anchor;
}

test "every comment gets a card, beside the last from its page, and none twice" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);

    _ = try commented(&s, 0, "first");
    _ = try commented(&s, 0, "second");
    _ = try commented(&s, 2, "other page");
    const c = sync(&s, s.buffer(0), 0);
    try testing.expectEqual(@as(usize, 3), c.cards.items.len);
    try testing.expectEqual(c.cards.items[0].y, c.cards.items[1].y);
    try testing.expect(c.cards.items[1].x > c.cards.items[0].x);
    // Each card is the comment it was made for.
    for (s.canvas.comment_of.items) |ci| try testing.expect(ci != null);

    // Nothing changed: nothing is made, and a later comment adds one card.
    _ = sync(&s, s.buffer(0), 0);
    try testing.expectEqual(@as(usize, 3), c.cards.items.len);
    _ = try commented(&s, 1, "late");
    _ = sync(&s, s.buffer(0), 0);
    try testing.expectEqual(@as(usize, 4), c.cards.items.len);
}

test "a card whose comment is gone stays, as a stub, and the others keep their comments" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);

    _ = try commented(&s, 0, "kept");
    const gone = try commented(&s, 0, "to be gone");
    const c = sync(&s, s.buffer(0), 0);
    const at = c.cards.items[1];
    _ = try s.buffer(0).marks.removeAnchor(gpa, gone);
    _ = sync(&s, s.buffer(0), 0);
    try testing.expectEqual(@as(usize, 2), c.cards.items.len);
    try testing.expectEqual(at.x, c.cards.items[1].x);
    try testing.expect(s.canvas.comment_of.items[0] != null);
    try testing.expect(s.canvas.comment_of.items[1] == null);
}

test "the canvas shows beside the page, and a click on a card never moves the page" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "a thought");

    s.view().scroll = 321;
    try testing.expect(s.apply(.none) == false);
    toggle(&s);
    try testing.expect(hasFocus(&s));
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;
    const c = sync(&s, s.buffer(0), 0);
    const where = c.camera.toScreen(rect, c.cards.items[0].centre());

    // Press on the card, drag it, let go.
    var in: lyngvi.Input = .{};
    in.mouse = where;
    in.buttons.left = true;
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(@as(?u32, 0), c.selected);
    const before = c.cards.items[0].x;
    in.mouse = .{ .x = where.x + 40, .y = where.y + 10 };
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(before + 40, c.cards.items[0].x);
    in.buttons.left = false;
    try testing.expect(pointer(&s, in, false));
    try testing.expect(s.canvas.grab == null);
    // The page stayed where it was.
    try testing.expectEqual(@as(f32, 321), s.view().scroll);

    // A press on nothing selects nothing.
    in.mouse = .{ .x = rect.min_x + 5, .y = rect.max_y - 5 };
    in.buttons.left = true;
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(@as(?u32, null), c.selected);
}

test "the middle button pans, and the scroll and zoom keys go to the camera while it has the focus" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    try testing.expect(!scroll(&s, 50));
    toggle(&s);
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;
    const c = s.buffer(0).canvasOf(gpa);

    var in: lyngvi.Input = .{};
    in.mouse = .{ .x = (rect.min_x + rect.max_x) / 2, .y = 300 };
    in.buttons.middle = true;
    try testing.expect(pointer(&s, in, false));
    in.mouse.x -= 30;
    in.mouse.y += 20;
    try testing.expect(pointer(&s, in, false));
    try testing.expectApproxEqAbs(@as(f32, 30), c.camera.x, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -20), c.camera.y, 1e-3);
    in.buttons.middle = false;
    try testing.expect(pointer(&s, in, false));
    try testing.expect(s.canvas.panning == null);

    const y = c.camera.y;
    try testing.expect(scroll(&s, 100));
    try testing.expectEqual(y + 100, c.camera.y);
    try testing.expect(zoomBy(&s, 2));
    try testing.expectEqual(@as(f32, 2), c.camera.zoom);
    try testing.expect(fitAll(&s));
    try testing.expectEqual(@as(f32, 1), c.camera.zoom);

    // Back on the page, none of it is the canvas's.
    toggle(&s);
    try testing.expect(!hasFocus(&s));
    try testing.expect(!scroll(&s, 50));
}

test ":canvas takes its words, and refuses the rest" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    try testing.expect(command(&s, "left"));
    try testing.expectEqual(@as(f32, 0), s.layout().nodes.items[s.layout().canvasLeaf().?].rect.min_x);
    try testing.expect(command(&s, "right"));
    try testing.expect(s.layout().nodes.items[s.layout().canvasLeaf().?].rect.min_x > 0);
    try testing.expect(command(&s, "only"));
    try testing.expectEqual(s.layout().root, s.layout().canvasLeaf().?);
    try testing.expect(command(&s, "off"));
    try testing.expectEqual(@as(?u32, null), s.layout().canvasLeaf());
    try testing.expect(!command(&s, "sideways"));
}

fn cardsOf(s: *Session) *Canvas {
    return s.buffer(0).canvasOf(s.gpa);
}

test "hjkl walk the cards, HJKL move one, x takes it off and :canvas restore brings it back" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "one");
    _ = try commented(&s, 0, "two");
    _ = try commented(&s, 0, "three");
    toggle(&s);
    _ = sync(&s, s.buffer(0), 0);
    const c = cardsOf(&s);

    // Keys, through the keymap and the commands they make.
    s.keymap.canvas = hasFocus(&s);
    try testing.expect(s.keymap.canvas);
    for (keys_of("l")) |cmd| _ = s.apply(cmd);
    try testing.expect(c.selected != null);
    const first = c.selected.?;
    for (keys_of("l")) |cmd| _ = s.apply(cmd);
    try testing.expect(c.selected.? != first);
    // Cards are in a row, so "down" from the middle one goes nowhere.
    const here = c.selected.?;
    for (keys_of("j")) |cmd| _ = s.apply(cmd);
    try testing.expectEqual(here, c.selected.?);

    const x = c.cards.items[here].x;
    for (keys_of("L")) |cmd| _ = s.apply(cmd);
    try testing.expect(c.cards.items[here].x > x);
    for (keys_of("H")) |cmd| _ = s.apply(cmd);
    try testing.expectEqual(x, c.cards.items[here].x);

    // x: off, and said to be only that.
    for (keys_of("x")) |cmd| _ = s.apply(cmd);
    try testing.expect(c.cards.items[here].off);
    try testing.expectEqual(@as(?u32, null), c.selected);
    try testing.expect(std.mem.indexOf(u8, s.status, "still in the PDF") != null);
    try testing.expect(command(&s, "restore"));
    try testing.expect(!c.cards.items[here].off);
}

/// What the keymap makes of typing `text` with the canvas focused.
fn keys_of(text: []const u8) []const hlidskjalf.keys.Command {
    const Held = struct {
        var out: hlidskjalf.keys.Result = .{};
        var state: hlidskjalf.keys.State = .{ .canvas = true };
        var events: [1]fenrir.thviti.Event = undefined;
    };
    Held.events[0] = .{ .text = text };
    Held.out = hlidskjalf.keys.command(&Held.state, .{ .events = &Held.events });
    return Held.out.items();
}

test "enter opens the card's field, o takes the page to its anchor and leaves the canvas focused" {
    const gpa = testing.allocator;
    var buf: [12]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 10), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "on the first page");
    _ = try commented(&s, 6, "on the seventh");
    toggle(&s);
    const b = s.buffer(0);
    const c = sync(&s, b, 0);
    c.select(1);

    _ = s.apply(.canvas_anchor);
    try testing.expect(hasFocus(&s));
    // The page went to the seventh, and nothing else moved it.
    try testing.expectEqual(@as(u32, 6), s.view().currentPage());

    _ = s.apply(.canvas_edit);
    // The field has the keyboard, not the note bar: the reader's keymap is
    // not asked while it is open.
    try testing.expect(s.canvas.editing != null and s.canvas.typing);
    try testing.expect(s.interfaceHasInput());
    try testing.expectEqual(hlidskjalf.keys.Mode.normal, s.keymap.mode);
    try testing.expectEqualStrings("on the seventh", s.canvas.area.field.slice());
    endEdit(&s, .drop);
    try testing.expect(s.canvas.editing == null and !s.interfaceHasInput());

    // No card selected: said, and nothing happens.
    c.select(null);
    _ = s.apply(.canvas_edit);
    try testing.expect(s.canvas.editing == null);
    try testing.expect(std.mem.indexOf(u8, s.status, "no card selected") != null);
}

test "a card's field keeps several lines as one change to the comment, and escape keeps nothing" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "one line");
    toggle(&s);
    const b = s.buffer(0);
    const c = sync(&s, b, 0);
    c.select(0);

    _ = s.apply(.canvas_edit);
    s.canvas.area.field.set("first\nsecond\n\nthird");
    endEdit(&s, .keep);
    try testing.expectEqualStrings("first\nsecond\n\nthird", b.marks.comments.items[0].text);
    try testing.expect(!s.interfaceHasInput());

    // One undo puts the old words back: the field wrote through the same
    // path the note bar does, so it is one group and not a character each.
    try testing.expect(try b.marks.undo(gpa));
    try testing.expectEqualStrings("one line", b.marks.comments.items[0].text);

    _ = s.apply(.canvas_edit);
    s.canvas.area.field.set("not this");
    endEdit(&s, .drop);
    try testing.expectEqualStrings("one line", b.marks.comments.items[0].text);
}

test "emptying a card's field does not delete its comment" {
    // The note bar deletes a comment that is rubbed out, and the author asked
    // that a card not do the same: a card is a place to see comments, and
    // deleting one is edit mode's. Do not make the two agree.
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "keep me");
    toggle(&s);
    const b = s.buffer(0);
    sync(&s, b, 0).select(0);

    _ = s.apply(.canvas_edit);
    s.canvas.area.field.clear();
    endEdit(&s, .keep);
    try testing.expectEqual(@as(usize, 1), b.marks.comments.items.len);
    try testing.expectEqualStrings("keep me", b.marks.comments.items[0].text);
    try testing.expect(std.mem.indexOf(u8, s.status, "cannot be emptied") != null);
}

test "a comment too long for the field is not opened, rather than cut" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    const long = try gpa.alloc(u8, edit_max + 1);
    defer gpa.free(long);
    @memset(long, 'x');
    _ = try commented(&s, 0, long);
    toggle(&s);
    sync(&s, s.buffer(0), 0).select(0);

    _ = s.apply(.canvas_edit);
    try testing.expect(s.canvas.editing == null);
    try testing.expect(!s.interfaceHasInput());
    try testing.expect(std.mem.indexOf(u8, s.status, "longer than") != null);
}

test "a card with no comment is a stub, and says so when asked to edit or go to" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    toggle(&s);
    const c = cardsOf(&s);
    _ = try c.put(.{ .page = 0, .name = .{ .fenrir = 99 } });
    _ = sync(&s, s.buffer(0), 0);
    c.select(0);
    _ = s.apply(.canvas_edit);
    try testing.expect(std.mem.indexOf(u8, s.status, "stub") != null);
    try testing.expectEqual(hlidskjalf.keys.Mode.normal, s.keymap.mode);
}

test "the canvas takes the focus in normal mode, whatever the page was in" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    s.keymap.mode = .visual;
    toggle(&s);
    try testing.expect(hasFocus(&s));
    try testing.expectEqual(hlidskjalf.keys.Mode.normal, s.keymap.mode);
}

test "a leader line crosses to the page edge with a dot, for each card whose anchor is on screen" {
    const gpa = testing.allocator;
    var buf: [12]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 10), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "on the first page");
    _ = try commented(&s, 6, "on the seventh");
    toggle(&s);
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;

    var over: DrawList = .init(gpa, .fromRect(0, 0, 1000, 800));
    defer over.deinit();
    s.order.clearRetainingCapacity();
    try s.layout().leaves(&s.order, gpa);
    try draw(&s, rect, 0, &over);

    // The card's side of the line is drawn first, under the cards: right
    // after the pane's ground, thin, and before the first card's body. A
    // card that is in the way hides it; see `leadersUnder`.
    try testing.expect(over.instances.items.len > 3);
    const run = over.instances.items[1];
    try testing.expectApproxEqAbs(@as(f32, 1), run.dst[3] - run.dst[1], 1e-3);
    try testing.expect(over.instances.items[3].dst[2] - over.instances.items[3].dst[0] > 100);

    // The first page is in view and the seventh is far below it: one line.
    const cards = over.instances.items.len;
    try leaders(&s, node, &over);
    try testing.expectEqual(@as(usize, 2), over.instances.items.len - cards);

    // Scrolled to the seventh, the other card has one and the first has not.
    s.view().scrollToPage(6);
    const again = over.instances.items.len;
    try leaders(&s, node, &over);
    try testing.expectEqual(@as(usize, 2), over.instances.items.len - again);
}

test "no leader lines when the canvas is not beside the document" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "a thought");

    // The canvas alone: no document window to run to.
    try testing.expect(command(&s, "only"));
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;
    var over: DrawList = .init(gpa, .fromRect(0, 0, 1000, 800));
    defer over.deinit();
    try draw(&s, rect, 0, &over);
    s.order.clearRetainingCapacity();
    try s.layout().leaves(&s.order, gpa);
    const before = over.instances.items.len;
    try leaders(&s, node, &over);
    try testing.expectEqual(before, over.instances.items.len);
}

test "a double-click on a card goes to its anchor, and one click does not" {
    const gpa = testing.allocator;
    var buf: [12]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 10), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 6, "on the seventh");
    toggle(&s);
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;
    const c = sync(&s, s.buffer(0), 0);
    const where = c.camera.toScreen(rect, c.cards.items[0].centre());

    var in: lyngvi.Input = .{};
    in.mouse = where;
    in.buttons.left = true;
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(@as(u32, 0), s.view().currentPage());
    in.buttons.left = false;
    _ = pointer(&s, in, false);

    // Soon, and in the same place: the second press is the double.
    in.buttons.left = true;
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(@as(u32, 6), s.view().currentPage());
    try testing.expect(hasFocus(&s));

    // Not soon: two single clicks. A second a long time after the first is
    // not a double, or reading a card twice would throw the page about.
    s.view().scrollToPage(0);
    in.buttons.left = false;
    _ = pointer(&s, in, false);
    in.dt = 2;
    in.buttons.left = true;
    try testing.expect(pointer(&s, in, true));
    try testing.expectEqual(@as(u32, 0), s.view().currentPage());
}

test "with follow on, the card of the comment ]c took is selected and shown, once" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try sessionOf(gpa, fakePages(&buf, 3), 1, 1000, 800);
    defer closeSession(&s);
    _ = try commented(&s, 0, "first");
    _ = try commented(&s, 2, "second");
    toggle(&s);
    const node = s.layout().canvasLeaf().?;
    const rect = s.layout().nodes.items[node].rect;
    const b = s.buffer(0);
    const c = sync(&s, b, 0);
    var over: DrawList = .init(gpa, .fromRect(0, 0, 1000, 800));
    defer over.deinit();

    // The second anchor in hand, as `]c` leaves it.
    s.focus_mark = b.marks.items()[1].key;
    s.focus_comment = b.marks.comments.items[1].key;
    try draw(&s, rect, 0, &over);
    try testing.expectEqual(@as(?u32, null), c.selected);

    try testing.expect(command(&s, "follow"));
    try testing.expect(s.canvas.follow);
    try draw(&s, rect, 0, &over);
    try testing.expectEqual(@as(?u32, 1), c.selected);

    // The reader then picks the other by hand: not undone by the next frame.
    c.select(0);
    try draw(&s, rect, 0, &over);
    try testing.expectEqual(@as(?u32, 0), c.selected);

    try testing.expect(command(&s, "follow"));
    try testing.expect(!s.canvas.follow);
}
