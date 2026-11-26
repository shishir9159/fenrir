//! What a patch covers: the hull of the words it replaces, one a column a
//! page.
//!
//! A patch hides a passage and sets a correction in its place, so its shape
//! is the passage's -- and a passage is a run of lines, each a box from
//! `selectionBoxes`, the first begun wherever the selection began and the
//! last ended wherever it ended. Its hull is the box of every line with two
//! corners cut out square:
//!
//!            x0 ·──────────────────────────────· R      first line
//!               │                              │
//!     L ·───────·                              │        whole lines
//!       │                             ·────────· (R, foot of the lines above the last)
//!       │                             │
//!       ·─────────────────────────────· x1              last line
//!
//! The top-left cut is the first line's unselected head: straight down from
//! where the first line begins to the line's foot, and across to the
//! column's left edge. The bottom-right is the last line's unselected tail,
//! the same way up from where it ends. Four numbers say how much: `Insets`.
//! One line, or a `V` selection, is the box with nothing cut. Between the
//! first line and the last a ragged edge is covered out to the column's, so
//! the passage reads as one patch and not a staircase of line boxes.
//!
//! **Several columns, or several pages, are several hulls.** A hull across
//! the gutter of a paper would cover the column beside it, and one across
//! a page break has no page to be on. `hulls` splits the lines by page and
//! by the column `text.Line` gives each, and takes the hull of each run.
//!
//! ## Where
//!
//! In the space every mark is in -- the page as displayed, points, y
//! upwards. So `top` is `box.max_y` and a line lower is a smaller y.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gelgja = @import("../gelgja.zig");

const Bounds = gelgja.Bounds;
const Point = gelgja.Point;

/// The two corners a hull cuts out of its box, in points. All four are zero
/// for a rectangle.
pub const Insets = struct {
    /// How far right of the box's left edge the first line begins: the top-
    /// left cut's width.
    head: f32 = 0,
    /// How far left of the box's right edge the last line ends: the bottom-
    /// right cut's width.
    tail: f32 = 0,
    /// How far down from the top the top-left cut reaches: about the first
    /// line's height.
    rise: f32 = 0,
    /// How far up from the foot the bottom-right cut reaches: about the
    /// last line's height.
    fall: f32 = 0,

    pub fn isRectangle(i: Insets) bool {
        return (i.head == 0 or i.rise == 0) and (i.tail == 0 or i.fall == 0);
    }
};

/// One line of a selection, as `hulls` is given it: where it is, and which
/// column of its page it belongs to.
pub const Line = struct {
    page: u32,
    column: u32 = 0,
    box: Bounds,
};

/// One piece of a patch: a hull on one page.
pub const Hull = struct {
    page: u32 = 0,
    box: Bounds = .empty,
    insets: Insets = .{},

    /// The eight corners, clockwise from where the first line begins: round
    /// the box, in and up where the last line ends, and in and up again
    /// under the first line's head. On a rectangle the cuts' corners
    /// coincide with the box's, which costs a reader of them nothing.
    pub fn corners(h: Hull) [8]Point {
        const b = h.box;
        const i = h.insets;
        return .{
            .{ .x = b.min_x + i.head, .y = b.max_y },
            .{ .x = b.max_x, .y = b.max_y },
            .{ .x = b.max_x, .y = b.min_y + i.fall },
            .{ .x = b.max_x - i.tail, .y = b.min_y + i.fall },
            .{ .x = b.max_x - i.tail, .y = b.min_y },
            .{ .x = b.min_x, .y = b.min_y },
            .{ .x = b.min_x, .y = b.max_y - i.rise },
            .{ .x = b.min_x + i.head, .y = b.max_y - i.rise },
        };
    }

    /// Whether `p` is on the patch: in the box, and not in either corner it
    /// cuts out. What a click on a patch asks, since its box takes in the
    /// words before the first line's and after the last line's. A cut's
    /// edges are the patch's.
    pub fn contains(h: Hull, p: Point) bool {
        const b = h.box;
        if (!b.contains(p)) return false;
        const i = h.insets;
        if (p.x < b.min_x + i.head and p.y > b.max_y - i.rise) return false;
        if (p.x > b.max_x - i.tail and p.y < b.min_y + i.fall) return false;
        return true;
    }

    /// The span a row of type from `lo` up to `hi` fits across: the box's
    /// width, less the first line's head if the row reaches up into it and
    /// the last line's tail if it reaches down into it.
    pub fn across(h: Hull, lo: f32, hi: f32) [2]f32 {
        const b = h.box;
        const i = h.insets;
        // Half a point: a row set on the line under the first one meets the
        // head's foot exactly, and its rounding must not narrow it by a
        // whole head.
        const slack = 0.5;
        var left = b.min_x;
        var right = b.max_x;
        if (hi > b.max_y - i.rise + slack) left += i.head;
        if (lo < b.min_y + i.fall - slack) right -= i.tail;
        return .{ left, right };
    }
};

/// The hull of one run of lines on one page and in one column, in reading
/// order. `whole` is a `V` selection, whose lines are taken whole and whose
/// hull is a rectangle.
///
/// **The cuts are square: a patch covers none of the first line's
/// unselected head, nor the last line's tail.** This was the convex hull
/// once, its cuts sloped from where the first line begins down to the
/// column's edge a line lower, and the slope laid a triangle over the words
/// before the selection, and another over those after it. The author called
/// that wrong and asked for the corner it skipped, under where the patch
/// begins and over where it ends. Do not slope the cuts again or make the
/// hull convex; nor, the other way, take a box a line, a staircase that
/// reads as torn paper -- only the first and last lines are cut.
pub fn hullOf(page: u32, lines: []const Bounds, whole: bool) Hull {
    std.debug.assert(lines.len != 0);
    var box: Bounds = .empty;
    for (lines) |l| box = box.unionWith(l);
    var h: Hull = .{ .page = page, .box = box };
    if (whole or lines.len == 1) return h;

    const first = lines[0];
    const last = lines[lines.len - 1];

    // The head's cut comes down the first line to its foot, or only to the
    // top of the highest line after it where that is higher -- a
    // superscript, a tight setting -- so no other line is ever inside it.
    var below = first.min_y;
    for (lines[1..]) |l| below = @max(below, l.max_y);
    below = std.math.clamp(below, box.min_y, box.max_y);
    // And the tail's up the last line to its top, or only to the foot of
    // the lowest line before it where that is lower.
    var above = last.max_y;
    for (lines[0 .. lines.len - 1]) |l| above = @min(above, l.min_y);
    above = std.math.clamp(above, box.min_y, box.max_y);
    // So the two cuts never share a height, and the band between them,
    // empty or not, runs the box's width.
    std.debug.assert(below >= above);

    h.insets = .{
        .head = first.min_x - box.min_x,
        .tail = box.max_x - last.max_x,
        .rise = box.max_y - below,
        .fall = above - box.min_y,
    };
    return h;
}

/// Splits `lines`, in reading order, into runs of one page and one column,
/// and appends the hull of each to `out`.
pub fn hulls(gpa: Allocator, lines: []const Line, whole: bool, out: *std.ArrayList(Hull)) Allocator.Error!void {
    var boxes: std.ArrayList(Bounds) = .empty;
    defer boxes.deinit(gpa);

    var start: usize = 0;
    while (start < lines.len) {
        var end = start + 1;
        while (end < lines.len and lines[end].page == lines[start].page and lines[end].column == lines[start].column) end += 1;

        boxes.clearRetainingCapacity();
        for (lines[start..end]) |l| try boxes.append(gpa, l.box);
        try out.append(gpa, hullOf(lines[start].page, boxes.items, whole));
        start = end;
    }
}

/// One line of a correction: which hull it is in, the bytes of the text it
/// shows, and where it begins, in points.
pub const Row = struct {
    hull: u32,
    from: u32,
    to: u32,
    left: f32,
    baseline: f32,
};

/// Sets `text` through `pieces`, in the order given -- a patch's pieces in
/// reading order -- a row a line, `leading` points apart, at `size` points.
/// `widths` has `advance(cp) f32`, a character's width in ems. Appends the
/// rows to `out` and returns how many bytes of the text they hold, which is
/// less than all of it when the correction is longer than its patch has room
/// for.
///
/// A line is a fifth of the size under its baseline and three quarters over
/// it, as `text.build` measures the words the patch hides, so the first
/// baseline is the first hidden line's own. Breaks fall after the last word
/// that fits; a word too long for any row is broken where the row ends.
///
/// The one way a correction is laid, for the screen and for the PDF alike,
/// so the two break their lines in one place.
pub fn lay(gpa: Allocator, pieces: []const Hull, text: []const u8, size: f32, leading: f32, widths: anytype, out: *std.ArrayList(Row)) Allocator.Error!usize {
    const pitch = if (leading > 0) leading else size * 1.2;
    var at: usize = 0;
    for (pieces, 0..) |h, i| {
        var base = h.box.max_y - 0.75 * size;
        var row: u32 = 0;
        // At least a row a piece, however short the piece, and then as many
        // as fit above its foot.
        while (row == 0 or base - 0.2 * size >= h.box.min_y - 0.5) : ({
            base -= pitch;
            row += 1;
        }) {
            const span = h.across(base - 0.2 * size, base + 0.75 * size);
            const left = span[0];
            const width = span[1] - left;
            // A row starts at a word, not at the space before it.
            while (at < text.len and text[at] == ' ') at += 1;
            const end = fit(text, at, width / size, widths);
            try out.append(gpa, .{ .hull = @intCast(i), .from = @intCast(at), .to = @intCast(end), .left = left, .baseline = base });
            at = end;
        }
    }
    return at;
}

/// Where a row that starts at `from` and is `width` ems wide ends: after the
/// last word that fits, or in the middle of a word too long for any row.
/// Always past `from` when there is text left, so a row too narrow for one
/// letter still moves the text on.
fn fit(text: []const u8, from: usize, width: f32, widths: anytype) usize {
    var pen: f32 = 0;
    var at = from;
    var last_space: ?usize = null;
    while (at < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        const end = @min(text.len, at + n);
        const cp = std.unicode.utf8Decode(text[at..end]) catch ' ';
        pen += widths.advance(cp);
        if (pen > width and at > from) {
            if (cp == ' ') return at;
            return last_space orelse at;
        }
        if (cp == ' ') last_space = at;
        at = end;
    }
    return at;
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;

fn line(x0: f32, y0: f32, x1: f32, y1: f32) Bounds {
    return .fromRect(x0, y0, x1, y1);
}

/// A paragraph's run as a selection gives it: the first line from x0, the
/// whole lines between, the last line to x1, twelve points a line.
fn paragraph(x0: f32, x1: f32, count: usize, buf: []Bounds) []const Bounds {
    for (buf[0..count], 0..) |*l, i| {
        const top = 700 - @as(f32, @floatFromInt(i)) * 12;
        const left: f32 = if (i == 0) x0 else 72;
        const right: f32 = if (i == count - 1) x1 else 540;
        l.* = line(left, top - 10, right, top);
    }
    return buf[0..count];
}

test "one line is a rectangle, and so is a V selection" {
    var buf: [4]Bounds = undefined;
    const one = hullOf(0, paragraph(200, 400, 1, &buf), false);
    try testing.expect(one.insets.isRectangle());
    try testing.expectEqual(line(200, 690, 400, 700), one.box);

    const whole = hullOf(0, paragraph(200, 400, 4, &buf), true);
    try testing.expect(whole.insets.isRectangle());
    try testing.expectEqual(line(72, 654, 540, 700), whole.box);
}

test "a paragraph's hull is its box with the first line's head and the last line's tail cut out" {
    var buf: [4]Bounds = undefined;
    const lines = paragraph(200, 400, 4, &buf);
    const h = hullOf(0, lines, false);

    try testing.expectEqual(line(72, 654, 540, 700), h.box);
    try testing.expectEqual(@as(f32, 128), h.insets.head);
    try testing.expectEqual(@as(f32, 140), h.insets.tail);
    // Down the first line to its foot, which is below the second line's
    // top here; and up the last line to its top.
    try testing.expectEqual(@as(f32, 10), h.insets.rise);
    try testing.expectEqual(@as(f32, 10), h.insets.fall);

    const c = h.corners();
    try testing.expectEqual(Point{ .x = 200, .y = 700 }, c[0]);
    try testing.expectEqual(Point{ .x = 540, .y = 664 }, c[2]);
    try testing.expectEqual(Point{ .x = 400, .y = 664 }, c[3]);
    try testing.expectEqual(Point{ .x = 400, .y = 654 }, c[4]);
    try testing.expectEqual(Point{ .x = 72, .y = 690 }, c[6]);
    try testing.expectEqual(Point{ .x = 200, .y = 690 }, c[7]);
}

test "every selected line is inside its hull, and the cut corners are not" {
    var buf: [4]Bounds = undefined;
    const lines = paragraph(200, 400, 4, &buf);
    const h = hullOf(0, lines, false);
    for (lines) |l| {
        for ([_]Point{
            .{ .x = l.min_x, .y = l.min_y }, .{ .x = l.max_x, .y = l.min_y },
            .{ .x = l.min_x, .y = l.max_y }, .{ .x = l.max_x, .y = l.max_y },
        }) |p| try testing.expect(h.contains(p));
    }
    // The column's top-left and bottom-right corners are cut away.
    try testing.expect(!h.contains(.{ .x = 73, .y = 699 }));
    try testing.expect(!h.contains(.{ .x = 539, .y = 655 }));
    // And the gap under the first line runs the column's width.
    try testing.expect(h.contains(.{ .x = 73, .y = 689 }));
}

test "the hull covers none of the words before the first line's or after the last line's" {
    // The author asked for this: the sloped cut of a convex hull laid a
    // triangle over the foot of the first line's unselected head and the
    // top of the last line's unselected tail. Each cut is square, down the
    // line from where the selection begins and up it from where it ends.
    // Do not slope them again.
    var buf: [4]Bounds = undefined;
    const lines = paragraph(200, 400, 4, &buf);
    const h = hullOf(0, lines, false);
    try testing.expect(!h.contains(.{ .x = 180, .y = 691 }));
    try testing.expect(!h.contains(.{ .x = 199.5, .y = 690.5 }));
    try testing.expect(!h.contains(.{ .x = 420, .y = 663 }));
    try testing.expect(!h.contains(.{ .x = 400.5, .y = 663.5 }));
    // The first line from where it begins, and the last to where it ends.
    try testing.expect(h.contains(.{ .x = 200.5, .y = 690.5 }));
    try testing.expect(h.contains(.{ .x = 399.5, .y = 663.5 }));
}

test "a row is narrowed by a cut only where it reaches into it" {
    var buf: [4]Bounds = undefined;
    const h = hullOf(0, paragraph(200, 400, 4, &buf), false);
    // The first line's own, the second's, the last's, and all of them.
    try testing.expectEqual([2]f32{ 200, 540 }, h.across(690, 700));
    try testing.expectEqual([2]f32{ 72, 540 }, h.across(678, 688));
    try testing.expectEqual([2]f32{ 72, 400 }, h.across(654, 664));
    try testing.expectEqual([2]f32{ 200, 400 }, h.across(654, 700));
    // Into the head's foot by less than the slack, and by more.
    try testing.expectEqual([2]f32{ 72, 540 }, h.across(677.6, 690.4));
    try testing.expectEqual([2]f32{ 200, 540 }, h.across(679, 692));
}

test "lines split by page and by column, one hull a run" {
    const gpa = testing.allocator;
    const lines = [_]Line{
        .{ .page = 2, .column = 1, .box = line(150, 90, 280, 100) },
        .{ .page = 2, .column = 1, .box = line(72, 78, 280, 88) },
        .{ .page = 2, .column = 2, .box = line(320, 690, 540, 700) },
        .{ .page = 2, .column = 2, .box = line(320, 678, 400, 688) },
        .{ .page = 3, .column = 1, .box = line(72, 690, 120, 700) },
    };
    var out: std.ArrayList(Hull) = .empty;
    defer out.deinit(gpa);
    try hulls(gpa, &lines, false, &out);

    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(line(72, 78, 280, 100), out.items[0].box);
    try testing.expectEqual(@as(f32, 78), out.items[0].insets.head);
    try testing.expectEqual(line(320, 678, 540, 700), out.items[1].box);
    try testing.expectEqual(@as(u32, 3), out.items[2].page);
    try testing.expect(out.items[2].insets.isRectangle());
}

/// `contains` with a thousandth of slack, for a corner that lies on a cut
/// and comes out of the insets' subtraction a rounding either side of it.
fn holds(h: Hull, p: Point) bool {
    const e = 1e-3;
    const b = h.box;
    if (p.x < b.min_x - e or p.x > b.max_x + e or p.y < b.min_y - e or p.y > b.max_y + e) return false;
    const i = h.insets;
    if (p.x < b.min_x + i.head - e and p.y > b.max_y - i.rise + e) return false;
    if (p.x > b.max_x - i.tail + e and p.y < b.min_y + i.fall - e) return false;
    return true;
}

test "a correction is laid through its pieces in order, broken at words" {
    const gpa = testing.allocator;
    // Every character half an em: ten points of type sets two characters
    // in ten points of row.
    const half = struct {
        fn advance(_: @This(), _: u21) f32 {
            return 0.5;
        }
    }{};
    const pieces = [_]Hull{
        .{ .box = line(100, 676, 150, 700) },
        .{ .page = 1, .box = line(100, 690, 200, 700) },
    };
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    const text = "one two three fours";
    const laid = try lay(gpa, &pieces, text, 10, 12, half, &rows);

    try testing.expectEqual(text.len, laid);
    // Ten characters a row on the first piece, two rows; twenty on the
    // second, one.
    try testing.expectEqual(@as(usize, 3), rows.items.len);
    try testing.expectEqualStrings("one two", text[rows.items[0].from..rows.items[0].to]);
    try testing.expectEqualStrings("three", text[rows.items[1].from..rows.items[1].to]);
    try testing.expectEqualStrings("fours", text[rows.items[2].from..rows.items[2].to]);
    try testing.expectEqual(@as(u32, 1), rows.items[2].hull);
    // The first baseline is the first line's own: three quarters of the
    // size under the top.
    try testing.expectEqual(@as(f32, 692.5), rows.items[0].baseline);
    try testing.expectEqual(@as(f32, 680.5), rows.items[1].baseline);

    // What does not fit is not laid.
    rows.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 14), try lay(gpa, pieces[0..1], "abc defghijklmnopqrstuvwxyz0123456789", 10, 12, half, &rows));
    // And a word longer than its row is broken where the row ends.
    try testing.expectEqual(@as(u32, 14), rows.items[1].to);
}

test "a hull holds every line it is made of, and not the first's head or the last's tail, however ragged" {
    var prng: std.Random.DefaultPrng = .init(0x9a7c4);
    const r = prng.random();
    var buf: [12]Bounds = undefined;
    for (0..2000) |_| {
        const n = r.intRangeAtMost(usize, 2, buf.len);
        var top: f32 = 700;
        for (buf[0..n]) |*l| {
            // Ragged edges, uneven leading, and lines that overlap the one
            // above, as a superscript or a tight setting makes them.
            const h = 6 + r.float(f32) * 10;
            const x0 = 60 + r.float(f32) * 300;
            const x1 = x0 + 5 + r.float(f32) * 300;
            l.* = line(x0, top - h, x1, top);
            top -= h * (0.6 + r.float(f32));
        }
        const lines = buf[0..n];
        const hull = hullOf(0, lines, false);
        for (lines) |l| {
            for ([_]Point{
                .{ .x = l.min_x, .y = l.min_y }, .{ .x = l.max_x, .y = l.min_y },
                .{ .x = l.min_x, .y = l.max_y }, .{ .x = l.max_x, .y = l.max_y },
            }) |p| try testing.expect(holds(hull, p));
        }

        // Just before the first line begins, at a height of it no other
        // line reaches: not covered. Nor just after the last line ends.
        const first = lines[0];
        const last = lines[n - 1];
        var highest = -std.math.inf(f32);
        for (lines[1..]) |l| highest = @max(highest, l.max_y);
        const foot = @max(first.min_y, highest);
        if (first.max_y > foot + 0.01 and first.min_x > hull.box.min_x + 0.01) {
            try testing.expect(!hull.contains(.{ .x = first.min_x - 0.005, .y = (first.max_y + foot) / 2 }));
        }
        var lowest = std.math.inf(f32);
        for (lines[0 .. n - 1]) |l| lowest = @min(lowest, l.min_y);
        const head = @min(last.max_y, lowest);
        if (last.min_y < head - 0.01 and last.max_x < hull.box.max_x - 0.01) {
            try testing.expect(!hull.contains(.{ .x = last.max_x + 0.005, .y = (last.min_y + head) / 2 }));
        }
    }
}
