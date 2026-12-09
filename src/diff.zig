//! Line-level diff for Show Changes and tab/clipboard comparison.
//!
//! Lines match `Buffer.lines()` one to one: the text splits on '\n' (empty text
//! is one empty line) and a '\r' directly before a '\n' is not part of the line.
//! Common prefix and suffix lines are stripped first, then Myers O(ND) runs on
//! the middle with a bounded edit distance. Past the budget the middle becomes
//! one coarse hunk and `truncated` is set.

const std = @import("std");

pub const LineKind = enum(u8) { equal, added, removed, modified };

pub const Hunk = struct {
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
};

pub const Result = struct {
    /// Per-line status for the left (old/base) text, length == old line count.
    old_marks: []LineKind,
    /// Per-line status for the right (new/current) text, length == new line count.
    new_marks: []LineKind,
    /// Changed hunks in order.
    hunks: []Hunk,
    /// True if inputs exceeded the diff complexity budget and fell back to coarse prefix/suffix diff.
    truncated: bool = false,

    pub fn deinit(r: *Result, gpa: std.mem.Allocator) void {
        gpa.free(r.old_marks);
        gpa.free(r.new_marks);
        gpa.free(r.hunks);
        r.* = undefined;
    }
};

/// Largest edit distance Myers explores. Trace memory is about (max_d + 1)^2 * 4 bytes.
const max_d: usize = 2048;

const Lines = struct {
    text: [][]const u8,
    hash: []u64,

    fn init(gpa: std.mem.Allocator, s: []const u8) !Lines {
        const n = std.mem.count(u8, s, "\n") + 1;
        const text = try gpa.alloc([]const u8, n);
        errdefer gpa.free(text);
        const hash = try gpa.alloc(u64, n);
        var start: usize = 0;
        for (0..n) |i| {
            const nl = std.mem.indexOfScalarPos(u8, s, start, '\n');
            var end = nl orelse s.len;
            const next = if (nl) |p| p + 1 else s.len;
            if (nl != null and end > start and s[end - 1] == '\r') end -= 1;
            text[i] = s[start..end];
            hash[i] = std.hash.Wyhash.hash(0, text[i]);
            start = next;
        }
        return .{ .text = text, .hash = hash };
    }

    fn deinit(l: *Lines, gpa: std.mem.Allocator) void {
        gpa.free(l.text);
        gpa.free(l.hash);
    }
};

fn same(a: *const Lines, i: usize, b: *const Lines, j: usize) bool {
    return a.hash[i] == b.hash[j] and std.mem.eql(u8, a.text[i], b.text[j]);
}

/// Computes line-level diff between `old_text` and `new_text`.
pub fn compute(gpa: std.mem.Allocator, old_text: []const u8, new_text: []const u8) !Result {
    var a = try Lines.init(gpa, old_text);
    defer a.deinit(gpa);
    var b = try Lines.init(gpa, new_text);
    defer b.deinit(gpa);
    const an = a.text.len;
    const bn = b.text.len;

    const old_marks = try gpa.alloc(LineKind, an);
    errdefer gpa.free(old_marks);
    const new_marks = try gpa.alloc(LineKind, bn);
    errdefer gpa.free(new_marks);
    @memset(old_marks, .equal);
    @memset(new_marks, .equal);

    var pre: usize = 0;
    const lim = @min(an, bn);
    while (pre < lim and same(&a, pre, &b, pre)) pre += 1;
    var suf: usize = 0;
    while (suf < lim - pre and same(&a, an - 1 - suf, &b, bn - 1 - suf)) suf += 1;

    const n = an - pre - suf;
    const m = bn - pre - suf;
    var truncated = false;

    if (n == 0) {
        @memset(new_marks[pre .. pre + m], .added);
    } else if (m == 0) {
        @memset(old_marks[pre .. pre + n], .removed);
    } else if (!try myers(gpa, &a, &b, pre, n, m, old_marks, new_marks)) {
        truncated = true;
        @memset(old_marks[pre .. pre + n], .removed);
        @memset(new_marks[pre .. pre + m], .added);
    }

    var hunks: std.ArrayList(Hunk) = .empty;
    errdefer hunks.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    while (i < an or j < bn) {
        const oe = i < an and old_marks[i] == .equal;
        const ne = j < bn and new_marks[j] == .equal;
        if (oe and ne) {
            i += 1;
            j += 1;
            continue;
        }
        const oi = i;
        const nj = j;
        while (i < an and old_marks[i] != .equal) i += 1;
        while (j < bn and new_marks[j] != .equal) j += 1;
        const paired = @min(i - oi, j - nj);
        @memset(old_marks[oi .. oi + paired], .modified);
        @memset(new_marks[nj .. nj + paired], .modified);
        try hunks.append(gpa, .{
            .old_start = @intCast(oi),
            .old_count = @intCast(i - oi),
            .new_start = @intCast(nj),
            .new_count = @intCast(j - nj),
        });
    }

    return .{
        .old_marks = old_marks,
        .new_marks = new_marks,
        .hunks = try hunks.toOwnedSlice(gpa),
        .truncated = truncated,
    };
}

/// Myers on a[pre..pre+n] vs b[pre..pre+m]; marks removed/added lines.
/// Returns false if the edit distance exceeds the budget (marks untouched).
fn myers(
    gpa: std.mem.Allocator,
    a: *const Lines,
    b: *const Lines,
    pre: usize,
    n: usize,
    m: usize,
    old_marks: []LineKind,
    new_marks: []LineKind,
) !bool {
    const limit: usize = @min(max_d, n + m);
    const off: i32 = @intCast(limit + 1);
    const v = try gpa.alloc(i32, 2 * limit + 3);
    defer gpa.free(v);
    @memset(v, 0);
    var trace: std.ArrayList(i32) = .empty;
    defer trace.deinit(gpa);

    const ni: i32 = @intCast(n);
    const mi: i32 = @intCast(m);
    var found: ?usize = null;
    var d: i32 = 0;
    search: while (d <= limit) : (d += 1) {
        var k: i32 = -d;
        while (k <= d) : (k += 2) {
            const ki: usize = @intCast(k + off);
            var x: i32 = if (k == -d or (k != d and v[ki - 1] < v[ki + 1])) v[ki + 1] else v[ki - 1] + 1;
            var y: i32 = x - k;
            while (x < ni and y < mi and same(a, pre + @as(usize, @intCast(x)), b, pre + @as(usize, @intCast(y)))) {
                x += 1;
                y += 1;
            }
            v[ki] = x;
            if (x >= ni and y >= mi) {
                found = @intCast(d);
                // Keep this round's snapshot out of the trace: backtrack reads rounds below d.
                break :search;
            }
        }
        const lo: usize = @intCast(off - d);
        const hi: usize = @intCast(off + d + 1);
        try trace.appendSlice(gpa, v[lo..hi]);
    }
    const dd = found orelse return false;

    var x: i32 = ni;
    var y: i32 = mi;
    var r: i32 = @intCast(dd);
    while (r > 0) : (r -= 1) {
        const k = x - y;
        const base: usize = @as(usize, @intCast(r - 1)) * @as(usize, @intCast(r - 1));
        const prev = trace.items[base .. base + @as(usize, @intCast(2 * (r - 1) + 1))];
        const roff = r - 1;
        const down = k == -r or (k != r and prev[@intCast(k - 1 + roff)] < prev[@intCast(k + 1 + roff)]);
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = prev[@intCast(prev_k + roff)];
        const prev_y = prev_x - prev_k;
        if (down) {
            new_marks[pre + @as(usize, @intCast(prev_y))] = .added;
        } else {
            old_marks[pre + @as(usize, @intCast(prev_x))] = .removed;
        }
        x = prev_x;
        y = prev_y;
    }
    return true;
}

/// Finds the next/previous hunk start line in the new text from `cur_line`.
/// Wraps around; null when there are no hunks.
pub fn nextHunkLine(hunks: []const Hunk, cur_line: usize, back: bool) ?usize {
    if (hunks.len == 0) return null;
    if (back) {
        var i = hunks.len;
        while (i > 0) {
            i -= 1;
            if (hunks[i].new_start < cur_line) return hunks[i].new_start;
        }
        return hunks[hunks.len - 1].new_start;
    }
    for (hunks) |h| {
        if (h.new_start > cur_line) return h.new_start;
    }
    return hunks[0].new_start;
}

// ---- tests ----

const testing = std.testing;

fn expectMarks(got: []const LineKind, want: []const LineKind) !void {
    try testing.expectEqualSlices(LineKind, want, got);
}

test "identical texts" {
    var r = try compute(testing.allocator, "a\nb\nc", "a\nb\nc");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .equal, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .equal, .equal });
    try testing.expectEqual(@as(usize, 0), r.hunks.len);
    try testing.expect(!r.truncated);
}

test "empty texts" {
    var r = try compute(testing.allocator, "", "");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.old_marks.len);
    try testing.expectEqual(@as(usize, 1), r.new_marks.len);
    try testing.expectEqual(@as(usize, 0), r.hunks.len);

    var r2 = try compute(testing.allocator, "", "x\ny");
    defer r2.deinit(testing.allocator);
    // "" is one empty line; "x\ny" is two lines: the empty line pairs with "x".
    try expectMarks(r2.old_marks, &.{.modified});
    try expectMarks(r2.new_marks, &.{ .modified, .added });
    try testing.expectEqual(@as(usize, 1), r2.hunks.len);
}

test "line count matches buffer rule" {
    var r = try compute(testing.allocator, "a\n", "a\n\n\n");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.old_marks.len);
    try testing.expectEqual(@as(usize, 4), r.new_marks.len);
}

test "single line edit" {
    var r = try compute(testing.allocator, "a\nb\nc", "a\nX\nc");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .modified, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .modified, .equal });
    try testing.expectEqual(@as(usize, 1), r.hunks.len);
    try testing.expectEqual(Hunk{ .old_start = 1, .old_count = 1, .new_start = 1, .new_count = 1 }, r.hunks[0]);
}

test "pure insert" {
    var r = try compute(testing.allocator, "a\nc", "a\nb\nc");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .added, .equal });
    try testing.expectEqual(Hunk{ .old_start = 1, .old_count = 0, .new_start = 1, .new_count = 1 }, r.hunks[0]);
}

test "pure delete" {
    var r = try compute(testing.allocator, "a\nb\nc", "a\nc");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .removed, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .equal });
    try testing.expectEqual(Hunk{ .old_start = 1, .old_count = 1, .new_start = 1, .new_count = 0 }, r.hunks[0]);
}

test "replace two lines with three" {
    var r = try compute(testing.allocator, "a\nb\nc\nd", "a\nX\nY\nZ\nd");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .modified, .modified, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .modified, .modified, .added, .equal });
    try testing.expectEqual(Hunk{ .old_start = 1, .old_count = 2, .new_start = 1, .new_count = 3 }, r.hunks[0]);
}

test "replace three lines with two" {
    var r = try compute(testing.allocator, "a\nb\nc\nd\ne", "a\nX\nY\ne");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .modified, .modified, .removed, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .modified, .modified, .equal });
}

test "multiple hunks" {
    var r = try compute(testing.allocator, "a\nb\nc\nd\ne\nf\ng", "a\nB\nc\nd\ne\nf\ng\nh");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.hunks.len);
    try testing.expectEqual(@as(u32, 1), r.hunks[0].new_start);
    try testing.expectEqual(@as(u32, 7), r.hunks[1].new_start);
    try expectMarks(r.new_marks, &.{ .equal, .modified, .equal, .equal, .equal, .equal, .equal, .added });
}

test "interleaved edits via myers" {
    var r = try compute(testing.allocator, "1\n2\n3\n4\n5\n6\n7\n8", "1\n3\n4\nx\n5\n7\n8\n9");
    defer r.deinit(testing.allocator);
    try expectMarks(r.old_marks, &.{ .equal, .removed, .equal, .equal, .equal, .removed, .equal, .equal });
    try expectMarks(r.new_marks, &.{ .equal, .equal, .equal, .added, .equal, .equal, .equal, .added });
    try testing.expect(!r.truncated);
}

test "crlf matches lf" {
    var r = try compute(testing.allocator, "a\r\nb\r\nc", "a\nb\nc");
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.hunks.len);

    var r2 = try compute(testing.allocator, "a\r\nb\r\n", "a\r\nX\r\n");
    defer r2.deinit(testing.allocator);
    try expectMarks(r2.old_marks, &.{ .equal, .modified, .equal });
    try expectMarks(r2.new_marks, &.{ .equal, .modified, .equal });
}

test "large unrelated files fall back" {
    const gpa = testing.allocator;
    const count = 3000;
    const xs = try gpa.alloc(u8, count * 2);
    defer gpa.free(xs);
    const ys = try gpa.alloc(u8, count * 2);
    defer gpa.free(ys);
    for (0..count) |i| {
        xs[i * 2] = 'x';
        xs[i * 2 + 1] = '\n';
        ys[i * 2] = 'y';
        ys[i * 2 + 1] = '\n';
    }
    var r = try compute(gpa, xs, ys);
    defer r.deinit(gpa);
    try testing.expect(r.truncated);
    try testing.expectEqual(@as(usize, 1), r.hunks.len);
    try testing.expectEqual(@as(u32, 0), r.hunks[0].new_start);
    try testing.expectEqual(@as(u32, count), r.hunks[0].new_count);
    try testing.expectEqual(LineKind.modified, r.new_marks[0]);
}

test "nextHunkLine forward and backward wrap" {
    const hunks = [_]Hunk{
        .{ .old_start = 2, .old_count = 1, .new_start = 2, .new_count = 1 },
        .{ .old_start = 10, .old_count = 0, .new_start = 10, .new_count = 2 },
    };
    try testing.expectEqual(@as(?usize, 2), nextHunkLine(&hunks, 0, false));
    try testing.expectEqual(@as(?usize, 10), nextHunkLine(&hunks, 2, false));
    try testing.expectEqual(@as(?usize, 2), nextHunkLine(&hunks, 10, false));
    try testing.expectEqual(@as(?usize, 2), nextHunkLine(&hunks, 5, true));
    try testing.expectEqual(@as(?usize, 10), nextHunkLine(&hunks, 2, true));
    try testing.expectEqual(@as(?usize, 10), nextHunkLine(&hunks, 0, true));
    try testing.expectEqual(@as(?usize, null), nextHunkLine(&.{}, 3, false));
    try testing.expectEqual(@as(?usize, null), nextHunkLine(&.{}, 3, true));
}
