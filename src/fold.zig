//! Code and Markdown folding: which lines start a foldable region, and the
//! bookkeeping for the regions a user has folded (visibility, line mapping,
//! edits). Pure logic; the caller supplies lines through a small context.
const std = @import("std");

pub const Range = struct {
    /// 0-based logical line where the fold header sits (remains visible).
    start: u32,
    /// 0-based inclusive logical line where the folded region ends (lines `start + 1 ..= end` hide).
    end: u32,
};

/// A run of hidden lines `lo ..= hi`, with nested and overlapping
/// folds merged so no line is counted twice.
const Span = struct { lo: usize, hi: usize };

const Spans = struct {
    items: []const Range,
    i: usize = 0,

    fn next(s: *Spans) ?Span {
        if (s.i >= s.items.len) return null;
        const lo: usize = @as(usize, s.items[s.i].start) + 1;
        var hi: usize = s.items[s.i].end;
        s.i += 1;
        while (s.i < s.items.len and @as(usize, s.items[s.i].start) <= hi) {
            hi = @max(hi, @as(usize, s.items[s.i].end));
            s.i += 1;
        }
        return .{ .lo = lo, .hi = hi };
    }
};

pub const Folds = struct {
    /// Sorted by `start` ascending, disjoint or nested active folded ranges.
    folded: std.ArrayList(Range) = .empty,

    pub fn deinit(f: *Folds, gpa: std.mem.Allocator) void {
        f.folded.deinit(gpa);
        f.* = .{};
    }

    pub fn clear(f: *Folds) void {
        f.folded.clearRetainingCapacity();
    }

    pub fn isFolded(f: *const Folds, start_line: usize) bool {
        for (f.folded.items) |r| {
            if (r.start == start_line) return true;
            if (r.start > start_line) break;
        }
        return false;
    }

    /// True if `line` is hidden inside any folded range (`range.start < line <= range.end`).
    pub fn isHidden(f: *const Folds, line: usize) bool {
        for (f.folded.items) |r| {
            if (r.start >= line) break;
            if (line <= r.end) return true;
        }
        return false;
    }

    /// If `line` is hidden, returns the visible ancestor fold's `start` line; else `line`.
    pub fn visibleLineFor(f: *const Folds, line: usize) usize {
        var it = Spans{ .items = f.folded.items };
        while (it.next()) |s| {
            if (s.lo > line) break;
            if (line <= s.hi) return s.lo - 1;
        }
        return line;
    }

    /// Toggles the fold at `range.start`: unfolds if folded, else folds when the range is valid.
    /// Returns true when the line is folded afterwards.
    pub fn toggle(f: *Folds, gpa: std.mem.Allocator, range: Range) !bool {
        var idx: usize = f.folded.items.len;
        for (f.folded.items, 0..) |r, i| {
            if (r.start == range.start) {
                _ = f.folded.orderedRemove(i);
                return false;
            }
            if (r.start > range.start) {
                idx = i;
                break;
            }
        }
        if (range.end <= range.start) return false;
        try f.folded.insert(gpa, idx, range);
        return true;
    }

    /// Unfolds any range containing `line` (strictly inside `start < line <= end`). Returns true if anything unfolded.
    pub fn unfoldContaining(f: *Folds, line: usize) bool {
        var w: usize = 0;
        for (f.folded.items) |r| {
            if (r.start < line and line <= r.end) continue;
            f.folded.items[w] = r;
            w += 1;
        }
        const changed = w != f.folded.items.len;
        f.folded.shrinkRetainingCapacity(w);
        return changed;
    }

    /// Adjusts folded ranges after a buffer edit touching logical lines `first..last` with `line_delta` net lines added/removed.
    /// Any fold whose interior or header was touched by the edit unfolds safely.
    pub fn applyEdit(f: *Folds, first: usize, last: usize, line_delta: isize) void {
        var w: usize = 0;
        for (f.folded.items) |r| {
            var n = r;
            if (r.end < first) {
                // Entirely above the edit.
            } else if (r.start > last) {
                n.start = shifted(r.start, line_delta);
                n.end = shifted(r.end, line_delta);
            } else continue;
            f.folded.items[w] = n;
            w += 1;
        }
        f.folded.shrinkRetainingCapacity(w);
    }

    /// Count of hidden lines strictly before `line`.
    pub fn hiddenBefore(f: *const Folds, line: usize) usize {
        var n: usize = 0;
        var it = Spans{ .items = f.folded.items };
        while (it.next()) |s| {
            if (s.lo >= line) break;
            n += @min(s.hi + 1, line) - s.lo;
        }
        return n;
    }

    /// Total hidden lines across all active folds (nested folds are not double counted).
    pub fn totalHidden(f: *const Folds) usize {
        var n: usize = 0;
        var it = Spans{ .items = f.folded.items };
        while (it.next()) |s| n += s.hi - s.lo + 1;
        return n;
    }

    /// Converts logical line to 0-based visible-line index (skipping hidden lines).
    /// A hidden line maps to the index of its visible ancestor header.
    pub fn logicalToVisible(f: *const Folds, line: usize) usize {
        const l = f.visibleLineFor(line);
        return l - f.hiddenBefore(l);
    }

    /// Converts 0-based visible-line index to logical line (clamped to `total_lines - 1`).
    pub fn visibleToLogical(f: *const Folds, vis: usize, total_lines: usize) usize {
        if (total_lines == 0) return 0;
        var l = vis;
        var it = Spans{ .items = f.folded.items };
        while (it.next()) |s| {
            if (s.lo > l) break;
            l += s.hi - s.lo + 1;
        }
        return @min(l, total_lines - 1);
    }

    /// Next visible logical line after `line`, or `line` itself when it is the last one.
    pub fn nextVisible(f: *const Folds, line: usize, total_lines: usize) usize {
        var n = line + 1;
        var it = Spans{ .items = f.folded.items };
        while (it.next()) |s| {
            if (s.lo > n) break;
            if (n <= s.hi) n = s.hi + 1;
        }
        return if (n >= total_lines) line else n;
    }

    /// Previous visible logical line before `line`, or 0.
    pub fn prevVisible(f: *const Folds, line: usize) usize {
        if (line == 0) return 0;
        return f.visibleLineFor(line - 1);
    }
};

fn shifted(v: u32, delta: isize) u32 {
    const n = @as(isize, v) + delta;
    return @intCast(@max(n, 0));
}

// Line classification.

fn isBlank(s: []const u8) bool {
    for (s) |c| if (c != ' ' and c != '\t' and c != '\r') return false;
    return true;
}

fn indentOf(s: []const u8, tab_width: usize) usize {
    var n: usize = 0;
    for (s) |c| switch (c) {
        ' ' => n += 1,
        '\t' => n += tab_width - n % @max(tab_width, 1),
        else => break,
    };
    return n;
}

/// ATX heading level (1...6), or null.
fn headingLevel(s: []const u8) ?u8 {
    var i: usize = 0;
    while (i < s.len and i < 4 and s[i] == ' ') i += 1;
    if (i > 3) return null;
    const h = i;
    while (i < s.len and s[i] == '#') i += 1;
    const n = i - h;
    if (n == 0 or n > 6) return null;
    if (i < s.len and s[i] != ' ' and s[i] != '\t' and s[i] != '\r') return null;
    return @intCast(n);
}

const Fence = struct { ch: u8, len: usize };

/// An opening or closing fence marker (3 or more backticks or tildes, up to 3 spaces of indent).
fn fenceOf(s: []const u8) ?Fence {
    var i: usize = 0;
    while (i < s.len and i < 4 and s[i] == ' ') i += 1;
    if (i > 3 or i >= s.len) return null;
    const ch = s[i];
    if (ch != '`' and ch != '~') return null;
    var j = i;
    while (j < s.len and s[j] == ch) j += 1;
    if (j - i < 3) return null;
    return .{ .ch = ch, .len = j - i };
}

fn closesFence(s: []const u8, open: Fence) bool {
    const f = fenceOf(s) orelse return false;
    if (f.ch != open.ch or f.len < open.len) return false;
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == open.ch)) i += 1;
    return isBlank(s[i..]);
}

/// Index of the line closing a fence opened on `open_line`, or the last line when it never closes.
fn fenceEnd(ctx: anytype, open_line: usize, open: Fence) usize {
    const n = ctx.lines();
    var j = open_line + 1;
    while (j < n) : (j += 1) if (closesFence(ctx.line(j), open)) return j;
    return n - 1;
}

fn trimBlankEnd(ctx: anytype, start: usize, end: usize) usize {
    var e = end;
    while (e > start and isBlank(ctx.line(e))) e -= 1;
    return e;
}

fn mkRange(start: usize, end: usize) ?Range {
    if (end <= start) return null;
    return .{ .start = @intCast(start), .end = @intCast(end) };
}

fn markdownAt(ctx: anytype, start_line: usize) ?Range {
    const n = ctx.lines();
    // Is start_line inside a fenced block (not the opener)?
    var i: usize = 0;
    while (i < start_line) {
        if (fenceOf(ctx.line(i))) |f| {
            const e = fenceEnd(ctx, i, f);
            if (e >= start_line) return null;
            i = e + 1;
        } else i += 1;
    }
    const text = ctx.line(start_line);
    if (fenceOf(text)) |f| return mkRange(start_line, fenceEnd(ctx, start_line, f));
    const level = headingLevel(text) orelse return null;
    var j = start_line + 1;
    while (j < n) {
        const t = ctx.line(j);
        if (fenceOf(t)) |f| {
            j = fenceEnd(ctx, j, f) + 1;
            continue;
        }
        if (headingLevel(t)) |l| if (l <= level) return mkRange(start_line, trimBlankEnd(ctx, start_line, j - 1));
        j += 1;
    }
    return mkRange(start_line, n - 1);
}

// Bracket scanning.

/// Scans one line, counting `{` `[` as opens and `}` `]` as closes outside strings and
/// line comments. A close at depth 0 is ignored. With `stop_at_zero`, returns true as soon
/// as a close brings the depth back to 0.
fn scanLine(s: []const u8, depth: *usize, stop_at_zero: bool) bool {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        switch (c) {
            '{', '[' => depth.* += 1,
            '}', ']' => if (depth.* > 0) {
                depth.* -= 1;
                if (depth.* == 0 and stop_at_zero) return true;
            },
            '"', '`' => {
                i += 1;
                while (i < s.len and s[i] != c) : (i += 1) {
                    if (s[i] == '\\') i += 1;
                }
            },
            '\'' => {
                // A char or string literal only if it closes on this line (else a lifetime or apostrophe).
                var j = i + 1;
                while (j < s.len and s[j] != '\'') : (j += 1) {
                    if (s[j] == '\\') j += 1;
                }
                if (j < s.len) i = j;
            },
            '/' => if (i + 1 < s.len and s[i + 1] == '/') return false,
            '#' => if ((i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t') and (i + 1 >= s.len or s[i + 1] == ' ')) return false,
            else => {},
        }
    }
    return false;
}

fn bracketAt(ctx: anytype, start_line: usize) ?Range {
    var depth: usize = 0;
    _ = scanLine(ctx.line(start_line), &depth, false);
    if (depth == 0) return null;
    const n = ctx.lines();
    var j = start_line + 1;
    while (j < n) : (j += 1) {
        if (scanLine(ctx.line(j), &depth, true)) return mkRange(start_line, j);
    }
    return null;
}

fn indentAt(ctx: anytype, start_line: usize, tab_width: usize) ?Range {
    const text = ctx.line(start_line);
    if (isBlank(text)) return null;
    const base = indentOf(text, tab_width);
    const n = ctx.lines();
    var last: usize = start_line;
    var j = start_line + 1;
    while (j < n) : (j += 1) {
        const t = ctx.line(j);
        if (isBlank(t)) continue;
        if (indentOf(t, tab_width) <= base) break;
        last = j;
    }
    return mkRange(start_line, last);
}

/// Computes the foldable range starting at `start_line` (or null if `start_line` does not start a multi-line region).
/// `ctx` supplies `lines() usize` and `line(usize) []const u8`.
pub fn rangeAt(ctx: anytype, start_line: usize, is_markdown: bool, tab_width: usize) ?Range {
    if (start_line >= ctx.lines()) return null;
    if (is_markdown) return markdownAt(ctx, start_line);
    if (bracketAt(ctx, start_line)) |r| return r;
    return indentAt(ctx, start_line, tab_width);
}

fn startLess(_: void, a: Range, b: Range) bool {
    return a.start < b.start;
}

/// Computes every foldable range (for Fold All), sorted by `start`.
pub fn collectAll(gpa: std.mem.Allocator, ctx: anytype, is_markdown: bool, tab_width: usize, out: *std.ArrayList(Range)) !void {
    const n = ctx.lines();
    const base = out.items.len;
    if (!is_markdown) {
        for (0..n) |i| if (rangeAt(ctx, i, false, tab_width)) |r| try out.append(gpa, r);
        return;
    }
    // One pass with a stack of open headings.
    var stack: std.ArrayList(struct { line: usize, level: u8 }) = .empty;
    defer stack.deinit(gpa);
    var i: usize = 0;
    while (i < n) {
        const t = ctx.line(i);
        if (fenceOf(t)) |f| {
            const e = fenceEnd(ctx, i, f);
            if (mkRange(i, e)) |r| try out.append(gpa, r);
            i = e + 1;
            continue;
        }
        if (headingLevel(t)) |l| {
            while (stack.items.len > 0 and stack.items[stack.items.len - 1].level >= l) {
                const h = stack.pop().?;
                if (mkRange(h.line, trimBlankEnd(ctx, h.line, i - 1))) |r| try out.append(gpa, r);
            }
            try stack.append(gpa, .{ .line = i, .level = l });
        }
        i += 1;
    }
    while (stack.pop()) |h| {
        if (mkRange(h.line, n - 1)) |r| try out.append(gpa, r);
    }
    std.mem.sort(Range, out.items[base..], {}, startLess);
}

// Tests.

const testing = std.testing;

const Lines = struct {
    items: []const []const u8,
    pub fn lines(s: Lines) usize {
        return s.items.len;
    }
    pub fn line(s: Lines, i: usize) []const u8 {
        return s.items[i];
    }
};

fn R(start: u32, end: u32) Range {
    return .{ .start = start, .end = end };
}

fn expectRange(want: ?Range, got: ?Range) !void {
    if (want) |w| {
        const g = got orelse return error.TestExpectedEqual;
        try testing.expectEqual(w.start, g.start);
        try testing.expectEqual(w.end, g.end);
    } else try testing.expect(got == null);
}

test "bracket folding" {
    const c = Lines{ .items = &.{
        "fn main() {", // 0
        "    var a = [", // 1
        "        1, 2,", // 2
        "    ];", // 3
        "    if (x) { y(); }", // 4
        "} // done", // 5
    } };
    try expectRange(R(0, 5), rangeAt(c, 0, false, 4));
    try expectRange(R(1, 3), rangeAt(c, 1, false, 4));
    try expectRange(null, rangeAt(c, 4, false, 4));
    try expectRange(null, rangeAt(c, 5, false, 4));
    try expectRange(null, rangeAt(c, 99, false, 4));
}

test "bracket folding ignores strings and comments" {
    const c = Lines{ .items = &.{
        "let s = \"{\";", // 0
        "let t = '{'; // {", // 1
        "let u = 1; # {", // 2
        "fn f<'a>(x: &'a u8) {", // 3
        "}", // 4
        "} else {", // 5
        "  x", // 6
        "}", // 7
    } };
    try expectRange(null, rangeAt(c, 0, false, 4));
    try expectRange(null, rangeAt(c, 1, false, 4));
    try expectRange(null, rangeAt(c, 2, false, 4));
    try expectRange(R(3, 4), rangeAt(c, 3, false, 4));
    try expectRange(R(5, 7), rangeAt(c, 5, false, 4));
}

test "bracket folding nested and unclosed" {
    const c = Lines{ .items = &.{ "{", "  \"a\": {", "    \"b\": [1]", "  },", "  \"c\": [", "}", "}" } };
    try expectRange(R(0, 6), rangeAt(c, 0, false, 2));
    try expectRange(R(1, 3), rangeAt(c, 1, false, 2));
    // Mismatched kinds still pair by depth: the `[` at line 4 closes at the `}` on line 5.
    try expectRange(R(4, 5), rangeAt(c, 4, false, 2));
}

test "indentation folding python" {
    const c = Lines{ .items = &.{
        "def f(x):", // 0
        "    if x:", // 1
        "        return 1", // 2
        "", // 3
        "    return 2", // 4
        "", // 5
        "def g():", // 6
        "    pass", // 7
        "x = 1", // 8
    } };
    try expectRange(R(0, 4), rangeAt(c, 0, false, 4));
    try expectRange(R(1, 2), rangeAt(c, 1, false, 4));
    try expectRange(null, rangeAt(c, 2, false, 4));
    try expectRange(null, rangeAt(c, 3, false, 4));
    try expectRange(R(6, 7), rangeAt(c, 6, false, 4));
    try expectRange(null, rangeAt(c, 8, false, 4));
}

test "indentation folding yaml and tabs" {
    const c = Lines{ .items = &.{
        "services:", // 0
        "  web:", // 1
        "    image: x", // 2
        "    ports:", // 3
        "      - 80", // 4
        "  db:", // 5
        "\timage: y", // 6
        "other: 1", // 7
    } };
    try expectRange(R(0, 6), rangeAt(c, 0, false, 2));
    try expectRange(R(1, 4), rangeAt(c, 1, false, 2));
    try expectRange(R(3, 4), rangeAt(c, 3, false, 2));
    try expectRange(R(5, 6), rangeAt(c, 5, false, 4));
}

test "markdown headings" {
    const c = Lines{ .items = &.{
        "# Title", // 0
        "intro", // 1
        "## A", // 2
        "text", // 3
        "", // 4
        "### A1", // 5
        "deep", // 6
        "", // 7
        "## B", // 8
        "text", // 9
        "#hashtag", // 10
    } };
    try expectRange(R(0, 10), rangeAt(c, 0, true, 4));
    try expectRange(R(2, 6), rangeAt(c, 2, true, 4));
    try expectRange(R(5, 6), rangeAt(c, 5, true, 4)); // trailing blank trimmed
    try expectRange(R(8, 10), rangeAt(c, 8, true, 4));
    try expectRange(null, rangeAt(c, 1, true, 4));
    try expectRange(null, rangeAt(c, 10, true, 4));
}

test "markdown fenced blocks" {
    const c = Lines{ .items = &.{
        "# H", // 0
        "```zig", // 1
        "# not a heading", // 2
        "fn x() {", // 3
        "```", // 4
        "## real", // 5
        "~~~", // 6
        "a", // 7
        "~~~", // 8
        "```", // 9 unclosed
        "tail", // 10
    } };
    try expectRange(R(1, 4), rangeAt(c, 1, true, 4));
    try expectRange(null, rangeAt(c, 2, true, 4));
    try expectRange(null, rangeAt(c, 3, true, 4));
    try expectRange(R(0, 10), rangeAt(c, 0, true, 4));
    try expectRange(R(5, 10), rangeAt(c, 5, true, 4));
    try expectRange(R(6, 8), rangeAt(c, 6, true, 4));
    try expectRange(R(9, 10), rangeAt(c, 9, true, 4));
}

test "collectAll markdown and code" {
    const md = Lines{ .items = &.{ "# A", "x", "## B", "y", "", "# C", "```", "z", "```" } };
    var out: std.ArrayList(Range) = .empty;
    defer out.deinit(testing.allocator);
    try collectAll(testing.allocator, md, true, 4, &out);
    try testing.expectEqual(@as(usize, 4), out.items.len);
    try expectRange(R(0, 3), out.items[0]);
    try expectRange(R(2, 3), out.items[1]);
    try expectRange(R(5, 8), out.items[2]);
    try expectRange(R(6, 8), out.items[3]);
    for (out.items) |r| try expectRange(r, rangeAt(md, r.start, true, 4));

    out.clearRetainingCapacity();
    const code = Lines{ .items = &.{ "a {", "  b {", "  }", "}", "c" } };
    try collectAll(testing.allocator, code, false, 4, &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try expectRange(R(0, 3), out.items[0]);
    try expectRange(R(1, 2), out.items[1]);
}

test "toggle and isFolded" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    try testing.expect(try f.toggle(gpa, R(20, 30)));
    try testing.expect(try f.toggle(gpa, R(10, 50)));
    try testing.expect(!(try f.toggle(gpa, R(5, 5)))); // invalid
    try testing.expectEqual(@as(usize, 2), f.folded.items.len);
    try testing.expectEqual(@as(u32, 10), f.folded.items[0].start);
    try testing.expect(f.isFolded(10) and f.isFolded(20) and !f.isFolded(11));
    try testing.expect(!(try f.toggle(gpa, R(10, 50))));
    try testing.expect(!f.isFolded(10));
    f.clear();
    try testing.expectEqual(@as(usize, 0), f.folded.items.len);
}

test "nested fold visibility mapping" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    _ = try f.toggle(gpa, R(20, 30));
    _ = try f.toggle(gpa, R(10, 50));
    _ = try f.toggle(gpa, R(60, 62));
    const total: usize = 100;

    try testing.expectEqual(@as(usize, 40 + 2), f.totalHidden());
    try testing.expectEqual(@as(usize, 0), f.hiddenBefore(11));
    try testing.expectEqual(@as(usize, 5), f.hiddenBefore(16));
    try testing.expectEqual(@as(usize, 40), f.hiddenBefore(51));
    try testing.expectEqual(@as(usize, 40), f.hiddenBefore(60));
    try testing.expectEqual(@as(usize, 41), f.hiddenBefore(62));

    try testing.expect(f.isHidden(11) and f.isHidden(25) and f.isHidden(50));
    try testing.expect(!f.isHidden(10) and !f.isHidden(51) and !f.isHidden(60) and f.isHidden(61));
    try testing.expectEqual(@as(usize, 10), f.visibleLineFor(25));
    try testing.expectEqual(@as(usize, 10), f.visibleLineFor(50));
    try testing.expectEqual(@as(usize, 51), f.visibleLineFor(51));
    try testing.expectEqual(@as(usize, 60), f.visibleLineFor(62));

    try testing.expectEqual(@as(usize, 10), f.logicalToVisible(10));
    try testing.expectEqual(@as(usize, 10), f.logicalToVisible(33));
    try testing.expectEqual(@as(usize, 11), f.logicalToVisible(51));
    try testing.expectEqual(@as(usize, 51), f.visibleToLogical(11, total));
    try testing.expectEqual(@as(usize, 99), f.visibleToLogical(1000, total));

    const vis_total = total - f.totalHidden();
    for (0..vis_total) |v| {
        const l = f.visibleToLogical(v, total);
        try testing.expect(!f.isHidden(l));
        try testing.expectEqual(v, f.logicalToVisible(l));
    }
    for (0..total) |l| {
        if (f.isHidden(l)) continue;
        try testing.expectEqual(l, f.visibleToLogical(f.logicalToVisible(l), total));
    }
}

test "adjacent folds merge and navigation" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    _ = try f.toggle(gpa, R(2, 4));
    _ = try f.toggle(gpa, R(5, 7)); // header 5 is not hidden, spans 3..4 and 6..7
    _ = try f.toggle(gpa, R(4, 6)); // header 4 hidden by 2..4
    try testing.expectEqual(@as(usize, 5), f.totalHidden()); // 3..7
    try testing.expectEqual(@as(usize, 2), f.visibleLineFor(7));
    try testing.expectEqual(@as(usize, 8), f.nextVisible(2, 20));
    try testing.expectEqual(@as(usize, 2), f.nextVisible(1, 3));
}

test "next and prev visible" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    _ = try f.toggle(gpa, R(3, 6));
    try testing.expectEqual(@as(usize, 3), f.nextVisible(2, 10));
    try testing.expectEqual(@as(usize, 7), f.nextVisible(3, 10));
    try testing.expectEqual(@as(usize, 9), f.nextVisible(9, 10));
    try testing.expectEqual(@as(usize, 3), f.prevVisible(7));
    try testing.expectEqual(@as(usize, 2), f.prevVisible(3));
    try testing.expectEqual(@as(usize, 0), f.prevVisible(0));
}

test "unfoldContaining" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    _ = try f.toggle(gpa, R(10, 50));
    _ = try f.toggle(gpa, R(20, 30));
    _ = try f.toggle(gpa, R(60, 70));
    try testing.expect(!f.unfoldContaining(10)); // header is not inside
    try testing.expect(!f.unfoldContaining(55));
    try testing.expect(f.unfoldContaining(25)); // both contain 25
    try testing.expectEqual(@as(usize, 1), f.folded.items.len);
    try testing.expectEqual(@as(u32, 60), f.folded.items[0].start);
    try testing.expect(f.unfoldContaining(70));
    try testing.expectEqual(@as(usize, 0), f.folded.items.len);
}

test "applyEdit" {
    const gpa = testing.allocator;
    var f: Folds = .{};
    defer f.deinit(gpa);
    _ = try f.toggle(gpa, R(2, 4));
    _ = try f.toggle(gpa, R(10, 20));
    _ = try f.toggle(gpa, R(30, 40));

    // Edit between folds, one line added: later folds shift down.
    f.applyEdit(6, 6, 1);
    try testing.expectEqual(@as(usize, 3), f.folded.items.len);
    try testing.expectEqual(R(2, 4), f.folded.items[0]);
    try testing.expectEqual(R(11, 21), f.folded.items[1]);
    try testing.expectEqual(R(31, 41), f.folded.items[2]);

    // Two lines removed above: shift up.
    f.applyEdit(5, 7, -2);
    try testing.expectEqual(R(9, 19), f.folded.items[1]);
    try testing.expectEqual(R(29, 39), f.folded.items[2]);

    // Edit inside the interior unfolds that fold only.
    f.applyEdit(12, 12, 0);
    try testing.expectEqual(@as(usize, 2), f.folded.items.len);
    try testing.expectEqual(R(29, 39), f.folded.items[1]);

    // Edit on the header line unfolds it.
    f.applyEdit(2, 2, 0);
    try testing.expectEqual(@as(usize, 1), f.folded.items.len);

    // Edit spanning a fold unfolds.
    f.applyEdit(0, 100, -50);
    try testing.expectEqual(@as(usize, 0), f.folded.items.len);

}

test "touching folds keep the second fold header visible" {
    var f: Folds = .{};
    defer f.deinit(testing.allocator);
    _ = try f.toggle(testing.allocator, R(0, 5));
    _ = try f.toggle(testing.allocator, R(6, 10));
    try testing.expect(!f.isHidden(0));
    try testing.expect(f.isHidden(5));
    try testing.expect(!f.isHidden(6));
    try testing.expect(f.isHidden(7));
    try testing.expectEqual(@as(usize, 6), f.nextVisible(0, 20));
    try testing.expectEqual(@as(usize, 6), f.visibleLineFor(6));
    try testing.expectEqual(@as(usize, 9), f.totalHidden());
    try testing.expectEqual(@as(usize, 1), f.logicalToVisible(6));
    try testing.expectEqual(@as(usize, 6), f.visibleToLogical(1, 20));
    try testing.expectEqual(@as(usize, 11), f.visibleToLogical(2, 20));
}
