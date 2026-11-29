//! Fenrir's page data: what a page's `/PieceInfo /Fenrir` holds (ISO 32000
//! §14.5), which other programs keep and do not read.
//!
//! Anything of fenrir's that has no place on the page as an annotation goes
//! here: the shape of a patch's hull, and the canvas's cards, and from the
//! next phase its links. One string a page, in the `/Private` of a data
//! dictionary the page names, so a save that changes it rewrites that one
//! object and not the page.
//!
//! ## The string
//!
//! A version byte, the document's name high-water mark, and five sections,
//! each a count then its entries. Integers are LEB128, signed ones
//! zig-zagged; lengths in points are hundredths, the precision a save keeps.
//!
//! | Section | Each entry |
//! |---|---|
//! | references | an annotation the rest name by index: its page, as a step from this one; a fenrir number, or another program's `/NM` |
//! | documents | (the canvas's, not yet written) |
//! | cards | a reference; x and y as steps from the card before; the width (0 is the default) and the height; a byte of flags, and a swatch when the flags say the card has a colour of its own |
//! | links | (the same) |
//! | patches | a reference; a byte of flags; the hull's box when it is not the annotation's `/Rect`; the four insets |
//!
//! A card lives on its annotation's page, and about 7 bytes before
//! compression: positions are whole points held as steps from the card
//! before, so a row of cards beside one another is small numbers. A card
//! whose annotation is gone stays here, a stub, because the annotation may
//! come back; only `:canvas prune` removes it.
//!
//! A patch whose annotation holds one hull -- most of them -- has the
//! annotation's `/Rect` for its box, and writes none. One across two
//! columns of a page is one annotation, its `/Rect` both hulls, and each
//! hull says its box.
//!
//! **What this build cannot read is kept, never rewritten.** A newer version
//! byte, or a section this build does not know the entries of, is
//! `error.Unreadable`, and the save that would rewrite the string leaves it
//! as it is.

const std = @import("std");
const Allocator = std.mem.Allocator;

const gelgja = @import("../gelgja.zig");

const Bounds = gelgja.Bounds;

pub const version: u8 = 1;

pub const Error = Allocator.Error || error{
    /// A newer version, or a section this build cannot read the entries
    /// of: keep the string as it is.
    Unreadable,
    /// The bytes end before the string does.
    Truncated,
};

/// An annotation, by its name: one of fenrir's by number, which is the
/// document's, or another program's `/NM`, which is its page's.
pub const Name = union(enum) {
    fenrir: u64,
    other: []const u8,

    pub fn eql(a: Name, b: Name) bool {
        return switch (a) {
            .fenrir => |n| b == .fenrir and b.fenrir == n,
            .other => |s| b == .other and std.mem.eql(u8, s, b.other),
        };
    }
};

pub const Reference = struct {
    /// The annotation's page, as a step from the page this string is on.
    step: i32 = 0,
    name: Name,
};

/// A comment shown on the canvas: where, and how big. What it says is the
/// annotation's.
pub const Card = struct {
    /// Into `references`.
    ref: u32,
    x: i32 = 0,
    y: i32 = 0,
    /// 0 is the default width, and likewise the height.
    w: u16 = 0,
    h: u16 = 0,
    /// Not shown: the comment is in the PDF and the canvas does not draw it.
    off: bool = false,
    /// A colour of its own, by swatch, when it overrides the annotation's.
    swatch: ?u8 = null,
};

/// One hull of a patch, on the page of the annotation it names.
pub const Patch = struct {
    /// Into `references`.
    ref: u32,
    /// The hull's box, or null for the annotation's `/Rect`.
    box: ?Bounds = null,
    head: f32 = 0,
    tail: f32 = 0,
    rise: f32 = 0,
    fall: f32 = 0,
};

pub const Data = struct {
    /// The highest name the document had handed out when this was written.
    named: u64 = 0,
    references: []const Reference = &.{},
    cards: []const Card = &.{},
    patches: []const Patch = &.{},

    /// The reference to `name` on the page `step` away, by index.
    pub fn find(d: Data, step: i32, name: Name) ?u32 {
        for (d.references, 0..) |r, i| {
            if (r.step == step and r.name.eql(name)) return @intCast(i);
        }
        return null;
    }
};

/// The index of the reference to `name` on the page `step` away, added to
/// `refs` if it is not there: a name is written once however often the
/// sections name it.
pub fn refer(a: Allocator, refs: *std.ArrayList(Reference), step: i32, name: Name) Allocator.Error!u32 {
    for (refs.items, 0..) |r, i| {
        if (r.step == step and r.name.eql(name)) return @intCast(i);
    }
    try refs.append(a, .{ .step = step, .name = name });
    return @intCast(refs.items.len - 1);
}

// -- writing ------------------------------------------------------------------

/// `d` as the string a page holds. The caller owns it.
pub fn encode(gpa: Allocator, d: Data) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, version);
    try unsigned(gpa, &out, d.named);

    try unsigned(gpa, &out, d.references.len);
    for (d.references) |r| {
        try signed(gpa, &out, r.step);
        switch (r.name) {
            .fenrir => |n| try unsigned(gpa, &out, n << 1),
            .other => |s| {
                try unsigned(gpa, &out, @as(u64, s.len) << 1 | 1);
                try out.appendSlice(gpa, s);
            },
        }
    }
    // Documents: another file's, and none yet.
    try unsigned(gpa, &out, 0);

    try unsigned(gpa, &out, d.cards.len);
    var at: [2]i64 = .{ 0, 0 };
    for (d.cards) |c| {
        try unsigned(gpa, &out, c.ref);
        try signed(gpa, &out, @as(i64, c.x) - at[0]);
        try signed(gpa, &out, @as(i64, c.y) - at[1]);
        at = .{ c.x, c.y };
        try unsigned(gpa, &out, c.w);
        try unsigned(gpa, &out, c.h);
        try out.append(gpa, @as(u8, @intFromBool(c.off)) | @as(u8, @intFromBool(c.swatch != null)) << 1);
        if (c.swatch) |k| try out.append(gpa, k);
    }

    // Links: the next phase's, and none yet.
    try unsigned(gpa, &out, 0);

    try unsigned(gpa, &out, d.patches.len);
    for (d.patches) |p| {
        try unsigned(gpa, &out, p.ref);
        try out.append(gpa, @intFromBool(p.box != null));
        if (p.box) |b| {
            for ([4]f32{ b.min_x, b.min_y, b.max_x, b.max_y }) |v| try signed(gpa, &out, hundredths(v));
        }
        for ([4]f32{ p.head, p.tail, p.rise, p.fall }) |v| try unsigned(gpa, &out, @intCast(@max(0, hundredths(v))));
    }
    return out.toOwnedSlice(gpa);
}

fn hundredths(v: f32) i64 {
    return @intFromFloat(std.math.clamp(@round(@as(f64, v) * 100), -1e15, 1e15));
}

fn unsigned(gpa: Allocator, out: *std.ArrayList(u8), v: u64) Allocator.Error!void {
    var n = v;
    while (n >= 0x80) : (n >>= 7) try out.append(gpa, @as(u8, @truncate(n)) | 0x80);
    try out.append(gpa, @truncate(n));
}

fn signed(gpa: Allocator, out: *std.ArrayList(u8), v: i64) Allocator.Error!void {
    try unsigned(gpa, out, @bitCast((v << 1) ^ (v >> 63)));
}

// -- reading ------------------------------------------------------------------

/// The string a page holds, read. Everything it returns is in `arena`.
pub fn decode(arena: Allocator, bytes: []const u8) Error!Data {
    var r: Reader = .{ .bytes = bytes };
    if (try r.byte() != version) return error.Unreadable;
    var d: Data = .{ .named = try r.unsigned() };

    const refs = try arena.alloc(Reference, try r.count());
    for (refs) |*ref| {
        const step: i32 = @intCast(std.math.clamp(try r.signed(), std.math.minInt(i32), std.math.maxInt(i32)));
        const tag = try r.unsigned();
        ref.* = if (tag & 1 == 0)
            .{ .step = step, .name = .{ .fenrir = tag >> 1 } }
        else
            .{ .step = step, .name = .{ .other = try arena.dupe(u8, try r.take(tag >> 1)) } };
    }
    d.references = refs;
    // What a later phase writes and this build does not read: another
    // file's name.
    if (try r.unsigned() != 0) return error.Unreadable;

    const cards = try arena.alloc(Card, try r.count());
    var at: [2]i64 = .{ 0, 0 };
    for (cards) |*c| {
        const ref = try r.unsigned();
        if (ref >= refs.len) return error.Unreadable;
        at[0] = std.math.add(i64, at[0], try r.signed()) catch return error.Unreadable;
        at[1] = std.math.add(i64, at[1], try r.signed()) catch return error.Unreadable;
        c.* = .{
            .ref = @intCast(ref),
            .x = std.math.cast(i32, at[0]) orelse return error.Unreadable,
            .y = std.math.cast(i32, at[1]) orelse return error.Unreadable,
            .w = std.math.cast(u16, try r.unsigned()) orelse return error.Unreadable,
            .h = std.math.cast(u16, try r.unsigned()) orelse return error.Unreadable,
        };
        const flags = try r.byte();
        if (flags & ~@as(u8, 3) != 0) return error.Unreadable;
        c.off = flags & 1 != 0;
        if (flags & 2 != 0) c.swatch = try r.byte();
    }
    d.cards = cards;
    // Links: the next phase's.
    if (try r.unsigned() != 0) return error.Unreadable;

    const patches = try arena.alloc(Patch, try r.count());
    for (patches) |*p| {
        p.* = .{ .ref = @intCast(@min(try r.unsigned(), std.math.maxInt(u32))) };
        const flags = try r.byte();
        if (flags & ~@as(u8, 1) != 0) return error.Unreadable;
        if (flags & 1 != 0) {
            var v: [4]f32 = undefined;
            for (&v) |*x| x.* = @floatCast(@as(f64, @floatFromInt(try r.signed())) / 100);
            p.box = .fromRect(v[0], v[1], v[2], v[3]);
        }
        var cut: [4]f32 = undefined;
        for (&cut) |*x| x.* = @floatCast(@as(f64, @floatFromInt(try r.unsigned())) / 100);
        p.head = cut[0];
        p.tail = cut[1];
        p.rise = cut[2];
        p.fall = cut[3];
        if (p.ref >= refs.len) return error.Unreadable;
    }
    d.patches = patches;
    return d;
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    fn byte(r: *Reader) Error!u8 {
        if (r.at >= r.bytes.len) return error.Truncated;
        r.at += 1;
        return r.bytes[r.at - 1];
    }

    fn take(r: *Reader, n: u64) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Truncated;
        const len: usize = @intCast(n);
        r.at += len;
        return r.bytes[r.at - len .. r.at];
    }

    fn unsigned(r: *Reader) Error!u64 {
        var v: u64 = 0;
        var shift: u7 = 0;
        while (true) : (shift += 7) {
            if (shift > 63) return error.Unreadable;
            const b = try r.byte();
            v |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) return v;
        }
    }

    fn signed(r: *Reader) Error!i64 {
        const v = try r.unsigned();
        return @bitCast((v >> 1) ^ (0 -% (v & 1)));
    }

    /// A count of entries, each at least a byte, so one no longer than
    /// what is left: a damaged count cannot ask for a gigabyte.
    fn count(r: *Reader) Error!usize {
        const n = try r.unsigned();
        if (n > r.bytes.len - r.at) return error.Truncated;
        return @intCast(n);
    }
};

// -- tests --------------------------------------------------------------------

const testing = std.testing;

test "a page's data round-trips, a hull on its annotation's box and one on its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const refs = [_]Reference{
        .{ .name = .{ .fenrir = 41 } },
        .{ .step = -1, .name = .{ .other = "305e35fa-f306" } },
    };
    const patches = [_]Patch{
        .{ .ref = 0, .head = 128, .tail = 140.25, .rise = 10, .fall = 9.5 },
        .{ .ref = 0, .box = .fromRect(320, 690, 540.5, 700), .head = 3 },
    };
    const bytes = try encode(testing.allocator, .{ .named = 57, .references = &refs, .patches = &patches });
    defer testing.allocator.free(bytes);
    // A version, the mark, two references, three empty sections, and two
    // patches: a hull is a handful of bytes when its box is the /Rect.
    try testing.expect(bytes.len < 64);

    const d = try decode(a, bytes);
    try testing.expectEqual(@as(u64, 57), d.named);
    try testing.expectEqual(@as(usize, 2), d.references.len);
    try testing.expect(d.references[0].name.eql(.{ .fenrir = 41 }));
    try testing.expectEqualStrings("305e35fa-f306", d.references[1].name.other);
    try testing.expectEqual(@as(i32, -1), d.references[1].step);
    try testing.expectEqual(@as(?Bounds, null), d.patches[0].box);
    try testing.expectEqual(@as(f32, 140.25), d.patches[0].tail);
    try testing.expectEqual(@as(f32, 540.5), d.patches[1].box.?.max_x);
    try testing.expectEqual(@as(?u32, 0), d.find(0, .{ .fenrir = 41 }));
    try testing.expectEqual(@as(?u32, null), d.find(0, .{ .fenrir = 42 }));
}

test "what this build cannot read is refused, not guessed at" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A newer version.
    try testing.expectError(error.Unreadable, decode(a, &.{ 2, 0, 0, 0, 0, 0, 0 }));
    // Another file's name, and a link, which the next phase writes.
    try testing.expectError(error.Unreadable, decode(a, &.{ 1, 0, 0, 1, 0, 0, 0 }));
    try testing.expectError(error.Unreadable, decode(a, &.{ 1, 0, 0, 0, 0, 1, 0 }));
    // A card of a reference that is not there, a flag nobody has set, and a
    // width no card has.
    try testing.expectError(error.Unreadable, decode(a, &.{ 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0 }));
    try testing.expectError(error.Unreadable, decode(a, &.{ 1, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 4, 0, 0 }));
    try testing.expectError(error.Unreadable, decode(a, &.{ 1, 0, 1, 0, 0, 1, 0, 0, 0, 0xff, 0xff, 0x7f, 0, 0, 0 }));
    // Cut short, and a count longer than what is left.
    try testing.expectError(error.Truncated, decode(a, &.{ 1, 0 }));
    try testing.expectError(error.Truncated, decode(a, &.{ 1, 0, 0xff, 0x7f }));
}

fn sampleCards() [4]Card {
    return .{
        .{ .ref = 0, .x = 120, .y = -40, .w = 0, .h = 0 },
        .{ .ref = 1, .x = 356, .y = -40, .w = 300, .h = 180, .swatch = 5 },
        .{ .ref = 0, .x = -2_000_000_000, .y = 2_000_000_000, .off = true },
        .{ .ref = 1, .x = 0, .y = 0, .w = 65535, .h = 65535, .off = true, .swatch = 255 },
    };
}

test "cards round-trip, positions as steps and the defaults left out" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const refs = [_]Reference{
        .{ .name = .{ .fenrir = 7 } },
        .{ .step = 2, .name = .{ .other = "NM-1" } },
    };
    const cards = sampleCards();
    const patches = [_]Patch{.{ .ref = 0, .head = 4 }};
    const bytes = try encode(testing.allocator, .{ .named = 9, .references = &refs, .cards = &cards, .patches = &patches });
    defer testing.allocator.free(bytes);

    const d = try decode(a, bytes);
    try testing.expectEqualSlices(Card, &cards, d.cards);
    try testing.expectEqual(@as(usize, 1), d.patches.len);

    // A card beside the one before it costs a few bytes: a reference, two
    // small steps, two zero sizes and a byte of flags.
    const pair = [_]Card{ .{ .ref = 0, .x = 100, .y = 50 }, .{ .ref = 0, .x = 336, .y = 50 } };
    const small = try encode(testing.allocator, .{ .references = refs[0..1], .cards = &pair });
    defer testing.allocator.free(small);
    const none = try encode(testing.allocator, .{ .references = refs[0..1] });
    defer testing.allocator.free(none);
    try testing.expect(small.len - none.len <= 2 * 8);
}

test "every truncation of a valid string is refused, not misread" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refs = [_]Reference{ .{ .name = .{ .fenrir = 7 } }, .{ .step = -1, .name = .{ .other = "NM-1" } } };
    const cards = sampleCards();
    const patches = [_]Patch{ .{ .ref = 1, .box = .fromRect(1, 2, 300, 400), .head = 4, .fall = 9 }, .{ .ref = 0 } };
    const bytes = try encode(testing.allocator, .{ .named = 123456, .references = &refs, .cards = &cards, .patches = &patches });
    defer testing.allocator.free(bytes);

    _ = try decode(arena.allocator(), bytes);
    for (0..bytes.len) |n| {
        // Whatever the error, never a crash and never a string.
        if (decode(arena.allocator(), bytes[0..n])) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "a damaged string never decodes to something out of reach" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const refs = [_]Reference{.{ .name = .{ .fenrir = 7 } }};
    const cards = [_]Card{ .{ .ref = 0, .x = 5, .y = 6, .w = 7, .h = 8 }, .{ .ref = 0, .x = 9, .y = 9, .swatch = 3 } };
    const bytes = try encode(testing.allocator, .{ .references = &refs, .cards = &cards });
    defer testing.allocator.free(bytes);

    var rng: std.Random.DefaultPrng = .init(0xd47a);
    const r = rng.random();
    const mangled = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(mangled);
    for (0..4000) |_| {
        @memcpy(mangled, bytes);
        mangled[r.uintLessThan(usize, mangled.len)] = r.int(u8);
        const d = decode(arena.allocator(), mangled) catch continue;
        for (d.cards) |c| try testing.expect(c.ref < d.references.len);
        for (d.patches) |p| try testing.expect(p.ref < d.references.len);
    }
}
