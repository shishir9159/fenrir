//! The canvas: comments as cards on an unbounded plane, and a camera over it.
//!
//! A card is a comment shown on the plane, never a node of its own. It names
//! the annotation by page and `/NM` (`pagedata.Name`) and holds only where it
//! sits and how big it is; what it says, and who wrote it, are the
//! annotation's. So taking a card off the canvas is not deleting a comment,
//! and a card whose comment is missing is still a card.
//!
//! Nothing here draws, parses a file or reads a key. `read.zig` drives it,
//! which is what lets every rule below -- where a new card goes, which card
//! is under a point -- be a test.
//!
//! ## Space
//!
//! Canvas space is points with y **down**, as the screen is, and unlike a
//! page's. A page's y rises because PDF's does; a plane that is only ever
//! looked at through a camera has no reason to, and a flipped one would
//! make every card's position the negative of what a reader sees.
//!
//! Positions are whole points, and sizes whole points too. That is what the
//! page data holds (a few bytes a card), so a card moved to 12.4 and a card
//! moved to 12 are the same card after a save, and the model says so
//! before the save rather than after.
//!
//! ## Sizes are stored
//!
//! A card's height is a number the file holds, not one measured from its
//! text. Measured, it would come out a different height on a machine with
//! another face, and the card below it would overlap. Width 0 and height 0
//! mean "the default"; `Card.width` and `Card.height` say which.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gelgja = @import("../gelgja.zig");
const pagedata = @import("pagedata.zig");
const Layout = @import("Layout.zig");

const Bounds = gelgja.Bounds;
const Point = gelgja.Point;
const Name = pagedata.Name;
/// Which way, spelled as the windows spell it: `hjkl` mean the same thing in
/// the canvas as between windows.
pub const Side = Layout.Side;

const Canvas = @This();

pub const default_width: u16 = 220;
pub const default_height: u16 = 96;
/// The space left between a card and the one placed beside it, in points.
pub const gap: i32 = 16;
/// Magnitude a position is held to. Far beyond any plane a person drags a
/// card across, and small enough that `i32` arithmetic on it cannot wrap.
const reach: f32 = 1_000_000;

pub const Card = struct {
    /// The page of the annotation, which is also the page whose data holds
    /// this card.
    page: u32,
    name: Name,
    /// Top-left, in canvas points.
    x: i32 = 0,
    y: i32 = 0,
    /// 0 is the default.
    w: u16 = 0,
    h: u16 = 0,
    /// Off the canvas: the comment is in the PDF, and the card is not shown.
    off: bool = false,
    /// Its own colour, not the annotation's. `swatch` means nothing without
    /// it.
    own_colour: bool = false,
    swatch: u8 = 0,

    pub fn width(c: Card) u16 {
        return if (c.w == 0) default_width else c.w;
    }

    pub fn height(c: Card) u16 {
        return if (c.h == 0) default_height else c.h;
    }

    pub fn box(c: Card) Bounds {
        const x: f32 = @floatFromInt(c.x);
        const y: f32 = @floatFromInt(c.y);
        return .{ .min_x = x, .min_y = y, .max_x = x + @as(f32, @floatFromInt(c.width())), .max_y = y + @as(f32, @floatFromInt(c.height())) };
    }

    pub fn centre(c: Card) Point {
        const b = c.box();
        return .{ .x = (b.min_x + b.max_x) / 2, .y = (b.min_y + b.max_y) / 2 };
    }
};

/// Where the canvas is looked at from: the canvas point at the middle of the
/// pane, and the scale.
pub const Camera = struct {
    x: f32 = 0,
    y: f32 = 0,
    zoom: f32 = 1,

    pub const min_zoom: f32 = 0.1;
    pub const max_zoom: f32 = 8;
    /// One `+` or `-` press. A ratio and not a step, so the same number of
    /// presses undoes itself at any zoom.
    pub const ratio: f32 = 1.25;

    pub fn toScreen(cam: Camera, view: Bounds, p: Point) Point {
        return .{
            .x = (view.min_x + view.max_x) / 2 + (p.x - cam.x) * cam.zoom,
            .y = (view.min_y + view.max_y) / 2 + (p.y - cam.y) * cam.zoom,
        };
    }

    pub fn toCanvas(cam: Camera, view: Bounds, p: Point) Point {
        return .{
            .x = cam.x + (p.x - (view.min_x + view.max_x) / 2) / cam.zoom,
            .y = cam.y + (p.y - (view.min_y + view.max_y) / 2) / cam.zoom,
        };
    }

    /// What of the plane `view` shows.
    pub fn seen(cam: Camera, view: Bounds) Bounds {
        const a = cam.toCanvas(view, .{ .x = view.min_x, .y = view.min_y });
        const b = cam.toCanvas(view, .{ .x = view.max_x, .y = view.max_y });
        return .fromRect(a.x, a.y, b.x, b.y);
    }

    fn clamped(z: f32) f32 {
        return std.math.clamp(z, min_zoom, max_zoom);
    }
};

gpa: Allocator,
/// In drawing order, so the last card is the topmost, and the one a click
/// finds first.
cards: std.ArrayList(Card) = .empty,
/// Owns the text of every `Name.other` a card holds.
names: std.heap.ArenaAllocator,
camera: Camera = .{},
/// Whether the camera has been pointed at the cards. A canvas shown for the
/// first time frames what it has, rather than showing the plane's origin
/// and leaving cards off the edge; after that the camera is the reader's.
framed: bool = false,
/// The card keys act on. Never an off-canvas card.
selected: ?u32 = null,
/// Counts every change a save or a layout must notice: a card added, moved,
/// resized or taken off. The camera and the selection are not among them,
/// because looking is not editing.
revision: u64 = 0,

pub fn init(gpa: Allocator) Canvas {
    return .{ .gpa = gpa, .names = .init(gpa) };
}

pub fn deinit(c: *Canvas) void {
    c.cards.deinit(c.gpa);
    c.names.deinit();
    c.* = undefined;
}

/// Index of the card for the annotation `name` on `page`.
pub fn find(c: *const Canvas, page: u32, name: Name) ?u32 {
    for (c.cards.items, 0..) |card, i| {
        if (card.page == page and card.name.eql(name)) return @intCast(i);
    }
    return null;
}

/// How many cards are shown.
pub fn shown(c: *const Canvas) usize {
    var n: usize = 0;
    for (c.cards.items) |card| n += @intFromBool(!card.off);
    return n;
}

/// Takes a card that already knows where it is, as one read from a page's
/// data does. The card is copied, and so is its name's text. A card for an
/// annotation the canvas already holds is refused with its index, and not
/// added twice.
pub fn put(c: *Canvas, card: Card) Allocator.Error!u32 {
    if (c.find(card.page, card.name)) |i| return i;
    var own = card;
    switch (card.name) {
        .fenrir => {},
        .other => |s| own.name = .{ .other = try c.names.allocator().dupe(u8, s) },
    }
    own.x = snap(@floatFromInt(card.x));
    own.y = snap(@floatFromInt(card.y));
    try c.cards.append(c.gpa, own);
    c.revision +%= 1;
    return @intCast(c.cards.items.len - 1);
}

/// A card for a comment that has none, put where the rule says.
///
/// **Placement.** Beside the last card from the same page, so a page's
/// comments read as a row; otherwise at the first free spot near the
/// middle of what the camera shows. It never lands on another card: a card
/// hidden under another is a comment the reader cannot find.
pub fn add(c: *Canvas, page: u32, name: Name) Allocator.Error!u32 {
    if (c.find(page, name)) |i| return i;
    var card: Card = .{ .page = page, .name = name };
    const at = c.place(page, card.width(), card.height());
    card.x = at.x;
    card.y = at.y;
    return c.put(card);
}

pub const Spot = struct { x: i32, y: i32 };

/// Where a card `w` by `h` would go, for the comment of `page`.
pub fn place(c: *const Canvas, page: u32, w: u16, h: u16) Spot {
    var want: Spot = .{
        .x = snap(c.camera.x - @as(f32, @floatFromInt(w)) / 2),
        .y = snap(c.camera.y - @as(f32, @floatFromInt(h)) / 2),
    };
    var i = c.cards.items.len;
    while (i > 0) {
        i -= 1;
        const prev = c.cards.items[i];
        if (prev.off or prev.page != page) continue;
        want = .{ .x = prev.x + @as(i32, prev.width()) + gap, .y = prev.y };
        break;
    }
    return c.freeSpot(want, w, h);
}

/// `want` if a card there touches no other, else the nearest free cell of
/// the grid the card's own size and the gap make, ring on ring about it.
fn freeSpot(c: *const Canvas, want: Spot, w: u16, h: u16) Spot {
    if (c.vacant(want, w, h)) return want;
    const sx: i32 = @as(i32, w) + gap;
    const sy: i32 = @as(i32, h) + gap;
    // Dense by then, and a ring is eight cells a step of radius, each
    // tested against every card: past a dozen rings the answer is below.
    const rings: i32 = @intCast(@min(c.cards.items.len + 1, 12));
    var r: i32 = 1;
    while (r <= rings) : (r += 1) {
        var best: ?Spot = null;
        var best_d: i64 = 0;
        var dy = -r;
        while (dy <= r) : (dy += 1) {
            var dx = -r;
            while (dx <= r) : (dx += 1) {
                if (@max(@abs(dx), @abs(dy)) != r) continue;
                const cand: Spot = .{ .x = want.x + dx * sx, .y = want.y + dy * sy };
                if (!c.vacant(cand, w, h)) continue;
                const d = @as(i64, dx) * dx + @as(i64, dy) * dy;
                if (best == null or d < best_d) {
                    best = cand;
                    best_d = d;
                }
            }
        }
        if (best) |b| return b;
    }
    // Always free: past everything there is.
    const all = c.extent();
    if (all.isEmpty()) return want;
    return .{ .x = snap(all.max_x) + gap, .y = snap(all.min_y) };
}

fn vacant(c: *const Canvas, at: Spot, w: u16, h: u16) bool {
    const x: f32 = @floatFromInt(at.x);
    const y: f32 = @floatFromInt(at.y);
    const b: Bounds = .{ .min_x = x, .min_y = y, .max_x = x + @as(f32, @floatFromInt(w)), .max_y = y + @as(f32, @floatFromInt(h)) };
    for (c.cards.items) |card| {
        if (card.off) continue;
        if (overlaps(card.box(), b)) return false;
    }
    return true;
}

/// Strictly: boxes that share an edge do not overlap.
fn overlaps(a: Bounds, b: Bounds) bool {
    return a.min_x < b.max_x and b.min_x < a.max_x and a.min_y < b.max_y and b.min_y < a.max_y;
}

/// A position as the page data holds it: a whole point, within reach.
pub fn snap(v: f32) i32 {
    if (std.math.isNan(v)) return 0;
    return @intFromFloat(@round(std.math.clamp(v, -reach, reach)));
}

/// Moves card `i` so its corner is at `x`, `y`, rounded to whole points. A
/// drag calls it with where the card's corner would be under the pointer, so
/// the rounding does not accumulate across a drag the way a sum of rounded
/// steps would.
pub fn moveTo(c: *Canvas, i: u32, x: f32, y: f32) void {
    const card = &c.cards.items[i];
    const nx = snap(x);
    const ny = snap(y);
    if (nx == card.x and ny == card.y) return;
    card.x = nx;
    card.y = ny;
    c.revision +%= 1;
}

/// Moves card `i` by whole points.
pub fn moveBy(c: *Canvas, i: u32, dx: i32, dy: i32) void {
    const card = c.cards.items[i];
    c.moveTo(i, @floatFromInt(card.x +| dx), @floatFromInt(card.y +| dy));
}

pub fn resize(c: *Canvas, i: u32, w: u16, h: u16) void {
    const card = &c.cards.items[i];
    if (card.w == w and card.h == h) return;
    card.w = w;
    card.h = h;
    c.revision +%= 1;
}

/// Shows or hides card `i`. A hidden card keeps its place, so it comes back
/// where it was; and it cannot stay selected.
pub fn setOff(c: *Canvas, i: u32, off: bool) void {
    const card = &c.cards.items[i];
    if (card.off == off) return;
    card.off = off;
    if (off and c.selected == i) c.selected = null;
    c.revision +%= 1;
}

/// Selects card `i`, or nothing. A card taken off cannot be selected.
pub fn select(c: *Canvas, i: ?u32) void {
    if (i) |k| {
        if (k >= c.cards.items.len or c.cards.items[k].off) return;
    }
    c.selected = i;
}

// -- by keyboard --------------------------------------------------------------

/// The card nearest `from` in a direction, or null when there is none that
/// way.
///
/// By the cards' middles, and not their edges: a wide card's edge is far
/// nearer than its middle and would win against a card that is plainly
/// where the reader means. A card counts only if its middle is past `from`'s
/// in that direction; of those, the nearest in that direction, with the
/// distance off to one side counted double so that the card straight along
/// beats one that is nearer but off to the side. Ties go to the earlier
/// card, which is the one made first.
pub fn toward(c: *const Canvas, from: u32, side: Side) ?u32 {
    const p = c.cards.items[from].centre();
    var best: ?u32 = null;
    var best_score: f32 = 0;
    for (c.cards.items, 0..) |card, i| {
        if (card.off or i == from) continue;
        const q = card.centre();
        const dx = q.x - p.x;
        const dy = q.y - p.y;
        const along: f32, const across: f32 = switch (side) {
            .right => .{ dx, @abs(dy) },
            .left => .{ -dx, @abs(dy) },
            .down => .{ dy, @abs(dx) },
            .up => .{ -dy, @abs(dx) },
        };
        if (along <= 0) continue;
        const score = along + 2 * across;
        if (best == null or score < best_score) {
            best = @intCast(i);
            best_score = score;
        }
    }
    return best;
}

/// The card whose middle is nearest a canvas point, which is what the first
/// `hjkl` takes when nothing is selected: the one nearest the middle of
/// what is on screen.
pub fn nearest(c: *const Canvas, p: Point) ?u32 {
    var best: ?u32 = null;
    var best_d: f32 = 0;
    for (c.cards.items, 0..) |card, i| {
        if (card.off) continue;
        const q = card.centre();
        const d = (q.x - p.x) * (q.x - p.x) + (q.y - p.y) * (q.y - p.y);
        if (best == null or d < best_d) {
            best = @intCast(i);
            best_d = d;
        }
    }
    return best;
}

/// `hjkl`: the selection goes to the nearest card that way. With nothing
/// selected it takes the card nearest the middle of the pane, whichever key
/// it was, since there is no "that way" from nowhere. The pane's camera
/// follows it (`reveal`). True when the selection changed.
pub fn selectToward(c: *Canvas, view: Bounds, side: Side) bool {
    const was = c.selected;
    if (c.selected) |from| {
        if (c.toward(from, side)) |to| c.selected = to;
    } else {
        c.selected = c.nearest(.{ .x = c.camera.x, .y = c.camera.y });
    }
    if (c.selected) |i| c.reveal(view, i);
    return c.selected != was;
}

/// How far `HJKL` moves a card: about a dozen pixels of the screen at any
/// zoom, in whole points, as positions are. A fixed number of points would
/// be a crawl zoomed out and a lurch zoomed in.
pub fn step(zoom: f32) i32 {
    return @max(1, snap(12 / zoom));
}

/// `HJKL`: the selected card moves one `step` that way, and stays in view.
pub fn nudgeSelected(c: *Canvas, view: Bounds, side: Side) bool {
    const i = c.selected orelse return false;
    const by = step(c.camera.zoom);
    switch (side) {
        .left => c.moveBy(i, -by, 0),
        .right => c.moveBy(i, by, 0),
        .up => c.moveBy(i, 0, -by),
        .down => c.moveBy(i, 0, by),
    }
    c.reveal(view, i);
    return true;
}

/// Moves the camera, and no further than it has to, until card `i` is in
/// view with a margin round it; or onto its middle when it is bigger than
/// the view. A selection that has run off the screen is one nobody can
/// see move.
pub fn reveal(c: *Canvas, view: Bounds, i: u32) void {
    const seen = c.camera.seen(view);
    const b = c.cards.items[i].box();
    const margin = 16 / c.camera.zoom;
    if (b.max_x - b.min_x + 2 * margin > seen.max_x - seen.min_x) {
        c.camera.x = (b.min_x + b.max_x) / 2;
    } else if (b.min_x < seen.min_x + margin) {
        c.camera.x -= seen.min_x + margin - b.min_x;
    } else if (b.max_x > seen.max_x - margin) {
        c.camera.x += b.max_x - (seen.max_x - margin);
    }
    if (b.max_y - b.min_y + 2 * margin > seen.max_y - seen.min_y) {
        c.camera.y = (b.min_y + b.max_y) / 2;
    } else if (b.min_y < seen.min_y + margin) {
        c.camera.y -= seen.min_y + margin - b.min_y;
    } else if (b.max_y > seen.max_y - margin) {
        c.camera.y += b.max_y - (seen.max_y - margin);
    }
}

/// Puts back every card that was taken off, where it was.
pub fn restore(c: *Canvas) usize {
    var n: usize = 0;
    for (c.cards.items) |*card| {
        if (!card.off) continue;
        card.off = false;
        n += 1;
    }
    if (n != 0) c.revision +%= 1;
    return n;
}

// -- looking ------------------------------------------------------------------

/// The box of every card shown, or empty.
pub fn extent(c: *const Canvas) Bounds {
    var all: Bounds = .empty;
    for (c.cards.items) |card| {
        if (!card.off) all = all.unionWith(card.box());
    }
    return all;
}

/// The topmost card under the device point `p` in `view`, if any.
pub fn hit(c: *const Canvas, view: Bounds, p: Point) ?u32 {
    const at = c.camera.toCanvas(view, p);
    var i = c.cards.items.len;
    while (i > 0) {
        i -= 1;
        const card = c.cards.items[i];
        if (card.off) continue;
        const b = card.box();
        if (at.x >= b.min_x and at.x < b.max_x and at.y >= b.min_y and at.y < b.max_y) return @intCast(i);
    }
    return null;
}

/// Fills `out` with the cards `view` shows any of, in drawing order, before
/// a box is built for any of them. `out` is the caller's, cleared first, so
/// the frame allocates nothing once it has been the size it needs.
pub fn visible(c: *const Canvas, gpa: Allocator, view: Bounds, out: *std.ArrayList(u32)) Allocator.Error!void {
    out.clearRetainingCapacity();
    const seen = c.camera.seen(view);
    for (c.cards.items, 0..) |card, i| {
        if (card.off) continue;
        if (overlaps(card.box(), seen)) try out.append(gpa, @intCast(i));
    }
}

/// Pans by a device distance: the plane follows the pointer.
pub fn pan(c: *Canvas, dx: f32, dy: f32) void {
    c.camera.x -= dx / c.camera.zoom;
    c.camera.y -= dy / c.camera.zoom;
}

/// Scales by `factor` about the device point `about`, which stays where it
/// is on the screen: zooming into what the pointer is on, not into the
/// middle.
pub fn zoomAt(c: *Canvas, view: Bounds, factor: f32, about: Point) void {
    const before = c.camera.toCanvas(view, about);
    c.camera.zoom = Camera.clamped(c.camera.zoom * factor);
    const after = c.camera.toCanvas(view, about);
    c.camera.x += before.x - after.x;
    c.camera.y += before.y - after.y;
}

/// Centres the camera on the card `i`.
pub fn centreOn(c: *Canvas, i: u32) void {
    const p = c.cards.items[i].centre();
    c.camera.x = p.x;
    c.camera.y = p.y;
}

/// Zooms and pans to show every card with a margin, as `0` does. With none,
/// the camera goes home. Never past the true size: one card alone is not
/// blown up to fill the pane.
pub fn fit(c: *Canvas, view: Bounds) void {
    c.framed = true;
    const all = c.extent();
    if (all.isEmpty()) {
        c.camera = .{};
        return;
    }
    const margin: f32 = 0.92;
    const w = @max(all.max_x - all.min_x, 1);
    const h = @max(all.max_y - all.min_y, 1);
    const zx = (view.max_x - view.min_x) * margin / w;
    const zy = (view.max_y - view.min_y) * margin / h;
    c.camera = .{
        .x = (all.min_x + all.max_x) / 2,
        .y = (all.min_y + all.max_y) / 2,
        .zoom = Camera.clamped(@min(zx, zy, 1)),
    };
}

// -- page data ------------------------------------------------------------------

/// Takes the cards that the data of `page` holds. A card names its
/// annotation by a step from the page the data is on, and is put on the
/// annotation's page, which is where a save writes it again. One that steps
/// off the document is dropped: there is no page for it to be on.
pub fn load(c: *Canvas, page: u32, d: pagedata.Data) Allocator.Error!void {
    for (d.cards) |pc| {
        const ref = d.references[pc.ref];
        const on = std.math.cast(u32, @as(i64, page) + ref.step) orelse continue;
        _ = try c.put(.{
            .page = on,
            .name = ref.name,
            .x = pc.x,
            .y = pc.y,
            .w = pc.w,
            .h = pc.h,
            .off = pc.off,
            .own_colour = pc.swatch != null,
            .swatch = pc.swatch orelse 0,
        });
    }
}

/// The cards that live on `page`, as the data of that page holds them,
/// named through `refs`, which the data's other sections share. Both are
/// the caller's, in an arena: the names point into this canvas.
pub fn cardsOn(c: *const Canvas, a: Allocator, page: u32, refs: *std.ArrayList(pagedata.Reference), out: *std.ArrayList(pagedata.Card)) Allocator.Error!void {
    for (c.cards.items) |card| {
        if (card.page != page) continue;
        try out.append(a, .{
            .ref = try pagedata.refer(a, refs, 0, card.name),
            .x = card.x,
            .y = card.y,
            .w = card.w,
            .h = card.h,
            .off = card.off,
            .swatch = if (card.own_colour) card.swatch else null,
        });
    }
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;

fn nm(n: u64) Name {
    return .{ .fenrir = n };
}

const pane: Bounds = .fromRect(0, 0, 800, 600);

test "a new card goes beside the last from its page, and never on another" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();

    const a = try c.add(0, nm(1));
    const b = try c.add(0, nm(2));
    const d = try c.add(0, nm(3));
    try testing.expectEqual(@as(i32, c.cards.items[a].x + default_width + gap), c.cards.items[b].x);
    try testing.expectEqual(c.cards.items[a].y, c.cards.items[b].y);
    try testing.expectEqual(@as(i32, c.cards.items[b].x + default_width + gap), c.cards.items[d].x);

    // Another page starts near the camera, and finds the first free spot.
    const e = try c.add(1, nm(4));
    try testing.expect(!overlaps(c.cards.items[e].box(), c.cards.items[a].box()));
    // The same comment twice is the same card.
    try testing.expectEqual(a, try c.add(0, nm(1)));
    try testing.expectEqual(@as(usize, 4), c.cards.items.len);
}

test "two hundred cards in a crowd never overlap, whatever order they come in" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    var rng: std.Random.DefaultPrng = .init(0xca71);
    const r = rng.random();
    for (0..200) |n| {
        const i = try c.add(r.uintLessThan(u32, 7), nm(n + 1));
        // Some resized after they land, as a card is once its text is measured.
        if (r.boolean()) c.resize(i, 120 + r.uintLessThan(u16, 300), 40 + r.uintLessThan(u16, 200));
    }
    // Resizing is the author's to do and can overlap; placement is what is
    // pinned, so check a fresh card against everything.
    const last = try c.add(3, nm(1000));
    for (c.cards.items, 0..) |card, i| {
        if (i == last) continue;
        try testing.expect(!overlaps(card.box(), c.cards.items[last].box()));
    }
    // And the plain case, in a fresh canvas with equal cards.
    var d: Canvas = .init(testing.allocator);
    defer d.deinit();
    for (0..200) |n| _ = try d.add(r.uintLessThan(u32, 7), nm(n + 1));
    for (d.cards.items, 0..) |x, i| {
        for (d.cards.items[i + 1 ..]) |y| try testing.expect(!overlaps(x.box(), y.box()));
    }
}

test "a card off the canvas gives its place up, and keeps it" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    const a = try c.add(0, nm(1));
    const at = c.cards.items[a];
    c.select(a);
    try testing.expectEqual(@as(?u32, a), c.selected);
    c.setOff(a, true);
    try testing.expectEqual(@as(?u32, null), c.selected);
    // It cannot be selected while it is off, nor hit, nor placed around.
    c.select(a);
    try testing.expectEqual(@as(?u32, null), c.selected);
    try testing.expectEqual(@as(?u32, null), c.hit(pane, .{ .x = 400, .y = 300 }));
    try testing.expectEqual(@as(usize, 0), c.shown());
    const b = try c.add(1, nm(2));
    try testing.expectEqual(at.x, c.cards.items[b].x);
    c.setOff(a, false);
    try testing.expectEqual(at.x, c.cards.items[a].x);
    try testing.expectEqual(at.y, c.cards.items[a].y);
}

test "positions are whole points, rounded once from where the pointer is" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    const a = try c.add(0, nm(1));
    const rev = c.revision;
    c.moveTo(a, 12.4, -7.6);
    try testing.expectEqual(@as(i32, 12), c.cards.items[a].x);
    try testing.expectEqual(@as(i32, -8), c.cards.items[a].y);
    try testing.expect(c.revision != rev);
    // The same point again is not a change: a save has nothing to write.
    const rev2 = c.revision;
    c.moveTo(a, 12.2, -7.7);
    try testing.expectEqual(rev2, c.revision);
    // Nothing the pointer can say takes a card out of reach.
    c.moveTo(a, std.math.inf(f32), std.math.nan(f32));
    try testing.expectEqual(@as(i32, 1_000_000), c.cards.items[a].x);
    try testing.expectEqual(@as(i32, 0), c.cards.items[a].y);
    c.moveBy(a, std.math.maxInt(i32), 5);
    try testing.expectEqual(@as(i32, 1_000_000), c.cards.items[a].x);
}

test "the topmost card under a point is the one hit" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    const under = try c.put(.{ .page = 0, .name = nm(1), .x = 0, .y = 0, .w = 200, .h = 100 });
    const over = try c.put(.{ .page = 0, .name = nm(2), .x = 100, .y = 50, .w = 200, .h = 100 });
    // The camera is at the origin, so the middle of the pane is canvas (0, 0).
    const mid = Point{ .x = 400, .y = 300 };
    try testing.expectEqual(@as(?u32, under), c.hit(pane, mid));
    try testing.expectEqual(@as(?u32, over), c.hit(pane, .{ .x = 400 + 150, .y = 300 + 75 }));
    try testing.expectEqual(@as(?u32, null), c.hit(pane, .{ .x = 10, .y = 10 }));
    // The far edge is outside: a card 200 wide does not reach 200.
    try testing.expectEqual(@as(?u32, null), c.hit(pane, .{ .x = 400 - 1, .y = 300 }));
    try testing.expectEqual(@as(?u32, under), c.hit(pane, .{ .x = 400 + 99, .y = 300 + 40 }));
}

test "zooming about the pointer leaves what is under it where it is" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    c.camera = .{ .x = 130, .y = -40, .zoom = 1.5 };
    const about = Point{ .x = 210, .y = 480 };
    const under = c.camera.toCanvas(pane, about);
    c.zoomAt(pane, 1.25, about);
    c.zoomAt(pane, 1.25, about);
    const now = c.camera.toScreen(pane, under);
    try testing.expectApproxEqAbs(about.x, now.x, 0.01);
    try testing.expectApproxEqAbs(about.y, now.y, 0.01);
    // And never past the ends.
    for (0..80) |_| c.zoomAt(pane, Camera.ratio, about);
    try testing.expectEqual(Camera.max_zoom, c.camera.zoom);
    for (0..160) |_| c.zoomAt(pane, 1 / Camera.ratio, about);
    try testing.expectEqual(Camera.min_zoom, c.camera.zoom);
}

test "panning follows the pointer at any zoom" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    c.camera.zoom = 2;
    const p = c.camera.toCanvas(pane, .{ .x = 100, .y = 100 });
    c.pan(30, -20);
    const now = c.camera.toScreen(pane, p);
    try testing.expectApproxEqAbs(@as(f32, 130), now.x, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 80), now.y, 0.001);
}

test "fit shows every card, and only those on the canvas" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    c.fit(pane);
    try testing.expectEqual(@as(f32, 1), c.camera.zoom);

    _ = try c.put(.{ .page = 0, .name = nm(1), .x = -1000, .y = 0 });
    _ = try c.put(.{ .page = 0, .name = nm(2), .x = 1000, .y = 800 });
    const far = try c.put(.{ .page = 0, .name = nm(3), .x = 90_000, .y = 0 });
    c.setOff(far, true);
    c.fit(pane);
    const seen = c.camera.seen(pane);
    for (c.cards.items) |card| {
        if (card.off) continue;
        const b = card.box();
        try testing.expect(b.min_x >= seen.min_x and b.max_x <= seen.max_x);
        try testing.expect(b.min_y >= seen.min_y and b.max_y <= seen.max_y);
    }
}

test "only the cards the pane shows are built" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    const near = try c.put(.{ .page = 0, .name = nm(1), .x = -100, .y = -50 });
    _ = try c.put(.{ .page = 0, .name = nm(2), .x = 3500, .y = 0 });
    const half = try c.put(.{ .page = 0, .name = nm(3), .x = 350, .y = 0 });
    const gone = try c.put(.{ .page = 0, .name = nm(4), .x = 0, .y = 0 });
    c.setOff(gone, true);

    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(testing.allocator);
    try c.visible(testing.allocator, pane, &out);
    try testing.expectEqualSlices(u32, &.{ near, half }, out.items);
    // Zoomed out far enough, the far one shows.
    c.camera.zoom = 0.1;
    try c.visible(testing.allocator, pane, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
}

test "another program's name is kept past the string it came in" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    var buf = [_]u8{ 'a', 'b', 'c' };
    const i = try c.put(.{ .page = 2, .name = .{ .other = &buf } });
    buf[0] = 'z';
    try testing.expect(c.cards.items[i].name.eql(.{ .other = "abc" }));
    try testing.expectEqual(@as(?u32, i), c.find(2, .{ .other = "abc" }));
    try testing.expectEqual(@as(?u32, null), c.find(3, .{ .other = "abc" }));
}

test "a page's cards go out as page data and come back as the same cards" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    _ = try c.put(.{ .page = 4, .name = nm(2), .x = -30, .y = 12, .w = 260, .h = 140, .own_colour = true, .swatch = 3 });
    _ = try c.put(.{ .page = 4, .name = .{ .other = "imported" }, .x = 250, .y = 12, .off = true });
    _ = try c.put(.{ .page = 5, .name = nm(9), .x = 1, .y = 1 });

    var refs: std.ArrayList(pagedata.Reference) = .empty;
    var cards: std.ArrayList(pagedata.Card) = .empty;
    try c.cardsOn(a, 4, &refs, &cards);
    try testing.expectEqual(@as(usize, 2), cards.items.len);
    const bytes = try pagedata.encode(a, .{ .references = refs.items, .cards = cards.items });

    var again: Canvas = .init(testing.allocator);
    defer again.deinit();
    try again.load(4, try pagedata.decode(a, bytes));
    try testing.expectEqual(@as(usize, 2), again.cards.items.len);
    for (again.cards.items, c.cards.items[0..2]) |x, y| {
        try testing.expect(x.name.eql(y.name));
        try testing.expectEqual(y.page, x.page);
        try testing.expectEqual(y.x, x.x);
        try testing.expectEqual(y.w, x.w);
        try testing.expectEqual(y.off, x.off);
        try testing.expectEqual(y.own_colour, x.own_colour);
        try testing.expectEqual(y.swatch, x.swatch);
    }
    // Loading the same data again adds nothing.
    try again.load(4, try pagedata.decode(a, bytes));
    try testing.expectEqual(@as(usize, 2), again.cards.items.len);
}

test "a card stepping off the document is dropped, one stepping within it follows" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refs = [_]pagedata.Reference{
        .{ .step = -3, .name = .{ .fenrir = 1 } },
        .{ .step = 2, .name = .{ .fenrir = 2 } },
    };
    const cards = [_]pagedata.Card{ .{ .ref = 0 }, .{ .ref = 1 } };
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try c.load(1, .{ .references = &refs, .cards = &cards });
    try testing.expectEqual(@as(usize, 1), c.cards.items.len);
    try testing.expectEqual(@as(u32, 3), c.cards.items[0].page);
}

test "fit never blows one small card up past its true size, and marks the camera as pointed" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try testing.expect(!c.framed);
    _ = try c.put(.{ .page = 0, .name = nm(1), .x = 300, .y = 200 });
    c.fit(pane);
    try testing.expect(c.framed);
    try testing.expectEqual(@as(f32, 1), c.camera.zoom);
    // Centred on the card.
    const mid = c.cards.items[0].centre();
    try testing.expectEqual(mid.x, c.camera.x);
    try testing.expectEqual(mid.y, c.camera.y);
}

/// Nine cards in three rows of three, `pitch` points apart, numbered 0..8
/// along the rows.
fn grid(c: *Canvas, pitch: i32) !void {
    for (0..9) |n| {
        const col: i32 = @intCast(n % 3);
        const row: i32 = @intCast(n / 3);
        _ = try c.put(.{ .page = 0, .name = nm(n + 1), .x = col * pitch, .y = row * pitch });
    }
}

test "hjkl find the card that is plainly that way, not merely the nearest edge" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try grid(&c, 300);
    try testing.expectEqual(@as(?u32, 5), c.toward(4, .right));
    try testing.expectEqual(@as(?u32, 3), c.toward(4, .left));
    try testing.expectEqual(@as(?u32, 7), c.toward(4, .down));
    try testing.expectEqual(@as(?u32, 1), c.toward(4, .up));
    // Nothing past the ends.
    try testing.expectEqual(@as(?u32, null), c.toward(0, .left));
    try testing.expectEqual(@as(?u32, null), c.toward(0, .up));
    try testing.expectEqual(@as(?u32, null), c.toward(8, .right));
    try testing.expectEqual(@as(?u32, null), c.toward(8, .down));

    // A card a little further along, straight, beats one nearer and off to
    // the side; and one taken off the canvas is not there to be found.
    _ = try c.put(.{ .page = 0, .name = nm(20), .x = 700, .y = 300 });
    _ = try c.put(.{ .page = 0, .name = nm(21), .x = 560, .y = 420 });
    try testing.expectEqual(@as(?u32, 5), c.toward(4, .right));
    c.setOff(5, true);
    try testing.expectEqual(@as(?u32, 9), c.toward(4, .right));
}

test "the first hjkl takes the card nearest the middle, and the next goes that way" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try grid(&c, 300);
    c.camera = .{ .x = 310, .y = 290 };
    try testing.expect(c.selectToward(pane, .right));
    try testing.expectEqual(@as(?u32, 4), c.selected);
    try testing.expect(c.selectToward(pane, .right));
    try testing.expectEqual(@as(?u32, 5), c.selected);
    // At the end of the row it stays, and says nothing changed.
    try testing.expect(!c.selectToward(pane, .right));
    try testing.expectEqual(@as(?u32, 5), c.selected);
    // And an empty canvas selects nothing.
    var empty: Canvas = .init(testing.allocator);
    defer empty.deinit();
    try testing.expect(!empty.selectToward(pane, .down));
}

test "the camera follows the selection, as little as it can" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try grid(&c, 1000);
    // The view shows 800 by 600 about the origin: card 0 is in it; card 1
    // (at x 1000) is not.
    c.camera = .{ .x = 100, .y = 80 };
    c.reveal(pane, 0);
    try testing.expectEqual(@as(f32, 100), c.camera.x);
    c.reveal(pane, 1);
    const seen = c.camera.seen(pane);
    const b = c.cards.items[1].box();
    try testing.expect(b.min_x >= seen.min_x and b.max_x <= seen.max_x);
    // Only sideways: the card was already as high as the view.
    try testing.expectEqual(@as(f32, 80), c.camera.y);
    // A card bigger than the view is centred, not chased.
    c.resize(8, 2000, 2000);
    c.reveal(pane, 8);
    const mid = c.cards.items[8].centre();
    try testing.expectEqual(mid.x, c.camera.x);
    try testing.expectEqual(mid.y, c.camera.y);
}

test "HJKL move the selected card a screen-sized step in whole points" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    const a = try c.put(.{ .page = 0, .name = nm(1), .x = 0, .y = 0 });
    try testing.expect(!c.nudgeSelected(pane, .right));
    c.select(a);
    try testing.expect(c.nudgeSelected(pane, .right));
    try testing.expectEqual(@as(i32, 12), c.cards.items[a].x);
    try testing.expect(c.nudgeSelected(pane, .up));
    try testing.expectEqual(@as(i32, -12), c.cards.items[a].y);
    // Zoomed in the step is fewer points, so it is the same on the screen;
    // zoomed far out it is more, and never nothing.
    c.camera.zoom = 4;
    _ = c.nudgeSelected(pane, .left);
    try testing.expectEqual(@as(i32, 9), c.cards.items[a].x);
    try testing.expectEqual(@as(i32, 1), step(Camera.max_zoom * 100));
    try testing.expectEqual(@as(i32, 120), step(Camera.min_zoom));
}

test "cards taken off come back where they were" {
    var c: Canvas = .init(testing.allocator);
    defer c.deinit();
    try grid(&c, 300);
    c.setOff(2, true);
    c.setOff(7, true);
    const x = c.cards.items[7].x;
    const rev = c.revision;
    try testing.expectEqual(@as(usize, 2), c.restore());
    try testing.expectEqual(@as(usize, 9), c.shown());
    try testing.expectEqual(x, c.cards.items[7].x);
    try testing.expect(c.revision != rev);
    // Nothing to put back is not a change.
    const rev2 = c.revision;
    try testing.expectEqual(@as(usize, 0), c.restore());
    try testing.expectEqual(rev2, c.revision);
}
