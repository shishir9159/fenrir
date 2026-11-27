//! Patches on the page: a body, and the correction set in the page's own
//! type.
//!
//! ## The shape
//!
//! The overlay is the instance pipeline, and an instance is an axis-aligned
//! rounded box -- see the note at the top of `rect.zig`. A patch's hull is
//! its box with two corners cut out square (`patch.hullOf`), so it is three
//! fills at any zoom: the first line from where it begins, the lines
//! between across the column, and the last line to where it ends.
//!
//! ## The type
//!
//! The correction is set in the font of the first glyph under the patch, at
//! that glyph's size, so it looks like the paragraph it corrects. The font
//! is the document's, and the document is the rasterising thread's, so the
//! worker is asked for it once (`fontJob`, `glyphs.lettering`): the program,
//! for a face of this thread's own in the interface's atlas, and every
//! character the font can set with the glyph that sets it. A character it
//! cannot set -- a subset holds only what the page used -- is set in the
//! interface's face, and so is all of it until the font comes.
//!
//! Laid out in points at the size the zoom quantises to, eighth-octave steps
//! as canvas text is, so zooming does not fill the atlas with every size;
//! the lines are kept until the text, the font or that step changes, and
//! nothing is laid out per frame. The glyphs are placed the way
//! `Fonts.layout` places them, from the lettering's glyphs and the PDF's
//! widths rather than through the shaper, which would ask the program's
//! cmap -- once, with the layout, against a row's origin on a whole pixel,
//! so a frame only moves them to where the row is. Placing them every frame
//! cost fifty patches on screen 0.18 ms of a 0.14 ms frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fenrir = @import("fenrir");

const Session = @import("Session.zig");
const glyphmod = @import("../glyphs.zig");
const marks = @import("marks.zig");
const render = @import("render.zig");
const selection = @import("selection.zig");

const gelgja = fenrir.gelgja;
const hlidskjalf = fenrir.hlidskjalf;
const tyr = fenrir.tyr;

const Bounds = gelgja.Bounds;
const Color = gelgja.Color;
const DrawList = fenrir.gleipnir.DrawList;
const Buffer = hlidskjalf.Buffer;
const Hull = hlidskjalf.patch.Hull;
const Marks = hlidskjalf.Marks;
const View = hlidskjalf.View;
const keys = hlidskjalf.keys;
const Fonts = tyr.Fonts;

/// What the session keeps for patches between frames: the fonts asked for,
/// what each patch is set in, and the lines its correction is laid in.
pub const State = struct {
    faces: std.ArrayList(Face) = .empty,
    looks: std.ArrayList(Look) = .empty,
    laid: std.ArrayList(Laid) = .empty,
    rows: std.ArrayList(Row) = .empty,
    placed: std.ArrayList(Placed) = .empty,
    /// The atlas's generation the glyphs were placed in: a cleared atlas
    /// has none of them where they were.
    generation: u32 = 0,

    /// After the interface is destroyed: its fonts borrow the programs.
    pub fn deinit(st: *State, gpa: Allocator) void {
        for (st.faces.items) |*f| {
            if (f.lettering) |*l| l.deinit(gpa);
        }
        st.faces.deinit(gpa);
        st.looks.deinit(gpa);
        st.laid.deinit(gpa);
        st.rows.deinit(gpa);
        st.placed.deinit(gpa);
    }

    fn forget(st: *State) void {
        st.laid.clearRetainingCapacity();
        st.rows.clearRetainingCapacity();
        st.placed.clearRetainingCapacity();
    }
};

/// A font of one document, as the interface's atlas has it.
const Face = struct {
    /// The document, by address: a reload is another document, and asks
    /// for its fonts again.
    doc: usize,
    object: u32,
    /// Where to send the worker for it.
    buffer: u32,
    state: enum { wanted, ready, none } = .wanted,
    id: Fonts.FontId = 0,
    lettering: ?glyphmod.Lettering = null,
};

/// What a patch is set in, found once from the glyphs under it.
const Look = struct {
    anchor: u64,
    doc: usize,
    /// Zero when no glyph with a font was under it.
    object: u32,
    /// In points.
    size: f32,
    /// Baseline to baseline, from the line under the patch to the next in
    /// its column, or zero when there is none to measure.
    leading: f32 = 0,
};

/// A patch's correction, laid out at one size in one face.
const Laid = struct {
    anchor: u64,
    /// Which text: a mark's by where it is, since a changed correction is
    /// a new slice; the one being typed by a hash of it, since the buffer
    /// it is typed into is reused.
    text: u64,
    /// Every glyph it needed was in the atlas. One that was not -- the
    /// atlas full for the frame -- is laid again on the next.
    whole: bool = true,
    px: f32,
    face: Fonts.FontId,
    first: u32,
    count: u32,
    /// How much of the text the rows hold: less than all of it when the
    /// correction is longer than its patch has room for.
    end: u32,
};

/// One line of a correction: the bytes it shows, on which piece, and where
/// it begins, in the page's points.
const Row = struct {
    piece: u64,
    from: u32,
    to: u32,
    left: f32,
    baseline: f32,
    /// Its glyphs, in `placed`, and where its pen finished, in pixels from
    /// its origin.
    first: u32 = 0,
    count: u32 = 0,
    pen: f32 = 0,
};

/// One glyph of a row, placed against the row's origin on a whole pixel:
/// where it goes from there, and where it is in the atlas.
const Placed = struct { dst: Bounds, src: Bounds };

/// How many layouts are kept before they are all dropped: far more than are
/// on screen at once, and a correction being typed makes one a key.
const laid_limit = 128;

/// The interface's face for what the page's cannot set.
fn fallbackFace(s: *Session) Fonts.FontId {
    return if (s.chrome) |c| c.face else 0;
}

// -- making one ---------------------------------------------------------------

/// Visual `s` and `:patch`: the selection hidden under a patch, one piece a
/// column a page, as one step. With `text` the correction is that and is
/// kept at once; without, it is typed on the page, the patch in hand, and
/// enter keeps it.
pub fn fromSelection(s: *Session, text: ?[]const u8) void {
    const v = s.view();
    const sel = selection.activeSelection(s, v) orelse return nothing(s);
    const whole = selection.lineSelection(s);
    defer selection.clearSelection(s);

    var boxes: std.ArrayList(selection.PageBox) = .empty;
    defer boxes.deinit(s.gpa);
    selection.selectionBoxes(s, v.buffer, sel[0], sel[1], whole, &boxes) catch return nothing(s);
    if (boxes.items.len == 0) return nothing(s);

    var lines: std.ArrayList(hlidskjalf.patch.Line) = .empty;
    defer lines.deinit(s.gpa);
    var hulls: std.ArrayList(Hull) = .empty;
    defer hulls.deinit(s.gpa);
    for (boxes.items) |pb| {
        // Down to where the ink can reach, not the caret's box: a hidden
        // word's descenders showed under the patch's foot as grey dashes.
        var box = pb.box;
        box.min_y -= pb.depth;
        lines.append(s.gpa, .{ .page = pb.page, .column = pb.column, .box = box }) catch return;
    }
    hlidskjalf.patch.hulls(s.gpa, lines.items, whole, &hulls) catch return;

    const b = s.buffer(v.buffer);
    b.marks.beginGroup();
    defer b.marks.beginGroup();
    const anchor = b.marks.newName();
    var first: ?u64 = null;
    for (hulls.items) |h| {
        const at = b.marks.add(s.gpa, .{
            .kind = .patch,
            .page = h.page,
            .box = h.box,
            .insets = h.insets,
            .color = marks.patch_colour,
            .anchor = anchor,
            .text = text orelse "",
        }, false) catch return;
        if (first == null) first = b.marks.items()[at].key;
    }
    marks.focusMark(s, first);
    if (text != null) {
        s.keymap.mode = .edit;
        return;
    }
    s.note.clearRetainingCapacity();
    s.typing = .{ .patch = anchor };
    s.status = "type the correction -- enter keeps it, escape leaves the words hidden, u takes the patch back";
}

/// Edit mode's `s`, and `a` on a patch: its correction, typed again.
pub fn beginEdit(s: *Session) void {
    const b = s.buffer(s.view().buffer);
    const i = marks.focusedMarkIndex(s) orelse {
        s.keymap.mode = if (b.marks.count() == 0) .normal else .edit;
        return;
    };
    const held = b.marks.items()[i];
    if (held.kind != .patch) {
        s.keymap.mode = .edit;
        s.status = "s types a patch's correction -- this is not a patch; v, a selection and s makes one";
        return;
    }
    s.note.clearRetainingCapacity();
    s.note.appendSlice(s.gpa, held.text) catch {};
    s.typing = .{ .patch = held.anchor };
}

/// A patch asked for where nothing is selected, or the words are not known
/// yet.
fn nothing(s: *Session) void {
    s.keymap.mode = .normal;
    s.typing = null;
    s.status = "nothing to patch -- select the words first";
}

/// The patch whose correction is being typed, if one is.
fn typingOn(s: *const Session) ?u64 {
    const t = s.typing orelse return null;
    return switch (t) {
        .patch => |anchor| anchor,
        else => null,
    };
}

// -- the font -----------------------------------------------------------------

/// The next font a patch on screen is waiting for, as a job.
pub fn fontJob(s: *Session) ?render.Job {
    if (s.chrome == null) return null;
    for (s.patches.faces.items) |*f| {
        if (f.state != .wanted) continue;
        if (f.buffer >= s.bufferCount() or @intFromPtr(s.buffer(f.buffer).doc) != f.doc) {
            f.state = .none;
            continue;
        }
        return .{ .buffer = f.buffer, .page = f.object, .zoom = 0, .want = .font };
    }
    return null;
}

/// A font back from the worker, opened in the interface's atlas. Null is a
/// font with no program fenrir can open, and its patches stay in the
/// interface's face.
pub fn take(s: *Session, job: render.Job, lettering: ?glyphmod.Lettering) void {
    var given = lettering;
    defer if (given) |*l| l.deinit(s.gpa);
    if (job.buffer >= s.bufferCount()) return;
    const doc = @intFromPtr(s.buffer(job.buffer).doc);
    for (s.patches.faces.items) |*f| {
        if (f.doc != doc or f.object != job.page or f.state != .wanted) continue;
        f.state = .none;
        const c = s.chrome orelse return;
        const l = given orelse return;
        const id = c.fonts.open(l.program, .{}) catch return;
        // The fallback backend opens anything and draws boxes, which is
        // worse than the interface's face.
        if (std.mem.eql(u8, c.fonts.face(id).backend, "fallback")) return;
        f.id = id;
        f.state = .ready;
        f.lettering = l;
        given = null;
        return;
    }
}

fn faceOf(s: *Session, doc: usize, object: u32) ?*Face {
    for (s.patches.faces.items) |*f| {
        if (f.doc == doc and f.object == object) return f;
    }
    return null;
}

/// What the patch `anchor` is set in: the font and size of the first glyph
/// under its first piece, found once its page's text is known, and asked of
/// the worker the first time. Until the text is known, null.
fn lookOf(s: *Session, b: *Buffer, index: u32, anchor: u64) ?Look {
    const doc = @intFromPtr(b.doc);
    for (s.patches.looks.items) |l| {
        if (l.anchor == anchor and l.doc == doc) return l;
    }
    const first = b.marks.firstLine(s.gpa, anchor) orelse return null;
    const head = b.marks.items()[first];
    const map = b.textMap(head.page) orelse return null;

    const hull = head.hull();
    var look: Look = .{ .anchor = anchor, .doc = doc, .object = 0, .size = guessedSize(head) };
    for (map.boxes, 0..) |g, i| {
        if (g.space or g.turn != .none) continue;
        const middle: gelgja.Point = .{ .x = g.middle(), .y = (g.box.min_y + g.box.max_y) * 0.5 };
        if (!hull.contains(middle)) continue;
        // The box is the size from a fifth under the baseline to three
        // quarters over it; see `text.build`.
        look.object = g.font;
        look.size = g.box.height() / 0.95;
        // The passage's own leading, so the correction's lines fall where
        // its lines did rather than where the font's metrics put them --
        // which a font program embedded in a PDF often does not carry.
        const line = map.lineOf(@intCast(i));
        if (line + 1 < map.lines.len) {
            const next = map.lines[line + 1];
            const gap = map.lines[line].baseline - next.baseline;
            if (next.column == map.lines[line].column and gap > look.size and gap < look.size * 3) look.leading = gap;
        }
        break;
    }
    s.patches.looks.append(s.gpa, look) catch return look;
    if (look.object != 0 and faceOf(s, doc, look.object) == null) {
        s.patches.faces.append(s.gpa, .{ .doc = doc, .object = look.object, .buffer = index }) catch {};
    }
    return look;
}

/// A size for a patch over no text the map knows: a line of it, when the
/// hull says how tall a line is, and ten points when it does not. A line
/// under a patch is three quarters of its size over the baseline and three
/// tenths under (`text.Box.inkFoot`).
fn guessedSize(m: Marks.Mark) f32 {
    if (m.insets.rise > 0) return m.insets.rise / 1.05;
    if (m.box.height() < 30) return @max(m.box.height() / 1.05, 4);
    return 10;
}

/// `px` to the nearest eighth of an octave, so a zoom by a hair is not a new
/// size in the atlas.
pub fn quantised(px: f32) f32 {
    if (!(px > 0)) return 1;
    return std.math.exp2(@round(std.math.log2(px) * 8) / 8);
}

// -- laying it out --------------------------------------------------------------

/// One character, as it will be set: the face, the glyph, and how far it
/// moves the pen, in ems.
const Set = struct { face: Fonts.FontId, glyph: tyr.GlyphIndex, advance: f32 };

fn setOf(fonts: *Fonts, page: ?*const Face, fallback: Fonts.FontId, cp: u21) Set {
    if (page) |f| {
        if (f.lettering.?.find(cp)) |l| return .{ .face = f.id, .glyph = l.glyph, .advance = l.advance };
    }
    const face = fonts.face(fallback);
    const glyph = face.glyphForCodepoint(cp) orelse 0;
    return .{ .face = fallback, .glyph = glyph, .advance = (face.advance(glyph) orelse 0) * face.unitScale() };
}

/// The pieces of a patch, in the order its correction flows through them:
/// the order they were made in, which is the selection's, column by column.
///
/// Not `Marks.readsBefore`, which goes by height: a selection from the foot
/// of a left column into the top of the right would have its correction
/// begin in the right column. The list keeps the order pieces were added,
/// an undo puts one back where it was, and the library and the file give
/// them back in it.
fn piecesOf(b: *Buffer, anchor: u64, out: *[max_pieces]usize) []usize {
    var n: usize = 0;
    for (b.marks.items(), 0..) |m, i| {
        if (m.anchor != anchor or m.kind != .patch or n == max_pieces) continue;
        out[n] = i;
        n += 1;
    }
    return out[0..n];
}

/// A patch crosses a column or a page break a handful of times at most.
const max_pieces = 32;

/// The rows a patch's correction is laid in at `px`, laying them out first
/// when the text, the face or the size has changed since.
fn laidFor(s: *Session, b: *Buffer, anchor: u64, text: []const u8, live: bool, look: Look, k: f32) ?Laid {
    const c = s.chrome orelse return null;
    const px = quantised(look.size * k);
    const page: ?*const Face = if (faceOf(s, look.doc, look.object)) |f| (if (f.state == .ready) f else null) else null;
    const face = if (page) |f| f.id else fallbackFace(s);
    const key: u64 = if (live) std.hash.Wyhash.hash(0, text) else @intFromPtr(text.ptr) *% 0x9e3779b97f4a7c15 +% text.len;
    for (s.patches.laid.items) |l| {
        if (l.anchor == anchor and l.text == key and l.px == px and l.face == face and l.whole) return l;
    }
    if (s.patches.laid.items.len >= laid_limit) s.patches.forget();

    // In points at the quantised size, so the lines break where the glyphs
    // drawn at `px` end.
    const size = px / k;
    var buf: [max_pieces]usize = undefined;
    const pieces = piecesOf(b, anchor, &buf);
    var shapes: [max_pieces]Hull = undefined;
    for (pieces, shapes[0..pieces.len]) |i, *h| h.* = b.marks.items()[i].hull();

    const first: u32 = @intCast(s.patches.rows.items.len);
    var laid_rows: std.ArrayList(hlidskjalf.patch.Row) = .empty;
    defer laid_rows.deinit(s.gpa);
    const widths: Widths = .{ .fonts = &c.fonts, .page = page, .fallback = fallbackFace(s) };
    const at = hlidskjalf.patch.lay(s.gpa, shapes[0..pieces.len], text, size, look.leading, widths, &laid_rows) catch return null;
    var whole = true;
    for (laid_rows.items) |r| {
        var row: Row = .{
            .piece = b.marks.items()[pieces[r.hull]].key,
            .from = r.from,
            .to = r.to,
            .left = r.left,
            .baseline = r.baseline,
            .first = @intCast(s.patches.placed.items.len),
        };
        row.pen = place(s, c, page, px, text[r.from..r.to], &whole) catch return null;
        row.count = @intCast(s.patches.placed.items.len - row.first);
        s.patches.rows.append(s.gpa, row) catch return null;
    }
    const laid: Laid = .{
        .anchor = anchor,
        .whole = whole,
        .text = key,
        .px = px,
        .face = face,
        .first = first,
        .count = @intCast(s.patches.rows.items.len - first),
        .end = @intCast(at),
    };
    s.patches.laid.append(s.gpa, laid) catch return null;
    return laid;
}

/// What `patch.lay` measures a correction with: the page's widths where its
/// font has the character, the interface's face's where it does not.
const Widths = struct {
    fonts: *Fonts,
    page: ?*const Face,
    fallback: Fonts.FontId,

    pub fn advance(w: Widths, cp: u21) f32 {
        return setOf(w.fonts, w.page, w.fallback, cp).advance;
    }
};

// -- drawing it ---------------------------------------------------------------

/// What a patch hides its words under: paper, tinted a quarter of the way to
/// its colour, so a digit marks a correction without making it unreadable.
fn paperOf(c: Color) Color {
    const k = 0.25;
    return .{ .r = 1 - k * (1 - c.r), .g = 1 - k * (1 - c.g), .b = 1 - k * (1 - c.b), .a = 1 };
}

const ink: Color = .black;

/// The patches on the pages a window can see: every body, then every
/// correction, so a later patch's paper never covers an earlier one's
/// words where two meet.
pub fn drawPatches(s: *Session, v: *View, b: *Buffer, index: u32, range: View.Visible, over: *DrawList) !void {
    const editing = s.keymap.mode == .edit or s.keymap.mode == .note;
    const in_focus = v == s.layout().current();
    var any = false;
    for (b.marks.items()) |mark| {
        if (mark.kind != .patch) continue;
        if (mark.page < range.first or mark.page >= range.end) continue;
        any = true;
        const w = v.windowBox(mark.page, mark.box);
        try body(over, mark.hull(), w, v.zoom, paperOf(mark.color));
        if (editing and in_focus and s.focus_mark == mark.key) {
            try outline(over, mark.hull(), w, v.zoom, 2, .{ .r = 0.3, .g = 0.3, .b = 0.3, .a = 1 });
        }
    }
    if (!any) return;
    const c = s.chrome orelse return;
    if (c.atlas == 0) return;
    if (s.patches.generation != c.fonts.atlas.generation) {
        s.patches.forget();
        s.patches.generation = c.fonts.atlas.generation;
    }

    // The patch being typed shows what is typed, in place, and where the
    // next letter goes -- in the window it is being typed in.
    const typed = if (in_focus) typingOn(s) else null;
    for (b.marks.items()) |mark| {
        if (mark.kind != .patch) continue;
        if (mark.page < range.first or mark.page >= range.end) continue;
        const live = typed != null and typed.? == mark.anchor;
        const text = if (live) s.note.items else mark.text;
        const look = lookOf(s, b, index, mark.anchor) orelse Look{ .anchor = mark.anchor, .doc = 0, .object = 0, .size = guessedSize(mark) };
        const laid = laidFor(s, b, mark.anchor, text, live, look, v.zoom) orelse continue;
        const w = v.windowBox(mark.page, mark.box);
        // The caret is after the last letter laid: on the first row that
        // ends where the laid text does, which is the first row when there
        // is no text yet.
        var caret: ?usize = null;
        if (live) for (s.patches.rows.items[laid.first..][0..laid.count], 0..) |row, r| {
            if (row.to != laid.end) continue;
            caret = r;
            break;
        };
        over.pushClip(w);
        defer over.popClip();
        for (s.patches.rows.items[laid.first..][0..laid.count], 0..) |row, r| {
            if (row.piece != mark.key) continue;
            const x = @round(w.min_x + (row.left - mark.box.min_x) * v.zoom);
            const y = @round(w.min_y + (mark.box.max_y - row.baseline) * v.zoom);
            for (s.patches.placed.items[row.first..][0..row.count]) |g| {
                const dst: Bounds = .fromRect(x + g.dst.min_x, y + g.dst.min_y, x + g.dst.max_x, y + g.dst.max_y);
                // Twice: a book face's thin stems at a reading size come
                // out of the coverage atlas a mid grey, where the page's own
                // rasteriser draws them near black, and a correction lighter
                // than the words around it reads as a different hand. Two
                // coverages are one darker one.
                try over.glyph(dst, c.atlas, g.src, ink);
                try over.glyph(dst, c.atlas, g.src, ink);
            }
            if (caret != null and caret.? == r) {
                const h = laid.px;
                try over.fill(.fromRect(x + row.pen, y - h * 0.75, x + row.pen + @max(1, h / 14), y + h * 0.2), ink);
            }
        }
        if (live and laid.end < text.len) s.status = "the correction runs past its patch -- what does not fit is not shown";
    }
}

/// One row of a correction, placed in the atlas against an origin on a
/// whole pixel at its baseline, onto `placed`. Returns where the pen
/// finished; `whole` goes false when a glyph would not fit in the atlas.
fn place(s: *Session, c: anytype, page: ?*const Face, px: f32, text: []const u8, whole: *bool) !f32 {
    const fonts = &c.fonts;
    var pen: f32 = 0;
    var it = (std.unicode.Utf8View.init(text) catch return pen).iterator();
    while (it.nextCodepoint()) |cp| {
        const set = setOf(fonts, page, c.face, cp);
        defer pen += set.advance * px;
        if (cp == ' ' or set.glyph == 0) continue;
        const at = fonts.atlas.position(pen);
        const cell = (try fonts.atlas.get(fonts.gpa, fonts.face(set.face), set.face, set.glyph, px, at.bucket)) orelse {
            whole.* = false;
            continue;
        };
        if (cell.isBlank()) continue;
        const x0 = at.pixel + @as(f32, @floatFromInt(cell.left));
        const y0 = -@as(f32, @floatFromInt(cell.top));
        try s.patches.placed.append(s.gpa, .{
            .dst = .fromRect(x0, y0, x0 + @as(f32, @floatFromInt(cell.w)), y0 + @as(f32, @floatFromInt(cell.h))),
            .src = .fromRect(
                @floatFromInt(cell.x),
                @floatFromInt(cell.y),
                @as(f32, @floatFromInt(cell.x)) + @as(f32, @floatFromInt(cell.w)),
                @as(f32, @floatFromInt(cell.y)) + @as(f32, @floatFromInt(cell.h)),
            ),
        });
    }
    return pen;
}

/// A hull in the window, in pixels: its box, where its first line begins
/// and its last ends, and where the first line's band ends (`a`) and the
/// last's begins (`z`).
const Edges = struct {
    left: f32,
    right: f32,
    top: f32,
    foot: f32,
    head: f32,
    tail: f32,
    a: f32,
    z: f32,

    /// `w` is the hull's box in the window and `k` points to pixels. The
    /// box goes out to whole pixels: an edge that half covers a row of
    /// pixels lets half the ink in it through, and a hidden word's
    /// descender in that row showed under the foot as a grey dash. The
    /// bands' ends are rounded, so the three meet without a seam. Where the
    /// first line begins and the last ends stay where the words do.
    fn of(h: Hull, w: Bounds, k: f32) Edges {
        const i = h.insets;
        const left = @floor(w.min_x);
        const right = @max(left, @ceil(w.max_x));
        const top = @floor(w.min_y);
        const foot = @max(top, @ceil(w.max_y));
        const a = if (i.rise > 0) std.math.clamp(@round(w.min_y + i.rise * k), top, foot) else top;
        return .{
            .left = left,
            .right = right,
            .top = top,
            .foot = foot,
            .head = if (i.head > 0) std.math.clamp(w.min_x + i.head * k, left, right) else left,
            .tail = if (i.tail > 0) std.math.clamp(w.max_x - i.tail * k, left, right) else right,
            .a = a,
            .z = if (i.fall > 0) std.math.clamp(@round(w.max_y - i.fall * k), a, foot) else foot,
        };
    }
};

/// A hull, opaque: the first line from where it begins, the lines between
/// across the column, and the last line to where it ends. A rectangle is
/// the middle band alone.
pub fn body(over: *DrawList, h: Hull, w: Bounds, k: f32, fill: Color) !void {
    const e: Edges = .of(h, w, k);
    if (e.a > e.top) try over.fill(.fromRect(e.head, e.top, e.right, e.a), fill);
    if (e.z > e.a) try over.fill(.fromRect(e.left, e.a, e.right, e.z), fill);
    if (e.foot > e.z) try over.fill(.fromRect(e.left, e.z, e.tail, e.foot), fill);
}

/// The patch in hand in edit mode, outlined along its own eight edges, `t`
/// pixels thick, and not round its box. The author's: a rectangle round a
/// patch cut at two corners framed the words beside it as if they were in
/// the patch. Every edge is across or up and down, so each is one fill; a
/// cut adds two.
///
/// Outside the patch, but for the edge under the first line's head and
/// the one over the last line's tail, which are inside it, in the leading
/// between its lines. Outside, those two ran through the descenders of the
/// words before the patch and the ascenders of those after it, which come
/// to within a pixel of the cuts at a reading zoom. The two edges down the
/// cuts are outside, in the space between words.
pub fn outline(over: *DrawList, h: Hull, w: Bounds, k: f32, t: f32, color: Color) !void {
    const e: Edges = .of(h, w, k);
    const i = h.insets;
    const head_cut = i.head > 0 and i.rise > 0;
    const tail_cut = i.tail > 0 and i.fall > 0;
    try over.fill(.fromRect(e.head - t, e.top - t, e.right + t, e.top), color);
    try over.fill(.fromRect(e.right, e.top - t, e.right + t, if (tail_cut) e.z else e.foot + t), color);
    try over.fill(.fromRect(e.left - t, e.foot, e.tail + t, e.foot + t), color);
    try over.fill(.fromRect(e.left - t, if (head_cut) e.a else e.top - t, e.left, e.foot + t), color);
    if (head_cut) {
        // Under the first line's head, and up where the first line begins.
        try over.fill(.fromRect(e.left - t, e.a, e.head, e.a + t), color);
        try over.fill(.fromRect(e.head - t, e.top - t, e.head, e.a), color);
    }
    if (tail_cut) {
        // Over the last line's tail, and down where the last line ends.
        try over.fill(.fromRect(e.tail, e.z - t, e.right + t, e.z), color);
        try over.fill(.fromRect(e.tail, e.z - t, e.tail + t, e.foot + t), color);
    }
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;

test "a hull is drawn as three bands: the first line, the lines between, the last" {
    const gpa = testing.allocator;
    var over: DrawList = .init(gpa, .fromRect(0, 0, 800, 800));
    defer over.deinit();

    // A paragraph's hull at 2x: a line's cut at each corner.
    const h: Hull = .{
        .box = .fromRect(72, 654, 540, 700),
        .insets = .{ .head = 128, .tail = 140, .rise = 10, .fall = 10 },
    };
    const w: Bounds = .fromRect(10, 20, 10 + 468 * 2, 20 + 46 * 2);
    try body(&over, h, w, 2, .white);
    try testing.expectEqual(@as(usize, 3), over.instances.items.len);
    // Square cuts: the first line from where it begins, and the last to
    // where it ends -- the author's, over the slopes that hid a triangle
    // of the words beside each.
    try testing.expectEqual([4]f32{ 266, 20, 946, 40 }, over.instances.items[0].dst);
    try testing.expectEqual([4]f32{ 10, 40, 946, 92 }, over.instances.items[1].dst);
    try testing.expectEqual([4]f32{ 10, 92, 666, 112 }, over.instances.items[2].dst);

    // A rectangle is the body alone.
    over.reset(.fromRect(0, 0, 800, 800));
    try body(&over, .{ .box = h.box }, w, 2, .white);
    try testing.expectEqual(@as(usize, 1), over.instances.items.len);

    // Off the pixel grid, the box goes out to whole pixels, so no row of
    // the ink under its edge is half covered; where the first line begins
    // and the last ends stay put.
    over.reset(.fromRect(0, 0, 800, 800));
    try body(&over, h, .fromRect(10.4, 20.3, 946.6, 112.2), 2, .white);
    try testing.expectEqual([4]f32{ 266.4, 20, 947, 40 }, over.instances.items[0].dst);
    try testing.expectEqual([4]f32{ 10, 92, 666.6, 113 }, over.instances.items[2].dst);
}

test "the patch in hand is outlined along its eight edges, not round its box" {
    const gpa = testing.allocator;
    var over: DrawList = .init(gpa, .fromRect(0, 0, 1000, 800));
    defer over.deinit();

    const h: Hull = .{
        .box = .fromRect(72, 654, 540, 700),
        .insets = .{ .head = 128, .tail = 140, .rise = 10, .fall = 10 },
    };
    const w: Bounds = .fromRect(10, 20, 10 + 468 * 2, 20 + 46 * 2);
    try outline(&over, h, w, 2, 2, .black);
    // Top, right, foot, left, and two for each cut.
    try testing.expectEqual(@as(usize, 8), over.instances.items.len);
    // The author's: a frame round the box ran over the first line's head
    // and past the last line's tail, as though they were patched too.
    // Nothing is drawn where it ran: above the head and left of it, under
    // the tail and right of it. Nor in the foot of the head or the top of
    // the tail, where the words' descenders and ascenders are: an edge
    // outside the cut there ran through them.
    for (over.instances.items) |inst| {
        const d = inst.dst;
        for ([_][2]f32{ .{ 100, 19 }, .{ 9, 25 }, .{ 800, 113 }, .{ 947, 100 }, .{ 200, 39 }, .{ 800, 93 } }) |p| {
            try testing.expect(!(p[0] > d[0] and p[0] < d[2] and p[1] > d[1] and p[1] < d[3]));
        }
    }
    // Under the head inside the patch, and up where the first line begins
    // outside it; the same over the tail and down where the last ends.
    try testing.expectEqual([4]f32{ 8, 40, 266, 42 }, over.instances.items[4].dst);
    try testing.expectEqual([4]f32{ 264, 18, 266, 40 }, over.instances.items[5].dst);
    try testing.expectEqual([4]f32{ 666, 90, 948, 92 }, over.instances.items[6].dst);
    try testing.expectEqual([4]f32{ 666, 90, 668, 114 }, over.instances.items[7].dst);

    // A rectangle is four edges.
    over.reset(.fromRect(0, 0, 1000, 800));
    try outline(&over, .{ .box = h.box }, w, 2, 2, .black);
    try testing.expectEqual(@as(usize, 4), over.instances.items.len);
    try testing.expectEqual([4]f32{ 8, 18, 948, 20 }, over.instances.items[0].dst);
}

const fixtures = @import("fixtures.zig");

test "s hides a selection under one patch, typed on the page, kept on enter and typed again" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try fixtures.sessionOf(gpa, fixtures.fakePages(&buf, 2), 1, 1000, 800);
    defer fixtures.closeSession(&s);
    try fixtures.putText(&s, 0, 3, 8);

    // `v` from the middle of the first line, `jj`, `s`: three lines, one
    // column, one piece, cut where the selection began and ended.
    const v = s.view();
    v.cursorTo(.{ .page = 0, .line = 0, .column = 2 }, s.buffer(0).textMap(0).?);
    s.keymap.mode = .visual;
    _ = s.apply(.enter_visual);
    _ = s.apply(.{ .move_cursor = .down });
    _ = s.apply(.{ .move_cursor = .down });
    _ = s.apply(.{ .move_cursor = .line_start });
    s.keymap.mode = .note;
    _ = s.apply(.patch_selection);

    const marks_ = &s.buffer(0).marks;
    try testing.expectEqual(@as(usize, 1), marks_.count());
    const piece = marks_.items()[0];
    try testing.expectEqual(Marks.Kind.patch, piece.kind);
    try testing.expect(piece.insets.head > 0);
    try testing.expect(piece.insets.tail > 0);
    // Down to where the last line's ink can reach, three tenths of its size
    // under the baseline at 660, not its box's fifth: a hidden word's
    // descenders showed under the foot. The first line's head is cut as
    // deep, so its own descenders show.
    try testing.expectApproxEqAbs(@as(f32, 657), piece.box.min_y, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 10.5), piece.insets.rise, 0.01);
    try testing.expect(s.view().anchor == null);
    // Typed on the page: the bar says a patch is being typed, not what.
    for ("the") |ch| _ = s.apply(.{ .note_char = ch });
    try testing.expectEqualStrings("-- PATCH -- 1/1", s.statusLine().mode);
    try testing.expectEqual(@as(?[]const u8, null), s.statusLine().typing);
    try testing.expectEqualStrings("", marks_.items()[0].text);
    s.keymap.mode = .edit;
    _ = s.apply(.note_commit);
    try testing.expectEqualStrings("the", marks_.items()[0].text);

    // `s` in edit mode opens it on what it says; escape leaves it so.
    s.keymap.mode = .note;
    _ = s.apply(.edit_patch);
    try testing.expectEqualStrings("the", s.note.items);
    _ = s.apply(.note_backspace);
    s.keymap.mode = .edit;
    _ = s.apply(.leave_mode);
    try testing.expectEqualStrings("the", marks_.items()[0].text);

    // A patch holds its correction and nothing else: `c` on it says so.
    s.keymap.mode = .note;
    _ = s.apply(.add_comment);
    try testing.expectEqual(keys.Mode.edit, s.keymap.mode);
    try testing.expectEqual(@as(usize, 0), marks_.comments.items.len);

    // One step undoes the correction, the next the patch.
    _ = s.apply(.undo);
    try testing.expectEqualStrings("", marks_.items()[0].text);
    _ = s.apply(.undo);
    try testing.expectEqual(@as(usize, 0), marks_.count());
}

test "the page's text reads the correction once it is kept, and the words under it no more" {
    const gpa = testing.allocator;
    var buf: [4]fenrir.Page = undefined;
    var s = try fixtures.sessionOf(gpa, fixtures.fakePages(&buf, 2), 1, 1000, 800);
    defer fixtures.closeSession(&s);
    try fixtures.putText(&s, 0, 3, 8);
    const before = try gpa.dupe(u8, s.buffer(0).textMap(0).?.text);
    defer gpa.free(before);

    // The whole of the middle line, `V`, and a correction for it.
    const v = s.view();
    v.cursorTo(.{ .page = 0, .line = 1, .column = 0 }, s.buffer(0).textMap(0).?);
    s.keymap.mode = .visual_line;
    _ = s.apply(.enter_visual_line);
    s.keymap.mode = .note;
    _ = s.apply(.patch_selection);
    for ("fixed") |ch| _ = s.apply(.{ .note_char = ch });
    s.keymap.mode = .edit;
    _ = s.apply(.note_commit);
    marks.applyEffects(&s);

    const map = s.buffer(0).textMap(0).?;
    var lines = std.mem.splitScalar(u8, map.text, '\n');
    _ = lines.next();
    try testing.expectEqualStrings("fixed", lines.next().?);
    // Undone, the page reads as printed again.
    _ = s.apply(.undo);
    _ = s.apply(.undo);
    marks.applyEffects(&s);
    try testing.expectEqualStrings(before, s.buffer(0).textMap(0).?.text);
}

test "the size steps in eighths of an octave" {
    try testing.expectEqual(@as(f32, 16), quantised(16));
    try testing.expectApproxEqAbs(@as(f32, 16), quantised(16.3), 1e-4);
    try testing.expect(quantised(17.5) > 16);
    try testing.expectEqual(quantised(12.01), quantised(12.02));
}
