//! Regular expressions over UTF-8 text, through Foundation's NSRegularExpression
//! (ICU syntax), and Unicode-aware case checks. Offsets in and out are UTF-8
//! bytes; NSString counts UTF-16 units, so non-ASCII text carries a unit to
//! byte table. Every public function drains the autorelease pool it fills.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc.zig");

pub const Match = struct { start: usize, end: usize };
pub const Error = error{ InvalidPattern, OutOfMemory };

/// NSRegularExpressionCaseInsensitive and NSRegularExpressionAnchorsMatchLines.
const opt_case: usize = 1;
const opt_lines: usize = 16;
/// NSMatchingWithTransparentBounds | NSMatchingWithoutAnchoringBounds: a
/// search range hides nothing from lookbehind, `\b`, `^` or `$`.
const match_opts: usize = 8 | 16;
/// NSMatchingAnchored | the two above.
const match_opts_anchored: usize = 4 | 8 | 16;

fn compile(pattern: []const u8, case_insensitive: bool) ?objc.Id {
    if (pattern.len == 0) return null;
    const opts: usize = opt_lines | (if (case_insensitive) opt_case else 0);
    const re = objc.msg(objc.Id, objc.class("NSRegularExpression"), "regularExpressionWithPattern:options:error:", .{ objc.str(pattern), opts, @as(?*anyopaque, null) });
    return if (re == null) null else re;
}

pub fn isValid(pattern: []const u8) bool {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    return compile(pattern, false) != null;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

const Hit = struct { s: usize, e: usize, res: objc.Id };

/// The text as an NSString plus the map from UTF-16 units to byte offsets.
const Ctx = struct {
    text: []const u8,
    ns: objc.Id,
    /// Byte offset of each unit, plus text.len at the end; null for ASCII,
    /// where units and bytes coincide. Both halves of a surrogate pair map
    /// to the character's first byte.
    offs: ?[]u32,
    units: usize,
    re: objc.Id,
    whole: bool,

    fn init(gpa: Allocator, text: []const u8, pattern: []const u8, case_insensitive: bool, whole: bool) Error!Ctx {
        const re = compile(pattern, case_insensitive) orelse return error.InvalidPattern;
        var c: Ctx = .{ .text = text, .ns = null, .offs = null, .units = text.len, .re = re, .whole = whole };
        var ascii = true;
        for (text) |b| {
            if (b >= 0x80) {
                ascii = false;
                break;
            }
        }
        if (ascii) {
            c.ns = objc.str(text);
            return c;
        }
        var u16s: std.ArrayList(u16) = .empty;
        defer u16s.deinit(gpa);
        if (text.len >= std.math.maxInt(u32)) return error.OutOfMemory;
        var offs: std.ArrayList(u32) = .empty;
        errdefer offs.deinit(gpa);
        try u16s.ensureTotalCapacity(gpa, text.len);
        try offs.ensureTotalCapacity(gpa, text.len + 1);
        var i: usize = 0;
        while (i < text.len) {
            var cp: u21 = 0xFFFD;
            var n: usize = 1;
            if (std.unicode.utf8ByteSequenceLength(text[i])) |l| {
                if (i + l <= text.len) {
                    if (std.unicode.utf8Decode(text[i..][0..l])) |d| {
                        cp = d;
                        n = l;
                    } else |_| {}
                }
            } else |_| {}
            var pair: [2]u16 = undefined;
            for (objc.utf16(cp, &pair)) |u| {
                u16s.appendAssumeCapacity(u);
                offs.appendAssumeCapacity(@intCast(i));
            }
            i += n;
        }
        offs.appendAssumeCapacity(@intCast(text.len));
        c.units = u16s.items.len;
        c.ns = objc.msg(objc.Id, objc.class("NSString"), "stringWithCharacters:length:", .{ u16s.items.ptr, u16s.items.len });
        c.offs = try offs.toOwnedSlice(gpa);
        return c;
    }

    fn deinit(c: *Ctx, gpa: Allocator) void {
        if (c.offs) |o| gpa.free(o);
    }

    fn toByte(c: *const Ctx, u: usize) usize {
        const o = c.offs orelse return u;
        return o[@min(u, o.len - 1)];
    }

    /// The first unit whose byte offset is at least `b`.
    fn toUnit(c: *const Ctx, b: usize) usize {
        const o = c.offs orelse return @min(b, c.text.len);
        var lo: usize = 0;
        var hi: usize = o.len - 1;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (o[mid] < b) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// The unit after the character that starts at unit `u`.
    fn advance(c: *const Ctx, u: usize) usize {
        var n = u + 1;
        if (c.offs) |o| {
            while (n < o.len and n > 0 and o[n] == o[n - 1]) n += 1;
        }
        return n;
    }

    /// Whether a match keeps clear of word characters on each side that
    /// starts or ends with one.
    fn edgesOk(c: *const Ctx, s: usize, e: usize) bool {
        const sb = c.toByte(s);
        const eb = c.toByte(e);
        if (sb >= eb) return true;
        const t = c.text;
        if (isWord(t[sb]) and sb > 0 and isWord(t[sb - 1])) return false;
        if (isWord(t[eb - 1]) and eb < t.len and isWord(t[eb])) return false;
        return true;
    }

    /// The first match within units `[from, stop]`. The result object lives
    /// until the current autorelease pool drains.
    fn next(c: *const Ctx, from: usize, stop: usize) ?Hit {
        var pos = from;
        while (pos <= stop) {
            const res = objc.msg(objc.Id, c.re, "firstMatchInString:options:range:", .{ c.ns, match_opts, objc.Range{ .loc = pos, .len = stop - pos } });
            if (res == null) return null;
            const r = objc.msg(objc.Range, res, "range", .{});
            if (!c.whole or c.edgesOk(r.loc, r.loc + r.len)) return .{ .s = r.loc, .e = r.loc + r.len, .res = res };
            pos = c.advance(r.loc);
        }
        return null;
    }

    fn after(c: *const Ctx, h: Hit) usize {
        return if (h.e == h.s) c.advance(h.e) else h.e;
    }

    fn bound(c: *const Ctx, b: usize) usize {
        return c.toUnit(@min(b, c.text.len));
    }

    /// Appends `tmpl` for match `res`: `$n` takes the longest valid group
    /// number and copies that group's original bytes, `\x` is a literal `x`.
    fn expand(c: *const Ctx, gpa: Allocator, out: *std.ArrayList(u8), res: objc.Id, tmpl: []const u8) Allocator.Error!void {
        const groups = objc.msg(usize, res, "numberOfRanges", .{});
        var i: usize = 0;
        while (i < tmpl.len) {
            const ch = tmpl[i];
            if (ch == '\\' and i + 1 < tmpl.len) {
                try out.append(gpa, tmpl[i + 1]);
                i += 2;
            } else if (ch == '$' and i + 1 < tmpl.len and std.ascii.isDigit(tmpl[i + 1])) {
                var n: usize = tmpl[i + 1] - '0';
                i += 2;
                while (i < tmpl.len and std.ascii.isDigit(tmpl[i])) {
                    const next_n = n * 10 + (tmpl[i] - '0');
                    if (next_n >= groups) break;
                    n = next_n;
                    i += 1;
                }
                if (n >= groups) continue;
                const r = objc.msg(objc.Range, res, "rangeAtIndex:", .{n});
                if (r.loc == std.math.maxInt(usize)) continue;
                try out.appendSlice(gpa, c.text[c.toByte(r.loc)..c.toByte(r.loc + r.len)]);
            } else {
                try out.append(gpa, ch);
                i += 1;
            }
        }
    }
};

/// The first match that starts at or after `from` and ends by `stop`.
pub fn findNext(gpa: Allocator, text: []const u8, pattern: []const u8, from: usize, stop: usize, case_insensitive: bool, whole_word: bool) Error!?Match {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var c = try Ctx.init(gpa, text, pattern, case_insensitive, whole_word);
    defer c.deinit(gpa);
    const h = c.next(c.bound(from), c.bound(stop)) orelse return null;
    return .{ .start = c.toByte(h.s), .end = c.toByte(h.e) };
}

/// The match at or after `from`, or when `back` the last one that starts
/// before `from`, wrapping around inside `[range_start, range_end]`.
pub fn search(gpa: Allocator, text: []const u8, pattern: []const u8, from: usize, back: bool, range_start: usize, range_end: usize, case_insensitive: bool, whole_word: bool) Error!?Match {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var c = try Ctx.init(gpa, text, pattern, case_insensitive, whole_word);
    defer c.deinit(gpa);
    const lo = c.bound(range_start);
    const hi = @max(lo, c.bound(range_end));
    const at = std.math.clamp(c.bound(from), lo, hi);
    if (!back) {
        if (c.next(at, hi)) |h| return .{ .start = c.toByte(h.s), .end = c.toByte(h.e) };
        const h = c.next(lo, hi) orelse return null;
        return .{ .start = c.toByte(h.s), .end = c.toByte(h.e) };
    }
    var before: ?Match = null;
    var last: ?Match = null;
    var pos = lo;
    while (pos <= hi) {
        const inner = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(inner);
        const h = c.next(pos, hi) orelse break;
        const m: Match = .{ .start = c.toByte(h.s), .end = c.toByte(h.e) };
        last = m;
        if (h.s < at) before = m;
        if (h.s >= at) break;
        pos = c.after(h);
    }
    if (before) |m| return m;
    // Nothing earlier: wrap to the last match in the range.
    if (last != null and last.?.start < c.toByte(at)) return last;
    pos = at;
    while (pos <= hi) {
        const inner = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(inner);
        const h = c.next(pos, hi) orelse break;
        last = .{ .start = c.toByte(h.s), .end = c.toByte(h.e) };
        pos = c.after(h);
    }
    return last;
}

/// Non-overlapping matches in `[range_start, range_end]` that end at or
/// before `before`, and in all the range, the total counted up to `cap`.
pub fn countMatches(gpa: Allocator, text: []const u8, pattern: []const u8, before: usize, range_start: usize, range_end: usize, cap: usize, case_insensitive: bool, whole_word: bool) Error![2]usize {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var c = try Ctx.init(gpa, text, pattern, case_insensitive, whole_word);
    defer c.deinit(gpa);
    const hi = c.bound(range_end);
    var n = [2]usize{ 0, 0 };
    var pos = c.bound(range_start);
    while (pos <= hi and n[1] < cap) {
        const inner = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(inner);
        const h = c.next(pos, hi) orelse break;
        n[0] += @intFromBool(c.toByte(h.e) <= before);
        n[1] += 1;
        pos = c.after(h);
    }
    return n;
}

/// `template` with `$0`, `$1` and `\$` filled in for the match `m` of `pattern`.
pub fn expandReplacement(gpa: Allocator, text: []const u8, pattern: []const u8, m: Match, template: []const u8, case_insensitive: bool) Error![]u8 {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var c = try Ctx.init(gpa, text, pattern, case_insensitive, false);
    defer c.deinit(gpa);
    const s = c.bound(m.start);
    const e = c.bound(m.end);
    // Match from the same start, as the search that found `m` did.
    var res = objc.msg(objc.Id, c.re, "firstMatchInString:options:range:", .{ c.ns, match_opts_anchored, objc.Range{ .loc = s, .len = c.units - s } });
    if (res != null) {
        const r = objc.msg(objc.Range, res, "range", .{});
        if (r.loc + r.len != e) res = null;
    }
    if (res == null) res = objc.msg(objc.Id, c.re, "firstMatchInString:options:range:", .{ c.ns, match_opts_anchored, objc.Range{ .loc = s, .len = e - s } });
    if (res == null) return gpa.dupe(u8, template);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try c.expand(gpa, &out, res, template);
    return out.toOwnedSlice(gpa);
}

/// Replaces every match in `[range_start, range_end]`. `out` is the new text
/// for that whole range, so the caller swaps it in for the old one. `spots`
/// gets the first matches' replacements as byte ranges in the text after the
/// swap. Null `out` when nothing matched.
pub fn replaceAll(gpa: Allocator, text: []const u8, pattern: []const u8, template: []const u8, range_start: usize, range_end: usize, spots: [][2]usize, case_insensitive: bool, whole_word: bool) Error!struct { count: usize, out: ?[]u8 } {
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    var c = try Ctx.init(gpa, text, pattern, case_insensitive, whole_word);
    defer c.deinit(gpa);
    const lo = c.bound(range_start);
    const hi = @max(lo, c.bound(range_end));
    const rs = c.toByte(lo);
    const re = c.toByte(hi);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var n: usize = 0;
    var done = rs;
    var pos = lo;
    while (pos <= hi) {
        const inner = objc.objc_autoreleasePoolPush();
        defer objc.objc_autoreleasePoolPop(inner);
        const h = c.next(pos, hi) orelse break;
        try out.appendSlice(gpa, text[done..c.toByte(h.s)]);
        const start = rs + out.items.len;
        try c.expand(gpa, &out, h.res, template);
        if (n < spots.len) spots[n] = .{ start, rs + out.items.len };
        n += 1;
        done = c.toByte(h.e);
        pos = c.after(h);
    }
    if (n == 0) {
        out.deinit(gpa);
        return .{ .count = 0, .out = null };
    }
    try out.appendSlice(gpa, text[done..re]);
    return .{ .count = n, .out = try out.toOwnedSlice(gpa) };
}

/// Whether `s` holds an uppercase letter, in any script.
pub fn hasUnicodeUpper(s: []const u8) bool {
    var ascii = true;
    for (s) |b| {
        if (std.ascii.isUpper(b)) return true;
        if (b >= 0x80) ascii = false;
    }
    if (ascii) return false;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    const ns = objc.str(s);
    const lower = objc.msg(objc.Id, ns, "lowercaseString", .{});
    return !objc.msg(bool, ns, "isEqualToString:", .{lower});
}

/// Case-insensitive equality that folds non-ASCII letters too.
pub fn eqlIgnoreCaseUnicode(a: []const u8, b: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    const pool = objc.objc_autoreleasePoolPush();
    defer objc.objc_autoreleasePoolPop(pool);
    return objc.msg(isize, objc.str(a), "caseInsensitiveCompare:", .{objc.str(b)}) == 0;
}

const tt = std.testing;

fn expectMatch(want: ?Match, got: ?Match) !void {
    if (want) |w| {
        const g = got orelse return error.TestExpectedMatch;
        try tt.expectEqual(w.start, g.start);
        try tt.expectEqual(w.end, g.end);
    } else try tt.expect(got == null);
}

fn next(text: []const u8, pat: []const u8, from: usize, ci: bool, whole: bool) !?Match {
    return findNext(tt.allocator, text, pat, from, text.len, ci, whole);
}

test "isValid" {
    try tt.expect(isValid("a+b"));
    try tt.expect(isValid("(\\w+) (\\d)"));
    try tt.expect(!isValid("[unclosed"));
    try tt.expect(!isValid("(?bad)"));
    try tt.expect(!isValid(""));
}

test "findNext offsets with accents and emoji" {
    try expectMatch(.{ .start = 4, .end = 9 }, try next("one café two\ncafé", "caf.", 0, false, false));
    try expectMatch(.{ .start = 14, .end = 19 }, try next("one café two\ncafé", "caf.", 9, false, false));
    try expectMatch(.{ .start = 5, .end = 6 }, try next("a😀b😀", "b", 0, false, false));
    try expectMatch(.{ .start = 1, .end = 5 }, try next("a😀b😀", "😀", 0, false, false));
    try expectMatch(.{ .start = 6, .end = 10 }, try next("a😀b😀", "😀", 2, false, false));
    try expectMatch(null, try next("a😀b😀", "😀", 7, false, false));
}

test "findNext respects stop" {
    try expectMatch(null, try findNext(tt.allocator, "abc abc", "abc", 1, 6, false, false));
    try expectMatch(.{ .start = 4, .end = 7 }, try findNext(tt.allocator, "abc abc", "abc", 1, 7, false, false));
}

test "anchors match per line" {
    const text = "foo\nbar\nbaz";
    try expectMatch(.{ .start = 4, .end = 6 }, try next(text, "^ba", 0, false, false));
    try expectMatch(.{ .start = 8, .end = 10 }, try next(text, "^ba", 5, false, false));
    try expectMatch(.{ .start = 2, .end = 3 }, try next(text, "o$", 0, false, false));
    try expectMatch(.{ .start = 6, .end = 7 }, try next(text, "r$", 0, false, false));
}

test "case sensitivity" {
    try expectMatch(.{ .start = 6, .end = 11 }, try next("Hello hello", "hello", 0, false, false));
    try expectMatch(.{ .start = 0, .end = 5 }, try next("Hello hello", "hello", 0, true, false));
    try expectMatch(.{ .start = 3, .end = 8 }, try next("a, CAFÉ", "café", 0, true, false));
}

test "whole word" {
    try expectMatch(.{ .start = 7, .end = 10 }, try next("foobar foo", "foo", 0, false, true));
    try expectMatch(.{ .start = 0, .end = 3 }, try next("foobar foo", "foo", 0, false, false));
    try expectMatch(.{ .start = 1, .end = 3 }, try next("f()x", "\\(\\)", 0, false, true));
    try expectMatch(null, try next("cafés", "café", 0, false, true));
    try expectMatch(.{ .start = 0, .end = 5 }, try next("café au", "café", 0, false, true));
    try expectMatch(.{ .start = 4, .end = 7 }, try next("foo bar", "foo|bar", 1, false, true));
}

fn srch(text: []const u8, pat: []const u8, from: usize, back: bool) !?Match {
    return search(tt.allocator, text, pat, from, back, 0, text.len, false, false);
}

test "search wraps both ways" {
    const text = "ab ab ab";
    try expectMatch(.{ .start = 3, .end = 5 }, try srch(text, "ab", 3, false));
    try expectMatch(.{ .start = 6, .end = 8 }, try srch(text, "ab", 4, false));
    try expectMatch(.{ .start = 0, .end = 2 }, try srch(text, "ab", 7, false));
    try expectMatch(.{ .start = 0, .end = 2 }, try srch(text, "ab", 3, true));
    try expectMatch(.{ .start = 3, .end = 5 }, try srch(text, "ab", 6, true));
    try expectMatch(.{ .start = 6, .end = 8 }, try srch(text, "ab", 0, true));
    try expectMatch(null, try srch(text, "zz", 0, true));
    try expectMatch(null, try srch(text, "zz", 0, false));
}

test "search inside a range and with multibyte text" {
    try expectMatch(.{ .start = 3, .end = 5 }, try search(tt.allocator, "ab ab ab", "ab", 0, false, 3, 5, false, false));
    try expectMatch(.{ .start = 3, .end = 5 }, try search(tt.allocator, "ab ab ab", "ab", 8, true, 3, 5, false, false));
    try expectMatch(.{ .start = 6, .end = 10 }, try srch("a😀b😀", "😀", 6, false));
    try expectMatch(.{ .start = 1, .end = 5 }, try srch("a😀b😀", "😀", 6, true));
}

test "invalid pattern is an error" {
    try tt.expectError(error.InvalidPattern, next("abc", "[x", 0, false, false));
    try tt.expectError(error.InvalidPattern, search(tt.allocator, "abc", "", 0, false, 0, 3, false, false));
}

test "invalid UTF-8 in the text keeps offsets" {
    try expectMatch(.{ .start = 2, .end = 3 }, try next("\xff\xfeb", "b", 0, false, false));
}

test "countMatches" {
    const a = tt.allocator;
    try tt.expectEqual([2]usize{ 2, 3 }, try countMatches(a, "ab ab ab", "ab", 5, 0, 8, 100, false, false));
    try tt.expectEqual([2]usize{ 2, 2 }, try countMatches(a, "ab ab ab", "ab", 8, 0, 8, 2, false, false));
    try tt.expectEqual([2]usize{ 2, 2 }, try countMatches(a, "ab ab ab", "ab", 8, 3, 8, 100, false, false));
    try tt.expectEqual([2]usize{ 3, 3 }, try countMatches(a, "a\nb\nc", "^", 100, 0, 5, 100, false, false));
    try tt.expectEqual([2]usize{ 0, 0 }, try countMatches(a, "xyz", "q", 3, 0, 3, 100, false, false));
}

test "zero-length matches terminate" {
    const a = tt.allocator;
    const n = try countMatches(a, "baab", "a*", 100, 0, 4, 100, false, false);
    try tt.expect(n[1] >= 3 and n[1] <= 5);
    const cap = try countMatches(a, "😀😀😀", "x*", 100, 0, 12, 100, false, false);
    try tt.expectEqual(@as(usize, 4), cap[1]);
    var spots: [8][2]usize = undefined;
    const r = try replaceAll(a, "ab", "x*", "-", 0, 2, &spots, false, false);
    defer if (r.out) |o| a.free(o);
    try tt.expect(r.count >= 2);
    try tt.expect(r.out != null);
}

test "expandReplacement" {
    const a = tt.allocator;
    const pat = "(\\w+) (\\w+)";
    const m: Match = .{ .start = 0, .end = 10 };
    const x = try expandReplacement(a, "John Smith", pat, m, "$2, $1", false);
    defer a.free(x);
    try tt.expectEqualStrings("Smith, John", x);
    const y = try expandReplacement(a, "John Smith", pat, m, "$0!", false);
    defer a.free(y);
    try tt.expectEqualStrings("John Smith!", y);
    const z = try expandReplacement(a, "John Smith", pat, m, "\\$1", false);
    defer a.free(z);
    try tt.expectEqualStrings("$1", z);
    const w = try expandReplacement(a, "x café y", "caf(.)", .{ .start = 2, .end = 7 }, "<$1>", false);
    defer a.free(w);
    try tt.expectEqualStrings("<é>", w);
}

test "replacement keeps invalid UTF-8 inside captured groups" {
    const a = tt.allocator;
    const text = "k=\xE9";
    const x = try expandReplacement(a, text, "(\\w+)=(.*)", .{ .start = 0, .end = 3 }, "$1: $2", false);
    defer a.free(x);
    try tt.expectEqualStrings("k: \xE9", x);
    var spots: [2][2]usize = undefined;
    const r = try replaceAll(a, text, "(\\w+)=(.*)", "$1: $2", 0, 3, &spots, false, false);
    defer if (r.out) |o| a.free(o);
    try tt.expectEqualStrings("k: \xE9", r.out.?);
}

test "replaceAll with groups and spots" {
    const a = tt.allocator;
    var spots: [4][2]usize = undefined;
    const r = try replaceAll(a, "a1 b2 c3", "([a-z])(\\d)", "$2$1", 0, 8, &spots, false, false);
    defer a.free(r.out.?);
    try tt.expectEqual(@as(usize, 3), r.count);
    try tt.expectEqualStrings("1a 2b 3c", r.out.?);
    try tt.expectEqual([2]usize{ 0, 2 }, spots[0]);
    try tt.expectEqual([2]usize{ 3, 5 }, spots[1]);
    try tt.expectEqual([2]usize{ 6, 8 }, spots[2]);
}

test "replaceAll range, lengths and no match" {
    const a = tt.allocator;
    var spots: [2][2]usize = undefined;
    const r = try replaceAll(a, "a1 b2 c3", "([a-z])(\\d)", "$2$1", 3, 8, &spots, false, false);
    defer a.free(r.out.?);
    try tt.expectEqual(@as(usize, 2), r.count);
    try tt.expectEqualStrings("2b 3c", r.out.?);
    try tt.expectEqual([2]usize{ 3, 5 }, spots[0]);
    try tt.expectEqual([2]usize{ 6, 8 }, spots[1]);

    const g = try replaceAll(a, "x aa y aa", "a+", "b", 0, 9, &spots, false, false);
    defer a.free(g.out.?);
    try tt.expectEqual(@as(usize, 2), g.count);
    try tt.expectEqualStrings("x b y b", g.out.?);
    try tt.expectEqual([2]usize{ 2, 3 }, spots[0]);
    try tt.expectEqual([2]usize{ 6, 7 }, spots[1]);

    // More matches than spots: all replaced, the first spots recorded.
    var one: [1][2]usize = undefined;
    const h = try replaceAll(a, "x aa y aa", "a+", "b", 0, 9, &one, false, false);
    defer a.free(h.out.?);
    try tt.expectEqual(@as(usize, 2), h.count);

    const none = try replaceAll(a, "hello", "z", "y", 0, 5, &spots, false, false);
    try tt.expectEqual(@as(usize, 0), none.count);
    try tt.expect(none.out == null);
}

test "replaceAll over multibyte text" {
    const a = tt.allocator;
    var spots: [4][2]usize = undefined;
    const r = try replaceAll(a, "café 😀 café", "caf(.)", "[$1]", 0, 17, &spots, false, false);
    defer a.free(r.out.?);
    try tt.expectEqualStrings("[é] 😀 [é]", r.out.?);
    try tt.expectEqual([2]usize{ 0, 4 }, spots[0]);
    try tt.expectEqual([2]usize{ 10, 14 }, spots[1]);
    const w = try replaceAll(a, "Foo foo fooo", "foo", "x", 0, 12, &spots, true, true);
    defer a.free(w.out.?);
    try tt.expectEqual(@as(usize, 2), w.count);
    try tt.expectEqualStrings("x x fooo", w.out.?);
}

test "hasUnicodeUpper" {
    try tt.expect(!hasUnicodeUpper("café"));
    try tt.expect(hasUnicodeUpper("Café"));
    try tt.expect(!hasUnicodeUpper("über"));
    try tt.expect(hasUnicodeUpper("ÜBER"));
    try tt.expect(hasUnicodeUpper("Ω"));
    try tt.expect(!hasUnicodeUpper("ω"));
    try tt.expect(!hasUnicodeUpper("plain 123"));
    try tt.expect(hasUnicodeUpper("plAin"));
}

test "eqlIgnoreCaseUnicode" {
    try tt.expect(eqlIgnoreCaseUnicode("café", "CAFÉ"));
    try tt.expect(eqlIgnoreCaseUnicode("über", "ÜBER"));
    try tt.expect(eqlIgnoreCaseUnicode("Hello", "hELLO"));
    try tt.expect(!eqlIgnoreCaseUnicode("café", "cafe"));
    try tt.expect(!eqlIgnoreCaseUnicode("abc", "abcd"));
}
