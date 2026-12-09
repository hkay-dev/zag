//! Caret, selection and the edit commands, on top of a Buffer. Knows
//! nothing about windows or drawing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const buffer = @import("buffer.zig");
const Buffer = buffer.Buffer;
const regex = @import("regex.zig");

/// Columns between tab stops when an editor doesn't set its own.
pub const default_tab_width = 4;
const spaces: [256]u8 = @splat(' ');

pub const Motion = enum { left, right, word_left, word_right, home, end, line_start, line_end, top, bottom };
/// What a file's leading white space shows: tab-indented lines at least as
/// many as space-indented ones (`tab`), or else the columns one space
/// indent step takes (`spaces`). Null `spaces` and no `tab` when the file
/// shows no indent of its own.
pub const IndentMarks = struct { tab: bool = false, spaces: ?u8 = null };
pub const JsonResult = union(enum) { ok: [2]usize, empty, bad: struct { at: usize, end: bool } };
/// A match's byte range.
pub const Match = regex.Match;
/// One caret: where its selection started, where it is, and the display
/// column up and down try to keep.
pub const Caret = struct { anchor: usize, cur: usize, want: ?usize = null };
pub const SortMode = enum { asc, desc, asc_ci, numeric };
pub const CaseMode = enum { upper, lower, title };
/// Copied text, and whether it is whole lines copied from an empty selection.
pub const Clip = struct { text: []u8, whole_line: bool };

/// How many lines `indentMarks` reads.
const indent_scan_lines = 2000;
/// Most carets `selectAllOccurrences` makes.
pub const max_carets = 1000;

/// The last tag an editor took; see `Editor.tag`.
var tags: u32 = 0;

fn newTag() u32 {
    tags +%= 1;
    if (tags == 0) tags = 1;
    return tags;
}

pub fn indentMarks(b: *const Buffer) IndentMarks {
    var tabs: usize = 0;
    var spaced: usize = 0;
    // How often each step of 1 to 8 columns separates neighboring lines.
    var steps: [9]usize = @splat(0);
    // Indent of the last non-blank line; null after one that starts with a tab.
    var prev: ?usize = 0;
    for (0..@min(b.lines(), indent_scan_lines)) |i| {
        const l = b.line(i);
        const ws = leadingWs(l);
        if (ws == l.len) continue;
        if (std.mem.indexOfScalar(u8, l[0..ws], '\t') != null) {
            if (l[0] == '\t') tabs += 1;
            prev = null;
            continue;
        }
        if (ws > 0) spaced += 1;
        if (prev) |p| {
            const d = if (ws > p) ws - p else p - ws;
            if (d < steps.len) steps[d] += 1;
        }
        prev = ws;
    }
    if (tabs > 0 and tabs >= spaced) return .{ .tab = true };
    if (spaced == 0) return .{};
    // The most common step wins; ties go to the more usual width.
    var best: u8 = 0;
    for ([_]u8{ 4, 2, 8, 3, 6, 5, 7 }) |d| {
        if (steps[d] > 0 and (best == 0 or steps[d] > steps[best])) best = d;
    }
    return .{ .spaces = if (best == 0) null else best };
}

/// A byte slice read through the calls a Buffer answers, so the same
/// motion code serves both.
const Bytes = struct {
    s: []const u8,
    fn len(b: Bytes) usize {
        return b.s.len;
    }
    fn byteAt(b: Bytes, i: usize) u8 {
        return b.s[i];
    }
};

/// One replacement in a multi-caret edit: `start..end` becomes `new`, and
/// the caret lands at `anchor` and `cur` bytes into `new`.
const Plan = struct { start: usize, end: usize, new: []const u8 = "", anchor: usize = 0, cur: usize = 0 };

/// One replacement whose carets follow the text around it.
const Change = struct { start: usize, end: usize, new: []const u8 };

/// Every caret in document order, and which one is the primary.
const Carets = struct { list: []Caret, primary: usize };

fn span(c: Caret) [2]usize {
    return .{ @min(c.anchor, c.cur), @max(c.anchor, c.cur) };
}

pub const Editor = struct {
    /// The text, which other editors may share (see `initShared`).
    buf: *Buffer,
    cur: usize = 0,
    anchor: usize = 0,
    /// Display column that up/down try to keep.
    want: ?usize = null,
    /// The last edit was typing, so the next keystroke joins its undo step.
    typing: bool = false,
    indent: []const u8 = "    ",
    eol: []const u8 = "\n",
    /// Columns between tab stops, and the width of one spaces indent.
    tab_width: u8 = default_tab_width,
    /// The file's own text showed `indent`, so settings shouldn't replace it.
    detected_indent: bool = false,
    /// Carets besides the primary one, in document order, never
    /// overlapping each other or the primary.
    extra: std.ArrayList(Caret) = .empty,
    /// Selections `expandSelection` grew from, newest last.
    sel_stack: std.ArrayList([2]usize) = .empty,
    /// Where `addNextOccurrence` searches next; null once anything else
    /// moves a caret.
    next_from: ?usize = null,
    /// Names this editor's edits in its buffer's journal.
    tag: u32 = 0,
    /// The buffer's `changes` this editor's carets last caught up with.
    seen: u64 = 0,

    pub fn init(gpa: Allocator, bytes: []const u8) !Editor {
        return initOwned(gpa, try gpa.dupe(u8, bytes));
    }

    pub fn initOwned(gpa: Allocator, bytes: []u8) !Editor {
        var e: Editor = .{ .buf = try Buffer.createOwned(gpa, bytes), .tag = newTag() };
        e.detectStyle();
        return e;
    }

    /// Another editor on `buf`, with its own carets and selection history.
    /// Edits through either show in both; see `follow`.
    pub fn initShared(buf: *Buffer) Editor {
        var e: Editor = .{ .buf = buf.retain(), .tag = newTag(), .seen = buf.changes };
        e.detectStyle();
        return e;
    }

    /// The buffer, with the edits made through it from here on named as
    /// this editor's.
    pub fn authored(e: *Editor) *Buffer {
        e.buf.author = e.tag;
        return e.buf;
    }

    /// Moves the carets past the edits that other editors sharing the
    /// buffer made since this one last looked. Too far behind to replay
    /// them, it just keeps the carets inside the text.
    pub fn follow(e: *Editor) void {
        const b = e.buf;
        if (e.seen == b.changes) return;
        // Alone on its buffer, it made every change since itself.
        if (b.refs == 1) {
            e.seen = b.changes;
            return;
        }
        if (b.changes - e.seen > buffer.journal_len) {
            e.settleCarets();
        } else {
            var shifted = false;
            while (e.seen < b.changes) : (e.seen += 1) {
                const c = b.changeAt(e.seen).?;
                if (c.author == e.tag) continue;
                e.shiftCarets(c.pos, c.old_len, c.new_len);
                shifted = true;
            }
            if (shifted) e.settleCarets();
        }
        e.seen = b.changes;
    }

    /// Whether another editor holds this one's buffer too.
    pub fn isShared(e: *const Editor) bool {
        return e.buf.refs > 1;
    }

    /// Moves every caret past an edit another editor on the same buffer
    /// made: `old_len` bytes at `pos` became `new_len` bytes. Carets inside
    /// the replaced bytes go to its start.
    pub fn adjustForExternalEdit(e: *Editor, pos: usize, old_len: usize, new_len: usize) void {
        e.shiftCarets(pos, old_len, new_len);
        e.settleCarets();
    }

    /// Where a caret at `p` lands after `old_len` bytes at `pos` became
    /// `new_len` bytes. Pure offset arithmetic: no clamping to the buffer,
    /// which already holds later edits while a journal replays.
    fn shiftPos(p: usize, pos: usize, old_len: usize, new_len: usize) usize {
        const end = pos + old_len;
        if (p <= pos) return p;
        if (p >= end) return p - old_len + new_len;
        return pos;
    }

    /// Shifts every caret past one edit, leaving them unclamped until
    /// `settleCarets`.
    fn shiftCarets(e: *Editor, pos: usize, old_len: usize, new_len: usize) void {
        e.anchor = shiftPos(e.anchor, pos, old_len, new_len);
        e.cur = shiftPos(e.cur, pos, old_len, new_len);
        for (e.extra.items) |*c| {
            c.anchor = shiftPos(c.anchor, pos, old_len, new_len);
            c.cur = shiftPos(c.cur, pos, old_len, new_len);
        }
    }

    /// Puts shifted carets inside the buffer on character starts and drops
    /// the state that depended on where they were.
    fn settleCarets(e: *Editor) void {
        const n = e.buf.len();
        e.anchor = charStartBuf(e.buf, @min(e.anchor, n));
        e.cur = charStartBuf(e.buf, @min(e.cur, n));
        for (e.extra.items) |*c| {
            c.anchor = charStartBuf(e.buf, @min(c.anchor, n));
            c.cur = charStartBuf(e.buf, @min(c.cur, n));
        }
        e.want = null;
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
    }

    /// Picks the line ending and indent that Return and Tab insert from the
    /// file's own text.
    fn detectStyle(e: *Editor) void {
        const b = e.buf;
        e.eol = "\n";
        if (b.lines() > 1) {
            const nl = b.lineStart(1) - 1;
            if (nl > 0 and b.byteAt(nl - 1) == '\r') e.eol = "\r\n";
        }
        const m = indentMarks(b);
        e.detected_indent = m.tab or m.spaces != null;
        if (m.tab) {
            e.indent = "\t";
        } else if (m.spaces) |n| {
            e.indent = spaces[0..n];
            e.tab_width = n;
        } else e.indent = "    ";
    }

    pub fn deinit(e: *Editor, gpa: Allocator) void {
        e.extra.deinit(gpa);
        e.sel_stack.deinit(gpa);
        e.buf.release(gpa);
    }

    pub fn len(e: *const Editor) usize {
        return e.buf.len();
    }

    /// The whole text as one slice, valid until the next edit. Moves the
    /// buffer's gap, so typing and caret motion read through `buf` instead.
    pub fn text(e: *Editor) []const u8 {
        return e.buf.flat();
    }

    pub fn sel(e: *const Editor) [2]usize {
        return .{ @min(e.cur, e.anchor), @max(e.cur, e.anchor) };
    }

    pub fn hasSel(e: *const Editor) bool {
        return e.cur != e.anchor;
    }

    /// Sets the one selection, dropping every other caret.
    pub fn select(e: *Editor, anchor: usize, cur: usize) void {
        e.extra.clearRetainingCapacity();
        e.place(anchor, cur);
    }

    /// Sets the primary selection and keeps the other carets.
    fn place(e: *Editor, anchor: usize, cur: usize) void {
        e.anchor = charStartBuf(e.buf, anchor);
        e.cur = charStartBuf(e.buf, cur);
        e.want = null;
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
    }

    pub fn moveTo(e: *Editor, pos: usize, extend: bool) void {
        e.select(if (extend) e.anchor else pos, pos);
    }

    fn primary(e: *const Editor) Caret {
        return .{ .anchor = e.anchor, .cur = e.cur, .want = e.want };
    }

    pub fn hasMulti(e: *const Editor) bool {
        return e.extra.items.len > 0;
    }

    pub fn clearExtra(e: *Editor) void {
        e.extra.clearRetainingCapacity();
    }

    pub fn caretCount(e: *const Editor) usize {
        return 1 + e.extra.items.len;
    }

    /// Caret `idx`: 0 is the primary, the rest the others in document order.
    pub fn caretAt(e: *const Editor, idx: usize) Caret {
        return if (idx == 0) e.primary() else e.extra.items[idx - 1];
    }

    pub fn move(e: *Editor, m: Motion, extend: bool) void {
        if (e.hasMulti()) {
            for (e.extra.items) |*c| c.* = e.moved(c.*, m, extend);
            const p = e.moved(e.primary(), m, extend);
            e.anchor = p.anchor;
            e.cur = p.cur;
            e.settle();
            return;
        }
        const c = e.moved(e.primary(), m, extend);
        e.select(c.anchor, c.cur);
    }

    /// Where motion `m` takes caret `c`.
    fn moved(e: *const Editor, c: Caret, m: Motion, extend: bool) Caret {
        if (!extend and c.anchor != c.cur and (m == .left or m == .right)) {
            const p = span(c)[@intFromBool(m == .right)];
            return .{ .anchor = p, .cur = p };
        }
        const p = e.targetAt(c.cur, m);
        return .{ .anchor = if (extend) c.anchor else p, .cur = p };
    }

    /// Moves every caret `delta_lines` lines down (up when negative),
    /// keeping each one's display column, and merges carets that meet.
    pub fn moveVert(e: *Editor, delta_lines: isize, extend: bool) void {
        for (e.extra.items) |*c| c.* = e.vertical(c.*, delta_lines, extend);
        const p = e.vertical(e.primary(), delta_lines, extend);
        e.anchor = p.anchor;
        e.cur = p.cur;
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
        e.want = p.want;
    }

    fn vertical(e: *const Editor, c: Caret, delta: isize, extend: bool) Caret {
        const b = e.buf;
        const tw = e.tabWidth();
        const row = b.lineOf(c.cur);
        const col = c.want orelse colOf(b.line(row), 0, 0, c.cur - b.lineStart(row), tw);
        const to = @as(isize, @intCast(row)) + delta;
        const p = if (to < 0) 0 else if (to >= @as(isize, @intCast(b.lines()))) b.len() else blk: {
            const r: usize = @intCast(to);
            break :blk b.lineStart(r) + byteAtCol(b.line(r), @floatFromInt(col), tw);
        };
        return .{ .anchor = if (extend) c.anchor else p, .cur = p, .want = col };
    }

    fn targetAt(e: *const Editor, cur: usize, m: Motion) usize {
        const b = e.buf;
        const row = b.lineOf(cur);
        return switch (m) {
            .left => if (cur == b.lineStart(row) and row > 0) b.lineEnd(row - 1) else prevClusterBuf(b, cur),
            .right => if (cur == b.lineEnd(row) and row + 1 < b.lines()) b.lineStart(row + 1) else nextClusterBuf(b, cur),
            .word_left => wordLeftBuf(b, cur),
            .word_right => wordRightBuf(b, cur),
            .home => blk: {
                const ls = b.lineStart(row);
                const nb = ls + leadingWs(b.line(row));
                break :blk if (cur == nb) ls else nb;
            },
            .line_start => b.lineStart(row),
            .end, .line_end => b.lineEnd(row),
            .top => 0,
            .bottom => b.len(),
        };
    }

    /// Lines up every caret on a character start, merges carets that
    /// overlap, and ends any typing run or selection history.
    fn settle(e: *Editor) void {
        const b = e.buf;
        e.anchor = charStartBuf(b, e.anchor);
        e.cur = charStartBuf(b, e.cur);
        for (e.extra.items) |*c| {
            c.anchor = charStartBuf(b, c.anchor);
            c.cur = charStartBuf(b, c.cur);
            c.want = null;
        }
        e.want = null;
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
    }

    /// Sorts the other carets and merges any that overlap, into the
    /// primary when they overlap it.
    fn normalize(e: *Editor) void {
        const items = e.extra.items;
        std.mem.sort(Caret, items, {}, caretLess);
        var n: usize = 0;
        for (items) |c| {
            if (n > 0 and overlaps(items[n - 1], c)) {
                items[n - 1] = merged(items[n - 1], c);
            } else {
                items[n] = c;
                n += 1;
            }
        }
        e.extra.shrinkRetainingCapacity(n);
        var p = e.primary();
        var changed = true;
        while (changed) {
            changed = false;
            var i: usize = 0;
            while (i < e.extra.items.len) {
                const c = e.extra.items[i];
                if (overlaps(p, c)) {
                    p = merged(p, c);
                    _ = e.extra.orderedRemove(i);
                    changed = true;
                } else i += 1;
            }
        }
        e.anchor = p.anchor;
        e.cur = p.cur;
        e.want = p.want;
    }

    /// Undoes the edits of group `g` that went in before one failed, so
    /// every caret still points into the text it was placed in.
    fn rollback(e: *Editor, gpa: Allocator, g: u64) void {
        while (e.buf.undoGroup() == g) _ = e.authored().undo(gpa) catch break;
        // Undo itself ran out of memory: keep the carets inside the text.
        const n = e.buf.len();
        e.anchor = @min(e.anchor, n);
        e.cur = @min(e.cur, n);
        for (e.extra.items) |*c| c.* = .{ .anchor = @min(c.anchor, n), .cur = @min(c.cur, n) };
        e.settle();
    }

    fn caretLess(_: void, a: Caret, b: Caret) bool {
        const x = span(a);
        const y = span(b);
        return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
    }

    fn overlaps(a: Caret, b: Caret) bool {
        const x = span(a);
        const y = span(b);
        return x[0] == y[0] or (x[0] < y[1] and y[0] < x[1]);
    }

    /// `a` grown to cover `b`, keeping `a`'s direction.
    fn merged(a: Caret, b: Caret) Caret {
        const x = span(a);
        const y = span(b);
        const lo = @min(x[0], y[0]);
        const hi = @max(x[1], y[1]);
        if (lo == x[0] and hi == x[1]) return a;
        return if (a.cur < a.anchor) .{ .anchor = hi, .cur = lo } else .{ .anchor = lo, .cur = hi };
    }

    /// Every caret in document order, allocated from `a`.
    fn gather(e: *const Editor, a: Allocator) !Carets {
        const list = try a.alloc(Caret, e.extra.items.len + 1);
        const lo = e.sel()[0];
        var k: usize = 0;
        while (k < e.extra.items.len and span(e.extra.items[k])[0] < lo) k += 1;
        @memcpy(list[0..k], e.extra.items[0..k]);
        list[k] = e.primary();
        @memcpy(list[k + 1 ..], e.extra.items[k..]);
        return .{ .list = list, .primary = k };
    }

    /// Applies one plan per caret, in document order, as one undo step:
    /// from the last to the first, so earlier offsets hold. A plan that
    /// starts inside the one before it is cut to start where that one ends.
    fn commit(e: *Editor, gpa: Allocator, plans: []Plan, prim: usize) !void {
        var prev_end: usize = 0;
        var edits: usize = 0;
        for (plans) |*p| {
            if (p.start < prev_end) {
                p.start = prev_end;
                p.end = @max(p.end, p.start);
            }
            prev_end = @max(prev_end, p.end);
            if (p.start != p.end or p.new.len > 0) edits += 1;
        }
        try e.extra.ensureTotalCapacity(gpa, plans.len);
        // Room for `rollback` to undo without allocating.
        try e.buf.redos.ensureUnusedCapacity(gpa, edits);
        if (edits > 0) {
            const g = e.buf.beginGroup();
            defer e.buf.endGroup();
            errdefer e.rollback(gpa, g);
            var i = plans.len;
            while (i > 0) {
                i -= 1;
                const p = plans[i];
                try e.authored().replace(gpa, p.start, p.end, p.new, e.cur, false);
            }
        }
        var shift: isize = 0;
        e.extra.clearRetainingCapacity();
        for (plans, 0..) |p, i| {
            const base: usize = @intCast(@as(isize, @intCast(p.start)) + shift);
            shift += @as(isize, @intCast(p.new.len)) - @as(isize, @intCast(p.end - p.start));
            const c: Caret = .{ .anchor = base + p.anchor, .cur = base + p.cur };
            if (i == prim) {
                e.anchor = c.anchor;
                e.cur = c.cur;
            } else e.extra.appendAssumeCapacity(c);
        }
        e.settle();
    }

    /// Applies changes in document order as one undo step and moves every
    /// caret with the text around it. `joined` records them as one edit
    /// over the whole span, else each is its own edit in one group.
    fn commitMapped(e: *Editor, gpa: Allocator, ch: []const Change, joined: bool) !bool {
        if (ch.len == 0) return false;
        const b = e.buf;
        if (joined or ch.len == 1) {
            const start = ch[0].start;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var done = start;
            for (ch) |c| {
                try appendRange(gpa, &out, b, done, c.start);
                try out.appendSlice(gpa, c.new);
                done = c.end;
            }
            try e.authored().replace(gpa, start, done, out.items, e.cur, false);
        } else {
            try b.redos.ensureUnusedCapacity(gpa, ch.len);
            const g = b.beginGroup();
            defer b.endGroup();
            errdefer e.rollback(gpa, g);
            var i = ch.len;
            while (i > 0) {
                i -= 1;
                try e.authored().replace(gpa, ch[i].start, ch[i].end, ch[i].new, e.cur, false);
            }
        }
        e.anchor = mapPos(ch, e.anchor);
        e.cur = mapPos(ch, e.cur);
        for (e.extra.items) |*c| {
            c.anchor = mapPos(ch, c.anchor);
            c.cur = mapPos(ch, c.cur);
        }
        e.settle();
        return true;
    }

    /// Replaces the selection with `s`, at every caret.
    pub fn insert(e: *Editor, gpa: Allocator, s: []const u8) !void {
        if (e.hasMulti()) return e.insertEach(gpa, s);
        return e.insertOne(gpa, s);
    }

    fn insertOne(e: *Editor, gpa: Allocator, s: []const u8) !void {
        const r = e.sel();
        // One typed character, ASCII or not and including emoji built from
        // several code points, joins the typing run; a newline starts the
        // next one.
        const one = oneCluster(s);
        try e.authored().replace(gpa, r[0], r[1], s, e.cur, e.typing and !e.hasSel() and one and s[0] != '\n');
        e.select(r[0] + s.len, r[0] + s.len);
        e.typing = one;
    }

    fn insertEach(e: *Editor, gpa: Allocator, s: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const g = try e.gather(arena.allocator());
        const plans = try arena.allocator().alloc(Plan, g.list.len);
        for (g.list, plans) |c, *p| {
            const r = span(c);
            p.* = .{ .start = r[0], .end = r[1], .new = s, .anchor = s.len, .cur = s.len };
        }
        try e.commit(gpa, plans, g.primary);
    }

    /// Inserts pasted text with its `\n` and `\r\n` breaks turned into the
    /// file's own line ending. With several carets and one pasted line per
    /// caret, each caret gets its own line, in document order.
    pub fn paste(e: *Editor, gpa: Allocator, s: []const u8) !void {
        if (e.hasMulti() and try e.pasteEach(gpa, s)) return;
        var rest = s;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            if ((i > 0 and rest[i - 1] == '\r') != (e.eol.len == 2)) break;
            rest = rest[i + 1 ..];
        } else return e.insert(gpa, s);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try out.appendSlice(gpa, s[0 .. s.len - rest.len]);
        while (std.mem.indexOfScalar(u8, rest, '\n')) |i| {
            try out.appendSlice(gpa, rest[0 .. if (i > 0 and rest[i - 1] == '\r') i - 1 else i]);
            try out.appendSlice(gpa, e.eol);
            rest = rest[i + 1 ..];
        }
        try out.appendSlice(gpa, rest);
        try e.insert(gpa, out.items);
    }

    /// Pastes line `i` of `s` at caret `i`; false when the line count
    /// doesn't match the carets.
    fn pasteEach(e: *Editor, gpa: Allocator, s: []const u8) !bool {
        const body = if (std.mem.endsWith(u8, s, "\n")) s[0 .. s.len - 1] else s;
        if (std.mem.count(u8, body, "\n") + 1 != e.caretCount()) return false;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const g = try e.gather(arena.allocator());
        const plans = try arena.allocator().alloc(Plan, g.list.len);
        var it = std.mem.splitScalar(u8, body, '\n');
        for (g.list, plans) |c, *p| {
            const raw = it.next().?;
            const l = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
            const r = span(c);
            p.* = .{ .start = r[0], .end = r[1], .new = l, .anchor = l.len, .cur = l.len };
        }
        try e.commit(gpa, plans, g.primary);
        return true;
    }

    /// Newline that keeps the current line's indentation.
    pub fn newline(e: *Editor, gpa: Allocator) !void {
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const g = try e.gather(a);
            const plans = try a.alloc(Plan, g.list.len);
            for (g.list, plans) |c, *p| {
                const s = try e.newlineText(a, c.cur);
                const r = span(c);
                p.* = .{ .start = r[0], .end = r[1], .new = s, .anchor = s.len, .cur = s.len };
            }
            return e.commit(gpa, plans, g.primary);
        }
        const s = try e.newlineText(gpa, e.cur);
        defer gpa.free(s);
        try e.insert(gpa, s);
    }

    /// The line ending plus the indent of the line `at` sits on, up to `at`.
    fn newlineText(e: *const Editor, a: Allocator, at: usize) ![]u8 {
        const b = e.buf;
        const row = b.lineOf(at);
        const l = b.line(row);
        const ws = @min(leadingWs(l), at - b.lineStart(row));
        return std.mem.concat(a, u8, &.{ e.eol, l[0..ws] });
    }

    pub const Unit = enum { char, word, line };

    pub fn deleteBack(e: *Editor, gpa: Allocator, unit: Unit) !void {
        return e.delete(gpa, unit, false);
    }

    pub fn deleteForward(e: *Editor, gpa: Allocator, unit: Unit) !void {
        return e.delete(gpa, unit, true);
    }

    fn delete(e: *Editor, gpa: Allocator, unit: Unit, fwd: bool) !void {
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const g = try e.gather(arena.allocator());
            const plans = try arena.allocator().alloc(Plan, g.list.len);
            for (g.list, plans) |c, *p| {
                const r = e.deleteRange(c, unit, fwd);
                p.* = .{ .start = r[0], .end = r[1] };
            }
            return e.commit(gpa, plans, g.primary);
        }
        try e.cut(gpa, e.deleteRange(e.primary(), unit, fwd), unit == .char);
    }

    /// What deleting `unit` at caret `c` removes: its selection, if any.
    fn deleteRange(e: *const Editor, c: Caret, unit: Unit, fwd: bool) [2]usize {
        if (c.anchor != c.cur) return span(c);
        const row = e.buf.lineOf(c.cur);
        const edge = if (fwd) e.buf.lineEnd(row) else e.buf.lineStart(row);
        const step: Motion = if (fwd) .right else .left;
        const end = switch (unit) {
            .char => e.targetAt(c.cur, step),
            .word => e.targetAt(c.cur, if (fwd) .word_right else .word_left),
            .line => if (c.cur != edge) edge else e.targetAt(c.cur, step),
        };
        return .{ @min(c.cur, end), @max(c.cur, end) };
    }

    /// Deletes a range, publishing the caret only after the edit succeeds.
    fn cut(e: *Editor, gpa: Allocator, r: [2]usize, join: bool) !void {
        if (r[0] == r[1]) return;
        try e.authored().replace(gpa, r[0], r[1], "", e.cur, join and e.typing);
        e.select(r[0], r[0]);
        e.typing = join;
    }

    pub fn deleteSelection(e: *Editor, gpa: Allocator) !void {
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const g = try e.gather(arena.allocator());
            const plans = try arena.allocator().alloc(Plan, g.list.len);
            for (g.list, plans) |c, *p| {
                const r = span(c);
                p.* = .{ .start = r[0], .end = r[1] };
            }
            return e.commit(gpa, plans, g.primary);
        }
        try e.cut(gpa, e.sel(), false);
    }

    /// Tab: indents the selected lines, or inserts an indent at the caret.
    /// A selection of one whole line indents it, whichever way it was dragged.
    pub fn tab(e: *Editor, gpa: Allocator) !void {
        if (e.hasMulti()) return e.tabEach(gpa);
        const r = e.sel();
        const first = e.buf.lineOf(r[0]);
        const whole = r[0] != r[1] and r[0] == e.buf.lineStart(first) and r[1] == e.buf.lineEnd(first);
        if (!whole and first == e.buf.lineOf(r[1])) return e.insert(gpa, e.tabText(e.cur));
        try e.eachLine(gpa, .indent);
    }

    /// What Tab inserts at `at`: a tab, or spaces to the next tab stop.
    fn tabText(e: *const Editor, at: usize) []const u8 {
        if (e.indent.len > 0 and e.indent[0] == '\t') return "\t";
        const row = e.buf.lineOf(at);
        const tw = e.tabWidth();
        const col = colOf(e.buf.line(row), 0, 0, at - e.buf.lineStart(row), tw);
        return spaces[0 .. tw - col % tw];
    }

    fn tabEach(e: *Editor, gpa: Allocator) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const g = try e.gather(arena.allocator());
        for (g.list) |c| {
            const r = span(c);
            const first = e.buf.lineOf(r[0]);
            const whole = r[0] != r[1] and r[0] == e.buf.lineStart(first) and r[1] == e.buf.lineEnd(first);
            if (whole or first != e.buf.lineOf(r[1])) return e.lineOpEach(gpa, .indent);
        }
        const plans = try arena.allocator().alloc(Plan, g.list.len);
        for (g.list, plans) |c, *p| {
            const r = span(c);
            const s = e.tabText(c.cur);
            p.* = .{ .start = r[0], .end = r[1], .new = s, .anchor = s.len, .cur = s.len };
        }
        try e.commit(gpa, plans, g.primary);
    }

    /// The tab width, never below one column.
    pub fn tabWidth(e: *const Editor) usize {
        return @max(1, e.tab_width);
    }

    /// What one level of indent inserts: a tab, or `tab_width` spaces.
    fn indentUnit(e: *const Editor) []const u8 {
        return if (e.indent.len > 0 and e.indent[0] == '\t') "\t" else spaces[0..e.tabWidth()];
    }

    pub fn outdent(e: *Editor, gpa: Allocator) !void {
        if (e.hasMulti()) return e.lineOpEach(gpa, .outdent);
        try e.eachLine(gpa, .outdent);
    }

    pub fn toggleComment(e: *Editor, gpa: Allocator, prefix: []const u8) !void {
        if (prefix.len == 0) return;
        if (e.hasMulti()) return e.lineOpEach(gpa, .{ .comment = prefix });
        try e.eachLine(gpa, .{ .comment = prefix });
    }

    /// Sets what Tab and Return indent with, and the tab stops.
    pub fn setIndent(e: *Editor, use_tabs: bool, size: u8) void {
        const w = @max(1, size);
        e.tab_width = w;
        e.indent = if (use_tabs) "\t" else spaces[0..w];
        e.detected_indent = true;
    }

    /// Rewrites every line's leading white space as tabs, or as spaces,
    /// `size` columns per level, as one undo step, and indents with that
    /// from then on. False when no line changed.
    pub fn convertIndent(e: *Editor, gpa: Allocator, to_tabs: bool, size: u8) !bool {
        const w: usize = @max(1, size);
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var ch: std.ArrayList(Change) = .empty;
        for (0..b.lines()) |i| {
            const l = b.line(i);
            const ws = leadingWs(l);
            if (ws == 0) continue;
            const cols = colOf(l, 0, 0, ws, w);
            const n = if (to_tabs) cols / w + cols % w else cols;
            const new = try a.alloc(u8, n);
            if (to_tabs) {
                @memset(new[0 .. cols / w], '\t');
                @memset(new[cols / w ..], ' ');
            } else @memset(new, ' ');
            if (std.mem.eql(u8, new, l[0..ws])) continue;
            const ls = b.lineStart(i);
            try ch.append(a, .{ .start = ls, .end = ls + ws, .new = new });
        }
        const changed = try e.commitMapped(gpa, ch.items, true);
        e.setIndent(to_tabs, @intCast(w));
        return changed;
    }

    /// Ends every line with `\r\n`, or with `\n`, as one undo step, and
    /// uses that ending from then on. False when no line changed.
    pub fn convertEol(e: *Editor, gpa: Allocator, crlf: bool) !bool {
        const b = e.buf;
        var ch: std.ArrayList(Change) = .empty;
        defer ch.deinit(gpa);
        for (0..b.lines() -| 1) |i| {
            const le = b.lineEnd(i);
            const has_cr = b.lineStart(i + 1) - le == 2;
            if (crlf and !has_cr) try ch.append(gpa, .{ .start = le, .end = le + 1, .new = "\r\n" });
            if (!crlf and has_cr) try ch.append(gpa, .{ .start = le, .end = le + 1, .new = "" });
        }
        const changed = try e.commitMapped(gpa, ch.items, true);
        e.eol = if (crlf) "\r\n" else "\n";
        return changed;
    }

    /// Lays out the selection, or the whole file, as indented JSON in one
    /// undo step, keeping key order and how each number and string is
    /// written. Returns `.empty` when there is only whitespace, or `.bad`
    /// with the byte offset where scanning failed, changing nothing.
    pub fn formatJson(e: *Editor, gpa: Allocator) !JsonResult {
        const t = e.text();
        const r = if (e.hasSel()) e.sel() else [2]usize{ 0, t.len };
        const ws = " \t\r\n";
        const a = r[1] - std.mem.trimStart(u8, t[r[0]..r[1]], ws).len;
        const z = r[0] + std.mem.trimEnd(u8, t[r[0]..r[1]], ws).len;
        if (a >= z) return .empty;
        {
            var sc = std.json.Scanner.initCompleteInput(gpa, t[a..z]);
            defer sc.deinit();
            while (true) {
                const tok = sc.next() catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .bad = .{ .at = a + @min(sc.cursor, z - a), .end = err == error.UnexpectedEndOfInput } },
                };
                if (tok == .end_of_document) break;
            }
        }
        // Nested lines start from the indent of the line the JSON starts on.
        const ls = e.buf.lineStart(e.buf.lineOf(a));
        const base = t[ls .. ls + leadingWs(t[ls..a])];
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var depth: usize = 0;
        // Where the caret lands in the new text: the same token, or the
        // same byte inside a string, it sat on or just before.
        const cur = e.cur;
        var at: ?usize = if (cur < a) cur else null;
        var i = a;
        while (i < z) : (i += 1) {
            if (at == null and cur <= i) at = a + out.items.len;
            const c = t[i];
            switch (c) {
                ' ', '\t', '\r', '\n' => {},
                '"' => {
                    const s = i;
                    i += 1;
                    while (t[i] != '"') i += if (t[i] == '\\') 2 else 1;
                    if (at == null and cur <= i) at = a + out.items.len + cur - s;
                    try out.appendSlice(gpa, t[s .. i + 1]);
                },
                '{', '[' => {
                    var j = i + 1;
                    while (std.mem.indexOfScalar(u8, ws, t[j]) != null) j += 1;
                    if (t[j] == c + 2) {
                        try out.appendSlice(gpa, &.{ c, c + 2 });
                        i = j;
                    } else {
                        try out.append(gpa, c);
                        depth += 1;
                        try e.breakLine(gpa, &out, base, depth);
                    }
                },
                '}', ']' => {
                    depth -= 1;
                    const mark = a + out.items.len;
                    try e.breakLine(gpa, &out, base, depth);
                    if (at == mark) at = a + out.items.len;
                    try out.append(gpa, c);
                },
                ',' => {
                    try out.append(gpa, c);
                    try e.breakLine(gpa, &out, base, depth);
                },
                ':' => try out.appendSlice(gpa, ": "),
                else => try out.append(gpa, c),
            }
        }
        if (std.mem.eql(u8, out.items, t[a..z])) return .{ .ok = .{ a, z } };
        try e.authored().replace(gpa, a, z, out.items, e.cur, false);
        const caret = at orelse cur - z + a + out.items.len;
        if (e.hasSel()) e.select(a, a + out.items.len) else e.select(caret, caret);
        return .{ .ok = .{ a, a + out.items.len } };
    }

    fn breakLine(e: *const Editor, gpa: Allocator, out: *std.ArrayList(u8), base: []const u8, depth: usize) !void {
        try out.appendSlice(gpa, e.eol);
        try out.appendSlice(gpa, base);
        for (0..depth) |_| try out.appendSlice(gpa, e.indentUnit());
    }

    const LineOp = union(enum) { indent, outdent, comment: []const u8 };

    /// The first and last rows the selection touches, leaving out a last row
    /// the selection only reaches the start of.
    fn selRows(e: *const Editor) [2]usize {
        return e.rowsOf(e.primary());
    }

    fn rowsOf(e: *const Editor, c: Caret) [2]usize {
        const b = e.buf;
        const r = span(c);
        const first = b.lineOf(r[0]);
        var last = b.lineOf(r[1]);
        if (last > first and r[1] == b.lineStart(last)) last -= 1;
        return .{ first, last };
    }

    /// Every row some caret's selection touches, ascending, from `a`.
    fn caretRows(e: *const Editor, a: Allocator) ![]usize {
        var rows: std.ArrayList(usize) = .empty;
        const g = try e.gather(a);
        for (g.list) |c| {
            const r = e.rowsOf(c);
            var i = r[0];
            if (rows.items.len > 0) i = @max(i, rows.items[rows.items.len - 1] + 1);
            while (i <= r[1]) : (i += 1) try rows.append(a, i);
        }
        return rows.items;
    }

    /// Rewrites every line the selection touches as one undo step, and
    /// selects the rewritten lines. With only a caret, the caret stays on the
    /// same character instead.
    fn eachLine(e: *Editor, gpa: Allocator, op: LineOp) !void {
        const b = e.buf;
        const rows = e.selRows();
        const first = rows[0];
        const last = rows[1];
        const start = b.lineStart(first);
        const end = b.lineEnd(last);

        // Comments go in at the shallowest indent; the toggle removes them only
        // when every non-blank line has one.
        var min_ws: usize = std.math.maxInt(usize);
        var all = true;
        for (first..last + 1) |i| {
            const l = b.line(i);
            const ws = leadingWs(l);
            if (ws == l.len) continue;
            min_ws = @min(min_ws, ws);
            if (op == .comment and !std.mem.startsWith(u8, l[ws..], op.comment)) all = false;
        }
        if (min_ws == std.math.maxInt(usize)) min_ws = 0;

        // The one change on the caret's line: `del` bytes at column `at`
        // became `add` bytes.
        var at: usize = 0;
        var del: usize = 0;
        var add: usize = 0;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (first..last + 1) |i| {
            if (i > first) try appendRange(gpa, &out, b, b.lineEnd(i - 1), b.lineStart(i));
            const l = b.line(i);
            const ws = leadingWs(l);
            switch (op) {
                .indent => {
                    const unit = e.indentUnit();
                    if (l.len > 0) add = unit.len;
                    try out.appendSlice(gpa, unit[0..add]);
                    try out.appendSlice(gpa, l);
                },
                .outdent => {
                    del = outdentBytes(l, e.tabWidth());
                    try out.appendSlice(gpa, l[del..]);
                },
                .comment => |p| if (ws == l.len) {
                    try out.appendSlice(gpa, l);
                } else if (all) {
                    at = ws;
                    del = p.len;
                    if (at + del < l.len and l[at + del] == ' ') del += 1;
                    try out.appendSlice(gpa, l[0..at]);
                    try out.appendSlice(gpa, l[at + del ..]);
                } else {
                    at = min_ws;
                    add = p.len + 1;
                    try out.appendSlice(gpa, l[0..at]);
                    try out.appendSlice(gpa, p);
                    try out.append(gpa, ' ');
                    try out.appendSlice(gpa, l[at..]);
                },
            }
            if (i < last) {
                at = 0;
                del = 0;
                add = 0;
            }
        }
        if (out.items.len == end - start and b.eqlRange(start, out.items)) return;
        const had_sel = e.hasSel();
        const col = e.cur - start;
        try e.authored().replace(gpa, start, end, out.items, e.cur, false);
        if (had_sel) return e.select(start, start + out.items.len);
        const c = start + if (col < at) col else if (col < at + del) at + add else col - del + add;
        e.select(c, c);
    }

    /// The line operation over every row any caret touches, each line its
    /// own edit in one undo group, every caret moving with its text.
    fn lineOpEach(e: *Editor, gpa: Allocator, op: LineOp) !void {
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const rows = try e.caretRows(a);
        var min_ws: usize = std.math.maxInt(usize);
        var all = true;
        for (rows) |i| {
            const l = b.line(i);
            const ws = leadingWs(l);
            if (ws == l.len) continue;
            min_ws = @min(min_ws, ws);
            if (op == .comment and !std.mem.startsWith(u8, l[ws..], op.comment)) all = false;
        }
        if (min_ws == std.math.maxInt(usize)) min_ws = 0;
        var ch: std.ArrayList(Change) = .empty;
        for (rows) |i| {
            const ls = b.lineStart(i);
            const l = b.line(i);
            const ws = leadingWs(l);
            switch (op) {
                .indent => if (l.len > 0) try ch.append(a, .{ .start = ls, .end = ls, .new = e.indentUnit() }),
                .outdent => {
                    const del = outdentBytes(l, e.tabWidth());
                    if (del > 0) try ch.append(a, .{ .start = ls, .end = ls + del, .new = "" });
                },
                .comment => |p| if (ws == l.len) {
                    continue;
                } else if (all) {
                    var del = p.len;
                    if (ws + del < l.len and l[ws + del] == ' ') del += 1;
                    try ch.append(a, .{ .start = ls + ws, .end = ls + ws + del, .new = "" });
                } else {
                    const add = try std.mem.concat(a, u8, &.{ p, " " });
                    try ch.append(a, .{ .start = ls + min_ws, .end = ls + min_ws, .new = add });
                },
            }
        }
        _ = try e.commitMapped(gpa, ch.items, false);
    }

    pub fn undo(e: *Editor, gpa: Allocator) !?[2]usize {
        const step = try e.authored().undo(gpa) orelse return null;
        var lo = step.pos;
        var hi = step.pos + step.old.len;
        var before = step.before;
        if (step.group != 0) {
            while (e.buf.undoGroup() == step.group) {
                const s = (try e.authored().undo(gpa)) orelse break;
                lo = @min(lo, s.pos);
                hi = @max(hi, s.pos + s.old.len);
                before = s.before;
            }
        }
        e.select(@min(before, e.buf.len()), @min(before, e.buf.len()));
        return .{ lo, hi };
    }

    pub fn redo(e: *Editor, gpa: Allocator) !?[2]usize {
        const step = try e.authored().redo(gpa) orelse return null;
        var lo = step.pos;
        var hi = step.pos + step.new.len;
        var p = hi;
        if (step.group != 0) {
            while (e.buf.redoGroup() == step.group) {
                const s = (try e.authored().redo(gpa)) orelse break;
                if (s.pos < hi) hi = @intCast(@as(isize, @intCast(hi)) + @as(isize, @intCast(s.new.len)) - @as(isize, @intCast(s.old.len)));
                lo = @min(lo, s.pos);
                hi = @max(hi, s.pos + s.new.len);
                p = s.pos + s.new.len;
            }
        }
        e.select(p, p);
        return .{ lo, hi };
    }

    pub fn wordAt(e: *const Editor, pos: usize) ?[2]usize {
        const b = e.buf;
        const n = b.len();
        var a = pos;
        var z = pos;
        const k = if (pos < n) class(b.byteAt(pos)) else if (pos > 0) class(b.byteAt(pos - 1)) else return null;
        // A line break (`\n`, or the `\r` of CRLF) is never part of a word.
        if (k == 2) return .{ pos, pos };
        while (a > 0 and class(b.byteAt(a - 1)) == k) a -= 1;
        while (z < n and class(b.byteAt(z)) == k) z += 1;
        return .{ a, z };
    }

    /// The word of letters, digits and underscores at or just before
    /// `pos`; null when there is none.
    fn wordNear(e: *const Editor, pos: usize) ?[2]usize {
        const b = e.buf;
        const at = if (pos < b.len() and class(b.byteAt(pos)) == 0) pos else if (pos > 0 and class(b.byteAt(pos - 1)) == 0) pos - 1 else return null;
        return e.wordAt(at);
    }

    pub fn lineAt(e: *const Editor, pos: usize) [2]usize {
        const row = e.buf.lineOf(pos);
        return .{ e.buf.lineStart(row), e.buf.lineStop(row) };
    }

    pub fn selectAll(e: *Editor) void {
        e.select(0, e.buf.len());
    }

    /// Selects the next match of `q` at or after `from`, or before `from` when
    /// `back`, wrapping around. False when there is none or the pattern
    /// doesn't compile.
    pub fn find(e: *Editor, q: []const u8, from: usize, back: bool, opts: SearchOpts) bool {
        return e.findInRange(std.heap.c_allocator, q, from, back, opts, null) catch false;
    }

    /// `find` inside `range` when given, with regular expressions when
    /// `opts.regex`. Fails with `error.InvalidPattern` for a bad pattern.
    pub fn findInRange(e: *Editor, gpa: Allocator, q: []const u8, from: usize, back: bool, opts: SearchOpts, range: ?[2]usize) !bool {
        const t = e.text();
        const r = range orelse [2]usize{ 0, t.len };
        if (q.len == 0) return false;
        if (opts.regex) {
            const m = try regex.search(gpa, t, q, from, back, r[0], r[1], !opts.sensitive(q), opts.whole_word) orelse return false;
            e.select(m.start, m.end);
            return true;
        }
        const p = searchRange(t, q, from, back, opts, r[0], r[1]) orelse return false;
        e.select(p, p + q.len);
        return true;
    }

    /// The bracket next to the caret and its partner, `( )`, `[ ]` or
    /// `{ }` counting nesting, as `.{ bracket, partner }`. The bracket after
    /// the caret goes first; the one before it is the fallback. Null when
    /// neither has a partner.
    pub fn matchingBracket(e: *const Editor) ?[2]usize {
        const b = e.buf;
        if (matchingBracketAtBuf(b, e.cur)) |m| return .{ e.cur, m };
        if (e.cur > 0) if (matchingBracketAtBuf(b, e.cur - 1)) |m| return .{ e.cur - 1, m };
        return null;
    }

    /// Moves the caret to the partner of the bracket next to it. False
    /// when there is none.
    pub fn jumpMatchingBracket(e: *Editor) bool {
        const m = e.matchingBracket() orelse return false;
        e.select(m[1], m[1]);
        return true;
    }

    /// Typing with auto-closing pairs: an opener adds its closer (or wraps
    /// the selection), and a closer steps over the same closer after the caret.
    pub fn typePaired(e: *Editor, gpa: Allocator, s: []const u8) !void {
        if (s.len != 1) return e.insert(gpa, s);
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const g = try e.gather(a);
            const plans = try a.alloc(Plan, g.list.len);
            for (g.list, plans) |c, *p| p.* = try e.pairedPlan(a, c, s[0]);
            return e.commit(gpa, plans, g.primary);
        }
        const b = e.buf;
        const c = s[0];
        const next: u8 = if (e.cur < b.len()) b.byteAt(e.cur) else '\n';
        const close = closerOf(c);
        const quote = c == '"' or c == '\'' or c == '`';
        if (!e.hasSel() and (quote or close == null) and isCloser(c) and next == c) {
            return e.moveTo(e.cur + 1, false);
        }
        const pair = close orelse return e.insert(gpa, s);
        if (e.hasSel()) {
            const r = e.sel();
            const inner = try gpa.alloc(u8, r[1] - r[0] + 2);
            defer gpa.free(inner);
            inner[0] = c;
            b.copyRange(r[0], r[1], inner[1 .. inner.len - 1]);
            inner[inner.len - 1] = pair;
            try e.authored().replace(gpa, r[0], r[1], inner, e.cur, false);
            e.select(r[0] + 1, r[0] + inner.len - 1);
            return;
        }
        const prev: u8 = if (e.cur > 0) b.byteAt(e.cur - 1) else ' ';
        // A quote after a letter is an apostrophe (it's, don't).
        if (!opensPair(next) or (quote and (class(prev) == 0 or prev == c))) return e.insert(gpa, s);
        try e.insert(gpa, &.{ c, pair });
        e.select(e.cur - 1, e.cur - 1);
    }

    /// `typePaired` of `c` at one of several carets.
    fn pairedPlan(e: *const Editor, a: Allocator, k: Caret, c: u8) !Plan {
        const b = e.buf;
        const r = span(k);
        const next: u8 = if (k.cur < b.len()) b.byteAt(k.cur) else '\n';
        const close = closerOf(c);
        const quote = c == '"' or c == '\'' or c == '`';
        const typed = try a.dupe(u8, &.{c});
        const plain: Plan = .{ .start = r[0], .end = r[1], .new = typed, .anchor = 1, .cur = 1 };
        if (r[0] == r[1] and (quote or close == null) and isCloser(c) and next == c) {
            return .{ .start = k.cur, .end = k.cur, .anchor = 1, .cur = 1 };
        }
        const pair = close orelse return plain;
        if (r[0] != r[1]) {
            const inner = try a.alloc(u8, r[1] - r[0] + 2);
            inner[0] = c;
            b.copyRange(r[0], r[1], inner[1 .. inner.len - 1]);
            inner[inner.len - 1] = pair;
            return .{ .start = r[0], .end = r[1], .new = inner, .anchor = 1, .cur = inner.len - 1 };
        }
        const prev: u8 = if (k.cur > 0) b.byteAt(k.cur - 1) else ' ';
        if (!opensPair(next) or (quote and (class(prev) == 0 or prev == c))) return plain;
        return .{ .start = k.cur, .end = k.cur, .new = try a.dupe(u8, &.{ c, pair }), .anchor = 1, .cur = 1 };
    }

    /// Backspace between an empty pair deletes both halves. False when the
    /// caret isn't between one; with several carets, every one must be.
    pub fn deletePair(e: *Editor, gpa: Allocator) !bool {
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const g = try e.gather(arena.allocator());
            for (g.list) |c| if (!e.inPair(c)) return false;
            const plans = try arena.allocator().alloc(Plan, g.list.len);
            for (g.list, plans) |c, *p| p.* = .{ .start = c.cur - 1, .end = c.cur + 1 };
            try e.commit(gpa, plans, g.primary);
            return true;
        }
        if (!e.inPair(e.primary())) return false;
        try e.cut(gpa, .{ e.cur - 1, e.cur + 1 }, false);
        return true;
    }

    fn inPair(e: *const Editor, c: Caret) bool {
        const b = e.buf;
        if (c.anchor != c.cur or c.cur == 0 or c.cur >= b.len()) return false;
        return closerOf(b.byteAt(c.cur - 1)) == b.byteAt(c.cur);
    }

    /// Replaces the selection with `with` when it's a match of `q`. False
    /// for a regular expression that doesn't compile.
    pub fn replaceOne(e: *Editor, gpa: Allocator, q: []const u8, with: []const u8, opts: SearchOpts) !bool {
        return e.replaceOneWith(gpa, q, with, opts) catch |err| switch (err) {
            error.InvalidPattern => false,
            else => |x| return x,
        };
    }

    /// `replaceOne`, where with `opts.regex` the selection must be a match
    /// of the pattern and `$1`, `$2` in `with` take its groups.
    pub fn replaceOneWith(e: *Editor, gpa: Allocator, q: []const u8, with: []const u8, opts: SearchOpts) !bool {
        const s = e.sel();
        if (q.len == 0) return false;
        if (opts.regex) {
            const t = e.text();
            const ci = !opts.sensitive(q);
            const m = try regex.findNext(gpa, t, q, s[0], s[1], ci, opts.whole_word) orelse return false;
            if (m.start != s[0] or m.end != s[1]) return false;
            const repl = try regex.expandReplacement(gpa, t, q, m, with, ci);
            defer gpa.free(repl);
            try e.insertOne(gpa, repl);
            return true;
        }
        if (s[1] - s[0] != q.len or !matches(e.text(), s[0], q, opts.sensitive(q), opts.whole_word)) return false;
        try e.insertOne(gpa, with);
        return true;
    }

    /// Replaces every match of `q` as one undo step. Returns how many; 0
    /// for a regular expression that doesn't compile.
    pub fn replaceAll(e: *Editor, gpa: Allocator, q: []const u8, with: []const u8, spots: [][2]usize, opts: SearchOpts) !usize {
        return e.replaceAllInRange(gpa, q, with, spots, opts, null) catch |err| switch (err) {
            error.InvalidPattern => 0,
            else => |x| return x,
        };
    }

    /// Replaces every match of `q` inside `range`, or the whole text, as
    /// one undo step, with `$1`, `$2` filled in when `opts.regex`. `spots`
    /// gets the first replacements' byte ranges in the new text. With a
    /// range, the selection covers the range afterwards; else the caret
    /// goes to the first replacement.
    pub fn replaceAllInRange(e: *Editor, gpa: Allocator, q: []const u8, with: []const u8, spots: [][2]usize, opts: SearchOpts, range: ?[2]usize) !usize {
        const t = e.text();
        const r = range orelse [2]usize{ 0, t.len };
        if (q.len == 0 or r[1] > t.len or r[0] > r[1]) return 0;
        if (opts.regex) {
            const res = try regex.replaceAll(gpa, t, q, with, r[0], r[1], spots, !opts.sensitive(q), opts.whole_word);
            const out = res.out orelse return 0;
            defer gpa.free(out);
            // Swap in only the part that differs, so undo keeps it small.
            const old = t[r[0]..r[1]];
            const head = std.mem.indexOfDiff(u8, old, out) orelse return res.count;
            var tail: usize = 0;
            while (tail < old.len - head and tail < out.len - head and old[old.len - 1 - tail] == out[out.len - 1 - tail]) tail += 1;
            const start = r[0] + head;
            try e.authored().replace(gpa, start, r[1] - tail, out[head .. out.len - tail], e.cur, false);
            if (range != null) e.select(r[0], r[0] + out.len) else e.select(start, start);
            return res.count;
        }
        if (q.len > r[1] - r[0]) return 0;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var n: usize = 0;
        var first: ?usize = null;
        var done: usize = 0;
        var i: usize = r[0];
        const end = r[1] - q.len + 1;
        const rule = ruleOf(opts.sensitive(q), q);
        while (i < end) {
            const p = candidate(t, i, end, q, rule) orelse break;
            if (!matchAt(t, p, q, rule, opts.whole_word)) {
                i = p + 1;
                continue;
            }
            if (first == null) {
                first = p;
                done = p;
            }
            try out.appendSlice(gpa, t[done..p]);
            if (n < spots.len) {
                const start = first.? + out.items.len;
                spots[n] = .{ start, start + with.len };
            }
            try out.appendSlice(gpa, with);
            n += 1;
            i = p + q.len;
            done = i;
        }
        const start = first orelse return 0;
        const grown = out.items.len;
        const shrunk = done - start;
        try e.authored().replace(gpa, start, done, out.items, e.cur, false);
        if (range != null) e.select(r[0], r[1] - shrunk + grown) else e.select(start, start);
        return n;
    }

    /// Copies the selected lines, or the caret's line, below themselves as
    /// one undo step, and moves the caret or selection onto the copy.
    pub fn duplicateLine(e: *Editor, gpa: Allocator) !void {
        const b = e.buf;
        const rows = e.selRows();
        const start = b.lineStart(rows[0]);
        const end = b.lineEnd(rows[1]);
        const add = try gpa.alloc(u8, e.eol.len + end - start);
        defer gpa.free(add);
        @memcpy(add[0..e.eol.len], e.eol);
        b.copyRange(start, end, add[e.eol.len..]);
        const anchor = e.anchor;
        const cur = e.cur;
        try e.authored().replace(gpa, end, end, add, cur, false);
        e.select(anchor + add.len, cur + add.len);
    }

    /// Swaps the selected lines, or the caret's line, with the line above,
    /// as one undo step. The caret and selection move with the lines.
    pub fn moveLinesUp(e: *Editor, gpa: Allocator) !void {
        const rows = e.selRows();
        if (rows[0] == 0) return;
        try e.swapLines(gpa, rows[0] - 1, rows[0], rows[1], false);
    }

    /// Swaps the selected lines, or the caret's line, with the line below,
    /// as one undo step. The caret and selection move with the lines.
    pub fn moveLinesDown(e: *Editor, gpa: Allocator) !void {
        const rows = e.selRows();
        if (rows[1] + 1 >= e.buf.lines()) return;
        try e.swapLines(gpa, rows[0], rows[1], rows[1] + 1, true);
    }

    /// Swaps the block of rows `a..m` with row `z` below it (`down`), or row
    /// `a` with the block of rows `m..z` below it (up), keeping the line
    /// break between the two parts where it was.
    fn swapLines(e: *Editor, gpa: Allocator, a: usize, m: usize, z: usize, down: bool) !void {
        const b = e.buf;
        // Up: the lone line is `a`, the block `m..z`. Down: the block is
        // `a..m`, the lone line `z`.
        const top_end = if (down) b.lineEnd(m) else b.lineEnd(a);
        const bot_start = if (down) b.lineStart(z) else b.lineStart(m);
        const start = b.lineStart(a);
        const end = b.lineEnd(z);
        const top_len = top_end - start;
        const brk_len = bot_start - top_end;
        const bot_len = end - bot_start;
        const out = try gpa.alloc(u8, end - start);
        defer gpa.free(out);
        b.copyRange(bot_start, end, out[0..bot_len]);
        b.copyRange(top_end, bot_start, out[bot_len..][0..brk_len]);
        b.copyRange(start, top_end, out[bot_len + brk_len ..]);
        const anchor = e.anchor;
        const cur = e.cur;
        // The selection's lines move by the other part and the break. A
        // selection end at the start of the row after the block goes to the
        // start of the row after the block's new place.
        const by = brk_len + if (down) bot_len else top_len;
        const hi = if (down) top_end else end;
        const past = if (down) b.lineStop(z) else start + bot_len + brk_len;
        try e.authored().replace(gpa, start, end, out, cur, false);
        e.select(mapSwap(anchor, hi, by, down, past), mapSwap(cur, hi, by, down, past));
    }

    /// Joins the selected lines, or the caret's line and the next, into one
    /// as one undo step: each line break and the next line's indent become
    /// one space, or nothing next to a blank line or trailing space. The
    /// caret goes to the first join; a selection covers the joined line.
    pub fn joinLines(e: *Editor, gpa: Allocator) !void {
        const b = e.buf;
        const rows = e.selRows();
        const first = rows[0];
        const last = if (rows[1] > first) rows[1] else first + 1;
        if (last >= b.lines()) return;
        const start = b.lineEnd(first);
        const end = b.lineEnd(last);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const head = b.line(first);
        var bare = head.len == 0 or head[head.len - 1] == ' ' or head[head.len - 1] == '\t';
        for (first + 1..last + 1) |i| {
            const l = b.line(i);
            const rest = l[leadingWs(l)..];
            if (rest.len == 0) continue;
            if (!bare) try out.append(gpa, ' ');
            try out.appendSlice(gpa, rest);
            bare = rest[rest.len - 1] == ' ' or rest[rest.len - 1] == '\t';
        }
        if (out.items.len == end - start and b.eqlRange(start, out.items)) return;
        const had_sel = e.hasSel();
        const sel_start = e.sel()[0];
        try e.authored().replace(gpa, start, end, out.items, e.cur, false);
        if (had_sel) return e.select(sel_start, start + out.items.len);
        e.select(start, start);
    }

    /// Deletes the selected lines, or the caret's line, with their line
    /// break as one undo step. The caret keeps its byte column on the line
    /// that takes their place.
    pub fn deleteLine(e: *Editor, gpa: Allocator) !void {
        const b = e.buf;
        const rows = e.selRows();
        var start = b.lineStart(rows[0]);
        const end = b.lineStop(rows[1]);
        // The last line has no break of its own, so it takes the one before.
        if (rows[1] + 1 == b.lines() and rows[0] > 0) start = b.lineEnd(rows[0] - 1);
        if (start == end) return;
        const col = e.cur - b.lineStart(b.lineOf(e.cur));
        try e.authored().replace(gpa, start, end, "", e.cur, false);
        const row = b.lineOf(@min(start, b.len()));
        const ls = b.lineStart(row);
        const c = charStartBuf(b, @min(ls + col, b.lineEnd(row)));
        e.select(c, c);
    }

    /// Removes spaces and tabs at the ends of lines as one undo step, leaving
    /// every caret and selection on the same characters.
    pub fn trimTrailingWhitespace(e: *Editor, gpa: Allocator) !void {
        const b = e.buf;
        var ch: std.ArrayList(Change) = .empty;
        defer ch.deinit(gpa);
        for (0..b.lines()) |i| {
            const le = b.lineEnd(i);
            var ws = le;
            while (ws > b.lineStart(i) and (b.byteAt(ws - 1) == ' ' or b.byteAt(ws - 1) == '\t')) ws -= 1;
            if (ws < le) try ch.append(gpa, .{ .start = ws, .end = le, .new = "" });
        }
        _ = try e.commitMapped(gpa, ch.items, true);
    }

    /// Adds the file's line ending after the last line when the text doesn't
    /// end with one. Empty text stays empty.
    pub fn ensureFinalNewline(e: *Editor, gpa: Allocator) !void {
        const b = e.buf;
        const n = b.len();
        if (n == 0 or b.byteAt(n - 1) == '\n') return;
        try e.authored().replace(gpa, n, n, e.eol, e.cur, false);
        e.place(e.anchor, e.cur);
    }

    /// Swaps in a file's new text from disk as one undoable edit of just the
    /// part that changed, so the caret stays put, and marks it saved.
    pub fn reload(e: *Editor, gpa: Allocator, bytes: []const u8) !void {
        const t = e.text();
        var a: usize = 0;
        while (a < t.len and a < bytes.len and t[a] == bytes[a]) a += 1;
        a = @min(charStart(t, a), charStart(bytes, a));
        var z: usize = 0;
        while (z < t.len - a and z < bytes.len - a and t[t.len - 1 - z] == bytes[bytes.len - 1 - z]) z += 1;
        while (z > 0 and (charStart(t, t.len - z) != t.len - z or
            charStart(bytes, bytes.len - z) != bytes.len - z)) z -= 1;
        const old_len = t.len;
        const fix = struct {
            fn at(p: usize, keep: usize, tail: usize, from: usize, to: usize) usize {
                if (p <= keep) return p;
                if (p >= from - tail) return p + to - from;
                return keep;
            }
        }.at;
        const anchor = charStart(bytes, fix(e.anchor, a, z, old_len, bytes.len));
        const cur = charStart(bytes, fix(e.cur, a, z, old_len, bytes.len));
        try e.authored().replace(gpa, a, old_len - z, bytes[a .. bytes.len - z], e.cur, false);
        e.buf.markSaved();
        e.detectStyle();
        e.select(anchor, cur);
    }

    /// Adds a caret with its own selection, merged with any it overlaps.
    pub fn addCaret(e: *Editor, gpa: Allocator, anchor: usize, cur: usize) !void {
        const b = e.buf;
        const n = b.len();
        try e.extra.append(gpa, .{ .anchor = charStartBuf(b, @min(anchor, n)), .cur = charStartBuf(b, @min(cur, n)) });
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
    }

    /// Whether some caret selects exactly `lo..hi`.
    fn selects(e: *const Editor, lo: usize, hi: usize) bool {
        const s = e.sel();
        if (s[0] == lo and s[1] == hi) return true;
        for (e.extra.items) |c| {
            const r = span(c);
            if (r[0] == lo and r[1] == hi) return true;
        }
        return false;
    }

    /// With nothing selected, selects the word at every caret. Else adds a
    /// caret on the next match of the primary selection after the last one
    /// added, wrapping around. False when there is no word, or every match
    /// already has a caret.
    pub fn addNextOccurrence(e: *Editor, gpa: Allocator) !bool {
        if (!e.hasSel()) {
            var changed = false;
            if (e.wordNear(e.cur)) |w| {
                e.anchor = w[0];
                e.cur = w[1];
                changed = true;
            }
            for (e.extra.items) |*c| if (c.anchor == c.cur) if (e.wordNear(c.cur)) |w| {
                c.* = .{ .anchor = w[0], .cur = w[1] };
                changed = true;
            };
            e.typing = false;
            e.sel_stack.clearRetainingCapacity();
            e.normalize();
            return changed;
        }
        const s = e.sel();
        const t = e.text();
        const q = t[s[0]..s[1]];
        const opts: SearchOpts = .{ .case_mode = .sensitive };
        var from = e.next_from orelse s[1];
        var first: ?usize = null;
        while (searchWith(t, q, from, false, opts)) |p| {
            if (first == p) return false;
            if (first == null) first = p;
            if (!e.selects(p, p + q.len)) {
                try e.addCaret(gpa, p, p + q.len);
                e.next_from = p + q.len;
                return true;
            }
            from = p + 1;
        }
        return false;
    }

    /// Selects every match of the selection, or of the word at the caret,
    /// up to `max_carets`, and returns how many carets there are.
    pub fn selectAllOccurrences(e: *Editor, gpa: Allocator) !usize {
        if (!e.hasSel()) {
            const w = e.wordNear(e.cur) orelse return e.caretCount();
            e.select(w[0], w[1]);
        }
        const s = e.sel();
        const t = e.text();
        const q = t[s[0]..s[1]];
        const opts: SearchOpts = .{ .case_mode = .sensitive };
        e.extra.clearRetainingCapacity();
        var i: usize = 0;
        while (e.caretCount() < max_carets) {
            const p = nextMatch(t, q, i, t.len, opts) orelse break;
            if (p != s[0]) try e.extra.append(gpa, .{ .anchor = p, .cur = p + q.len });
            i = p + q.len;
        }
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
        return e.caretCount();
    }

    /// Adds a caret one line below the lowest caret (or above the highest),
    /// at its display column. False at the first or last line.
    pub fn addCaretLine(e: *Editor, gpa: Allocator, down: bool) !bool {
        const b = e.buf;
        var c = e.primary();
        for (e.extra.items) |x| {
            if ((down and x.cur > c.cur) or (!down and x.cur < c.cur)) c = x;
        }
        const row = b.lineOf(c.cur);
        if ((down and row + 1 >= b.lines()) or (!down and row == 0)) return false;
        const to = if (down) row + 1 else row - 1;
        const tw = e.tabWidth();
        const col = c.want orelse colOf(b.line(row), 0, 0, c.cur - b.lineStart(row), tw);
        const p = b.lineStart(to) + byteAtCol(b.line(to), @floatFromInt(col), tw);
        try e.extra.append(gpa, .{ .anchor = p, .cur = p, .want = col });
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        const keep = e.want;
        e.normalize();
        e.want = keep;
        return true;
    }

    /// A caret on every line from `start_line` to `end_line`, selecting
    /// display columns `start_col` to `end_col`, or as much of them as the
    /// line has. The caret on `end_line` is the primary one.
    pub fn setColumnSelection(e: *Editor, gpa: Allocator, start_line: usize, start_col: usize, end_line: usize, end_col: usize) !void {
        const b = e.buf;
        const last = b.lines() - 1;
        const top = @min(@min(start_line, end_line), last);
        const bot = @min(@max(start_line, end_line), last);
        const main = @min(end_line, last);
        try e.extra.ensureTotalCapacity(gpa, bot - top);
        e.extra.clearRetainingCapacity();
        const tw = e.tabWidth();
        for (top..bot + 1) |r| {
            const ls = b.lineStart(r);
            const l = b.line(r);
            const c: Caret = .{
                .anchor = ls + byteAtCol(l, @floatFromInt(start_col), tw),
                .cur = ls + byteAtCol(l, @floatFromInt(end_col), tw),
                .want = end_col,
            };
            if (r == main) {
                e.anchor = c.anchor;
                e.cur = c.cur;
            } else e.extra.appendAssumeCapacity(c);
        }
        e.typing = false;
        e.sel_stack.clearRetainingCapacity();
        e.next_from = null;
        e.normalize();
        e.want = end_col;
    }

    /// Return on a Markdown list item or quote: continues the list with
    /// the next marker (an unchecked box for tasks, the next number for
    /// ordered lists), or on an item with nothing after its marker,
    /// removes the marker. False when the caret's line is neither, or
    /// there is a selection or several carets, so Return does its usual.
    pub fn markdownNewline(e: *Editor, gpa: Allocator) !bool {
        if (e.hasMulti() or e.hasSel()) return false;
        const b = e.buf;
        const row = b.lineOf(e.cur);
        const ls = b.lineStart(row);
        const l = b.line(row);
        const p = listPrefix(l) orelse return false;
        const col = e.cur - ls;
        if (col < p.len or col > l.len) return false;
        if (std.mem.trim(u8, l[p.len..], " \t").len == 0) {
            try e.authored().replace(gpa, ls, ls + l.len, "", e.cur, false);
            e.select(ls, ls);
            return true;
        }
        var s: std.ArrayList(u8) = .empty;
        defer s.deinit(gpa);
        try s.appendSlice(gpa, e.eol);
        try s.appendSlice(gpa, l[0..p.quote_end]);
        if (p.bullet) |c| try s.appendSlice(gpa, &.{ c, ' ' });
        if (p.number) |n| {
            var num: [32]u8 = undefined;
            try s.appendSlice(gpa, std.fmt.bufPrint(&num, "{d}{c} ", .{ n +| 1, p.delim }) catch unreachable);
        }
        if (p.task != null) try s.appendSlice(gpa, "[ ] ");
        try e.insertOne(gpa, s.items);
        return true;
    }

    /// Checks or unchecks the task box on every line a caret touches as
    /// one undo step; when none of them has a box, gives each list item an
    /// unchecked one. False when nothing changed.
    pub fn toggleMarkdownTask(e: *Editor, gpa: Allocator) !bool {
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const rows = try e.caretRows(a);
        var boxes = false;
        for (rows) |i| if (listPrefix(b.line(i))) |p| {
            if (p.task != null) boxes = true;
        };
        var ch: std.ArrayList(Change) = .empty;
        for (rows) |i| {
            const l = b.line(i);
            const p = listPrefix(l) orelse continue;
            const ls = b.lineStart(i);
            if (boxes) {
                const k = p.task orelse continue;
                try ch.append(a, .{ .start = ls + k, .end = ls + k + 1, .new = if (l[k] == ' ') "x" else " " });
            } else if (p.bullet != null or p.number != null) {
                try ch.append(a, .{ .start = ls + p.marker_end, .end = ls + p.marker_end, .new = "[ ] " });
            }
        }
        return e.commitMapped(gpa, ch.items, false);
    }

    /// Puts `open` and `close` around every selection, or the word at each
    /// caret, as one undo step; takes them off where they are already
    /// there, just around or just inside the selection.
    pub fn wrapSelection(e: *Editor, gpa: Allocator, open: []const u8, close: []const u8) !bool {
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const g = try e.gather(a);
        const plans = try a.alloc(Plan, g.list.len);
        // Carets in one word wrap it once.
        var prev_end: usize = 0;
        for (g.list, plans) |c, *p| {
            var r = span(c);
            if (r[0] == r[1]) if (e.wordNear(c.cur)) |w| {
                r = w;
            };
            if (r[0] < prev_end) {
                p.* = .{ .start = prev_end, .end = prev_end };
                continue;
            }
            const n = r[1] - r[0];
            if (r[0] >= open.len and b.eqlRange(r[0] - open.len, open) and b.eqlRange(r[1], close)) {
                p.* = .{ .start = r[0] - open.len, .end = r[1] + close.len, .new = try b.dupeRange(a, r[0], r[1]), .cur = n };
            } else if (n > 0 and n >= open.len + close.len and b.eqlRange(r[0], open) and b.eqlRange(r[1] - close.len, close)) {
                p.* = .{ .start = r[0], .end = r[1], .new = try b.dupeRange(a, r[0] + open.len, r[1] - close.len), .cur = n - open.len - close.len };
            } else {
                const new = try a.alloc(u8, open.len + n + close.len);
                @memcpy(new[0..open.len], open);
                b.copyRange(r[0], r[1], new[open.len..][0..n]);
                @memcpy(new[open.len + n ..], close);
                p.* = .{ .start = r[0], .end = r[1], .new = new, .anchor = open.len, .cur = open.len + n };
            }
            prev_end = p.end;
        }
        try e.commit(gpa, plans, g.primary);
        return true;
    }

    /// Pasting a URL over a selection makes a Markdown link of it. False,
    /// changing nothing, unless there is one selection and `clip` is one
    /// http or https URL.
    pub fn pasteMarkdownLink(e: *Editor, gpa: Allocator, clip: []const u8) !bool {
        if (e.hasMulti() or !e.hasSel()) return false;
        const scheme = if (std.mem.startsWith(u8, clip, "https://")) "https://" else if (std.mem.startsWith(u8, clip, "http://")) "http://" else return false;
        if (clip.len == scheme.len) return false;
        for (clip) |c| if (std.ascii.isWhitespace(c)) return false;
        const b = e.buf;
        const r = e.sel();
        const n = r[1] - r[0];
        const out = try gpa.alloc(u8, n + clip.len + 4);
        defer gpa.free(out);
        out[0] = '[';
        b.copyRange(r[0], r[1], out[1..][0..n]);
        @memcpy(out[1 + n ..][0..2], "](");
        @memcpy(out[3 + n ..][0..clip.len], clip);
        out[out.len - 1] = ')';
        try e.authored().replace(gpa, r[0], r[1], out, e.cur, false);
        e.select(r[0] + out.len, r[0] + out.len);
        return true;
    }

    /// Grows the selection to the smallest range around it: the word at
    /// the caret, inside and then around quotes or brackets, the line
    /// without and then with its break, outer brackets, then everything.
    /// False when it already covers everything.
    pub fn expandSelection(e: *Editor, gpa: Allocator) !bool {
        const b = e.buf;
        const s = e.sel();
        var best: ?[2]usize = null;
        if (s[0] == s[1]) if (e.wordNear(s[0])) |w| consider(&best, s, w);
        const row_a = b.lineOf(s[0]);
        const row_z = b.lineOf(s[1]);
        if (row_a == row_z) {
            // Quotes pair up along one line, skipping escaped ones.
            const ls = b.lineStart(row_a);
            const l = b.line(row_a);
            var open: ?usize = null;
            var i: usize = 0;
            while (i < l.len) : (i += 1) {
                const c = l[i];
                if (open) |o| {
                    if (c == '\\') {
                        i += 1;
                    } else if (c == l[o]) {
                        consider(&best, s, .{ ls + o + 1, ls + i });
                        consider(&best, s, .{ ls + o, ls + i + 1 });
                        open = null;
                    }
                } else if (c == '"' or c == '\'' or c == '`') open = i;
            }
        }
        enclosingBrackets(b, s, &best);
        consider(&best, s, .{ b.lineStart(row_a), b.lineEnd(row_z) });
        consider(&best, s, .{ b.lineStart(row_a), b.lineStop(row_z) });
        consider(&best, s, .{ 0, b.len() });
        const r = best orelse return false;
        try e.sel_stack.append(gpa, .{ e.anchor, e.cur });
        e.extra.clearRetainingCapacity();
        e.anchor = r[0];
        e.cur = r[1];
        e.want = null;
        e.typing = false;
        e.next_from = null;
        return true;
    }

    /// Goes back to the selection the last `expandSelection` grew from.
    pub fn shrinkSelection(e: *Editor) bool {
        const r = e.sel_stack.pop() orelse return false;
        e.extra.clearRetainingCapacity();
        e.anchor = r[0];
        e.cur = r[1];
        e.want = null;
        e.typing = false;
        e.next_from = null;
        return true;
    }

    /// The text Copy takes: each caret's selection, or its line when it
    /// selects nothing, joined by line endings; or with one caret and no
    /// selection, its whole line with the line ending.
    pub fn copyText(e: *Editor, gpa: Allocator) !Clip {
        const b = e.buf;
        if (e.hasMulti()) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const g = try e.gather(arena.allocator());
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(gpa);
            for (g.list, 0..) |c, i| {
                if (i > 0) try out.appendSlice(gpa, e.eol);
                var r = span(c);
                if (r[0] == r[1]) {
                    const row = b.lineOf(c.cur);
                    r = .{ b.lineStart(row), b.lineEnd(row) };
                }
                try appendRange(gpa, &out, b, r[0], r[1]);
            }
            return .{ .text = try out.toOwnedSlice(gpa), .whole_line = false };
        }
        if (e.hasSel()) {
            const r = e.sel();
            return .{ .text = try b.dupeRange(gpa, r[0], r[1]), .whole_line = false };
        }
        const row = b.lineOf(e.cur);
        const ls = b.lineStart(row);
        const stop = b.lineStop(row);
        const add = if (stop > b.lineEnd(row)) 0 else e.eol.len;
        const out = try gpa.alloc(u8, stop - ls + add);
        b.copyRange(ls, stop, out[0 .. stop - ls]);
        @memcpy(out[stop - ls ..], e.eol[0..add]);
        return .{ .text = out, .whole_line = true };
    }

    /// Copies as `copyText` does, then deletes what it copied: the
    /// selections, or the lines of carets that select nothing.
    pub fn cutSelectionOrLine(e: *Editor, gpa: Allocator) !Clip {
        const c = try e.copyText(gpa);
        errdefer gpa.free(c.text);
        if (e.hasMulti()) {
            const b = e.buf;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const g = try e.gather(arena.allocator());
            const plans = try arena.allocator().alloc(Plan, g.list.len);
            for (g.list, plans) |k, *p| {
                var r = span(k);
                if (r[0] == r[1]) {
                    const row = b.lineOf(k.cur);
                    r = .{ b.lineStart(row), b.lineStop(row) };
                    if (row + 1 == b.lines() and row > 0) r[0] = b.lineEnd(row - 1);
                }
                p.* = .{ .start = r[0], .end = r[1] };
            }
            try e.commit(gpa, plans, g.primary);
        } else if (e.hasSel()) {
            try e.deleteSelection(gpa);
        } else try e.deleteLine(gpa);
        return c;
    }

    /// Pastes whole lines above the line of each caret, which stays on
    /// its own line.
    pub fn pasteWholeLineAbove(e: *Editor, gpa: Allocator, s: []const u8) !void {
        if (s.len == 0) return;
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var lines: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, if (std.mem.endsWith(u8, s, "\n")) s[0 .. s.len - 1] else s, '\n');
        while (it.next()) |raw| {
            try lines.appendSlice(a, if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw);
            try lines.appendSlice(a, e.eol);
        }
        const g = try e.gather(a);
        var ch: std.ArrayList(Change) = .empty;
        var last: ?usize = null;
        for (g.list) |c| {
            // A selection over several lines pastes above its first one.
            const row = e.rowsOf(c)[0];
            if (last == row) continue;
            last = row;
            const ls = b.lineStart(row);
            try ch.append(a, .{ .start = ls, .end = ls, .new = lines.items });
        }
        _ = try e.commitMapped(gpa, ch.items, false);
    }

    /// The lines a transform covers: the selected ones, or every line but
    /// an empty one after a final line break.
    fn blockRows(e: *const Editor) [2]usize {
        if (e.hasSel()) return e.selRows();
        const b = e.buf;
        var last = b.lines() - 1;
        if (last > 0 and b.lineStart(last) == b.len()) last -= 1;
        return .{ 0, last };
    }

    /// Writes `lines` over rows `rows` as one undo step, keeping each line
    /// break where it was, and selects them when they were selected.
    fn putLines(e: *Editor, gpa: Allocator, rows: [2]usize, lines: []const []const u8) !bool {
        const b = e.buf;
        const start = b.lineStart(rows[0]);
        const end = b.lineEnd(rows[1]);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (lines, 0..) |l, k| {
            if (k > 0) try appendRange(gpa, &out, b, b.lineEnd(rows[0] + k - 1), b.lineStart(rows[0] + k));
            try out.appendSlice(gpa, l);
        }
        if (out.items.len == end - start and b.eqlRange(start, out.items)) return false;
        const had_sel = e.hasSel();
        const cur = e.cur;
        try e.authored().replace(gpa, start, end, out.items, e.cur, false);
        if (had_sel) {
            e.select(start, start + out.items.len);
        } else {
            const c = @min(cur, b.len());
            e.select(c, c);
        }
        return true;
    }

    /// Sorts the selected lines, or every line, as one undo step. False
    /// when they were already in order.
    pub fn sortLines(e: *Editor, gpa: Allocator, mode: SortMode) !bool {
        const b = e.buf;
        const rows = e.blockRows();
        const lines = try gpa.alloc([]const u8, rows[1] - rows[0] + 1);
        defer gpa.free(lines);
        for (lines, rows[0]..) |*l, i| l.* = b.line(i);
        // `line` copies a line the gap splits, so take a stable copy of it.
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (lines) |*l| l.* = try arena.allocator().dupe(u8, l.*);
        std.mem.sort([]const u8, lines, mode, lineLess);
        return e.putLines(gpa, rows, lines);
    }

    /// Removes repeated lines among the selected lines, or every line,
    /// keeping each first one, as one undo step. Returns how many went.
    pub fn dedupeLines(e: *Editor, gpa: Allocator) !usize {
        const b = e.buf;
        const rows = e.blockRows();
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var kept: std.ArrayList([]const u8) = .empty;
        for (rows[0]..rows[1] + 1) |i| {
            const l = try a.dupe(u8, b.line(i));
            const got = try seen.getOrPut(a, l);
            if (!got.found_existing) try kept.append(a, l);
        }
        const removed = rows[1] - rows[0] + 1 - kept.items.len;
        if (removed == 0) return 0;
        // The dropped lines' breaks go with them: rewrite through the block's end.
        const start = b.lineStart(rows[0]);
        const end = b.lineEnd(rows[1]);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (kept.items, 0..) |l, k| {
            if (k > 0) try appendRange(gpa, &out, b, b.lineEnd(rows[0] + k - 1), b.lineStart(rows[0] + k));
            try out.appendSlice(gpa, l);
        }
        const had_sel = e.hasSel();
        const cur = e.cur;
        try e.authored().replace(gpa, start, end, out.items, e.cur, false);
        if (had_sel) {
            e.select(start, start + out.items.len);
        } else {
            const c = @min(cur, b.len());
            e.select(c, c);
        }
        return removed;
    }

    /// Upper, lower or title cases every selection, or the word at each
    /// caret, as one undo step. Cases keep their byte lengths, so every
    /// caret stays where it was. False when nothing changed.
    pub fn transformCase(e: *Editor, gpa: Allocator, mode: CaseMode) !bool {
        const b = e.buf;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const g = try e.gather(a);
        var ch: std.ArrayList(Change) = .empty;
        var prev_end: usize = 0;
        for (g.list) |c| {
            var r = span(c);
            if (r[0] == r[1]) r = e.wordNear(c.cur) orelse continue;
            r[0] = @max(r[0], prev_end);
            if (r[0] >= r[1]) continue;
            prev_end = r[1];
            const old = try b.dupeRange(a, r[0], r[1]);
            const new = try caseMapped(a, old, mode);
            std.debug.assert(new.len == old.len);
            if (!std.mem.eql(u8, old, new)) try ch.append(a, .{ .start = r[0], .end = r[1], .new = new });
        }
        return e.commitMapped(gpa, ch.items, false);
    }
};

/// Where `p` goes when `ch`, in document order, are applied: past an
/// insertion at it, as far into a replacement as it was into the old
/// text, and staying at the start of one it was at.
fn mapPos(ch: []const Change, p: usize) usize {
    var shift: isize = 0;
    for (ch) |c| {
        if (p < c.start or (p == c.start and c.start < c.end)) break;
        if (p < c.end) return @intCast(@as(isize, @intCast(c.start + @min(p - c.start, c.new.len))) + shift);
        shift += @as(isize, @intCast(c.new.len)) - @as(isize, @intCast(c.end - c.start));
    }
    return @intCast(@as(isize, @intCast(p)) + shift);
}

fn appendRange(gpa: Allocator, out: *std.ArrayList(u8), b: *const Buffer, start: usize, end: usize) !void {
    const parts = b.rangeSlices(start, end);
    try out.appendSlice(gpa, parts[0]);
    try out.appendSlice(gpa, parts[1]);
}

/// Bytes of indent Shift-Tab removes from `l`: one tab, or up to `tw` spaces.
fn outdentBytes(l: []const u8, tw: usize) usize {
    if (l.len > 0 and l[0] == '\t') return 1;
    var del: usize = 0;
    while (del < l.len and del < tw and l[del] == ' ') del += 1;
    return del;
}

/// Whether an opener typed before byte `next` gets its closer too.
fn opensPair(next: u8) bool {
    return next == ' ' or next == '\t' or next == '\n' or next == '\r' or isCloser(next) or next == ',' or next == ';';
}

/// Keeps the tightest range around the selection `s` that is larger than it.
fn consider(best: *?[2]usize, s: [2]usize, r: [2]usize) void {
    if (r[0] > s[0] or r[1] < s[1] or r[1] - r[0] <= s[1] - s[0]) return;
    if (best.*) |cur| if (cur[1] - cur[0] <= r[1] - r[0]) return;
    best.* = r;
}

/// Offers the inside and outside of the nearest bracket pair around `s`.
fn enclosingBrackets(b: *const Buffer, s: [2]usize, best: *?[2]usize) void {
    var depth: [3]usize = @splat(0);
    var i = s[0];
    var n: usize = 0;
    while (i > 0 and n < bracket_scan_cap) : (n += 1) {
        i -= 1;
        const c = b.byteAt(i);
        const k: usize = switch (c) {
            '(', ')' => 0,
            '[', ']' => 1,
            '{', '}' => 2,
            else => continue,
        };
        if (c == ')' or c == ']' or c == '}') {
            depth[k] += 1;
            continue;
        }
        if (depth[k] > 0) {
            depth[k] -= 1;
            continue;
        }
        const z = matchingBracketAtBuf(b, i) orelse continue;
        if (z + 1 < s[1]) continue;
        consider(best, s, .{ i + 1, z });
        consider(best, s, .{ i, z + 1 });
        return;
    }
}

/// A Markdown list or quote line's prefix: `len` bytes of indent, quote
/// markers and list marker (with its task box), `quote_end` where the
/// indent and quote markers end, `marker_end` where the list marker ends,
/// and `task` the offset of the character inside the box.
const ListPrefix = struct {
    len: usize,
    quote_end: usize,
    marker_end: usize,
    bullet: ?u8 = null,
    number: ?u64 = null,
    delim: u8 = '.',
    task: ?usize = null,
};

fn listPrefix(l: []const u8) ?ListPrefix {
    var i = leadingWs(l);
    var quoted = false;
    while (i < l.len and l[i] == '>') {
        quoted = true;
        i += 1;
        if (i < l.len and l[i] == ' ') i += 1;
    }
    var p: ListPrefix = .{ .len = i, .quote_end = i, .marker_end = i };
    if (i + 1 < l.len and (l[i] == '-' or l[i] == '*' or l[i] == '+') and l[i + 1] == ' ') {
        p.bullet = l[i];
        i += 2;
    } else {
        var j = i;
        while (j < l.len and j - i < 9 and std.ascii.isDigit(l[j])) j += 1;
        if (j > i and j + 1 < l.len and (l[j] == '.' or l[j] == ')') and l[j + 1] == ' ') {
            p.number = std.fmt.parseInt(u64, l[i..j], 10) catch unreachable;
            p.delim = l[j];
            i = j + 2;
        }
    }
    if (p.bullet == null and p.number == null) return if (quoted) p else null;
    p.marker_end = i;
    if (i + 2 < l.len and l[i] == '[' and (l[i + 1] == ' ' or l[i + 1] == 'x' or l[i + 1] == 'X') and l[i + 2] == ']' and (i + 3 == l.len or l[i + 3] == ' ')) {
        p.task = i + 1;
        i += 3;
        if (i < l.len) i += 1;
    }
    p.len = i;
    return p;
}

fn lineLess(mode: SortMode, a: []const u8, b: []const u8) bool {
    return switch (mode) {
        .asc => std.mem.lessThan(u8, a, b),
        .desc => std.mem.lessThan(u8, b, a),
        .asc_ci => std.ascii.lessThanIgnoreCase(a, b),
        .numeric => numOrder(a, b) == .lt,
    };
}

/// The number a line starts with, after any indent, as written: its sign,
/// its integer digits without leading zeros, and its fraction digits
/// without trailing ones.
const Num = struct { neg: bool, int: []const u8, frac: []const u8 };

fn numKey(l: []const u8) ?Num {
    var i = leadingWs(l);
    var neg = false;
    if (i < l.len and (l[i] == '-' or l[i] == '+')) {
        neg = l[i] == '-';
        i += 1;
    }
    const s = i;
    while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
    if (i == s) return null;
    const int = std.mem.trimStart(u8, l[s..i], "0");
    var frac: []const u8 = "";
    if (i + 1 < l.len and l[i] == '.' and std.ascii.isDigit(l[i + 1])) {
        const f = i + 1;
        i = f;
        while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
        frac = std.mem.trimEnd(u8, l[f..i], "0");
    }
    return .{ .neg = neg and (int.len > 0 or frac.len > 0), .int = int, .frac = frac };
}

/// Orders lines by the number they start with; lines without one go last.
fn numOrder(a: []const u8, b: []const u8) std.math.Order {
    const x = numKey(a) orelse return if (numKey(b) == null) .eq else .gt;
    const y = numKey(b) orelse return .lt;
    if (x.neg != y.neg) return if (x.neg) .lt else .gt;
    var o = std.math.order(x.int.len, y.int.len);
    if (o == .eq) o = std.mem.order(u8, x.int, y.int);
    if (o == .eq) o = std.mem.order(u8, x.frac, y.frac);
    return if (x.neg) o.invert() else o;
}

/// `s` in upper, lower or title case, from `a`. Letters of the Latin,
/// Greek and Cyrillic alphabets change; everything else stays as written.
fn caseMapped(a: Allocator, s: []const u8, mode: CaseMode) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, s.len);
    var word = false;
    var i: usize = 0;
    while (i < s.len) {
        const d = decode(s, i);
        const valid = !(d.cp == 0xFFFD and d.len == 1);
        const upper = switch (mode) {
            .upper => true,
            .lower => false,
            .title => !word,
        };
        if (!valid) {
            try out.append(a, s[i]);
        } else {
            const cp = if (upper) upperOf(d.cp) else lowerOf(d.cp);
            var enc: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &enc) catch unreachable;
            try out.appendSlice(a, enc[0..n]);
        }
        word = class(s[i]) == 0;
        i += d.len;
    }
    return out.items;
}

fn upperOf(cp: u21) u21 {
    return switch (cp) {
        'a'...'z' => cp - 32,
        0xE0...0xFE => if (cp == 0xF7) cp else cp - 32,
        0xFF => 0x178,
        0x100...0x137, 0x14A...0x177 => cp & ~@as(u21, 1),
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 0) cp - 1 else cp,
        0x3B1...0x3C9 => if (cp == 0x3C2) 0x3A3 else cp - 32,
        0x430...0x44F => cp - 32,
        0x450...0x45F => cp - 80,
        else => cp,
    };
}

fn lowerOf(cp: u21) u21 {
    return switch (cp) {
        'A'...'Z' => cp + 32,
        0xC0...0xDE => if (cp == 0xD7) cp else cp + 32,
        0x178 => 0xFF,
        0x100...0x137, 0x14A...0x177 => cp | 1,
        0x139...0x148, 0x179...0x17E => if (cp % 2 == 1) cp + 1 else cp,
        0x391...0x3A9 => if (cp == 0x3A2) cp else cp + 32,
        0x410...0x42F => cp + 32,
        0x400...0x40F => cp + 80,
        else => cp,
    };
}

/// How a search matches: its case rule, whether a match must be a whole
/// word, and whether the query is a regular expression.
pub const SearchOpts = struct {
    pub const CaseMode = enum { smart, sensitive, insensitive };

    /// `smart` ignores case unless the query has an uppercase letter.
    case_mode: SearchOpts.CaseMode = .smart,
    /// A match that starts or ends with a word character must not continue
    /// a word on that side.
    whole_word: bool = false,
    /// The query is an ICU regular expression, and replacements fill in
    /// `$1`, `$2` from its groups.
    regex: bool = false,

    pub fn sensitive(o: SearchOpts, q: []const u8) bool {
        return switch (o.case_mode) {
            .smart => if (o.regex) patternHasUpper(q) else regex.hasUnicodeUpper(q),
            .sensitive => true,
            .insensitive => false,
        };
    }
};

/// Whether a pattern has an uppercase letter outside escapes like `\S`.
fn patternHasUpper(q: []const u8) bool {
    var i: usize = 0;
    var wide = false;
    while (i < q.len) : (i += 1) {
        if (q[i] == '\\') {
            i += 1;
        } else if (std.ascii.isUpper(q[i])) {
            return true;
        } else if (q[i] >= 0x80) wide = true;
    }
    return wide and regex.hasUnicodeUpper(q);
}

/// How a literal query compares: byte for byte, folding ASCII case, or
/// folding case in every script when the query has non-ASCII bytes.
const Rule = enum { exact, ascii, unicode };

fn ruleOf(sensitive: bool, q: []const u8) Rule {
    if (sensitive) return .exact;
    for (q) |c| if (c >= 0x80) return .unicode;
    return .ascii;
}

/// Whether `q` matches `t` at `i`, and with `whole`, also sits on word
/// boundaries on each side that starts or ends with a word character.
pub fn matches(t: []const u8, i: usize, q: []const u8, sensitive: bool, whole: bool) bool {
    return matchAt(t, i, q, ruleOf(sensitive, q), whole);
}

fn matchAt(t: []const u8, i: usize, q: []const u8, rule: Rule, whole: bool) bool {
    if (i > t.len or q.len > t.len - i) return false;
    const sub = t[i .. i + q.len];
    const same = switch (rule) {
        .exact => std.mem.eql(u8, sub, q),
        .ascii => std.ascii.eqlIgnoreCase(sub, q),
        // Foundation folds only valid text; anything else compares as bytes.
        .unicode => std.ascii.eqlIgnoreCase(sub, q) or (std.unicode.utf8ValidateSlice(sub) and
            std.unicode.utf8ValidateSlice(q) and regex.eqlIgnoreCaseUnicode(sub, q)),
    };
    if (!same) return false;
    if (charStart(t, i) != i or charStart(t, i + q.len) != i + q.len) return false;
    if (!whole or q.len == 0) return true;
    const z = i + q.len;
    if (class(q[0]) == 0 and i > 0 and class(t[i - 1]) == 0) return false;
    if (class(q[q.len - 1]) == 0 and z < t.len and class(t[z]) == 0) return false;
    return true;
}

/// First index at or after `from` holding byte `a` or `b`, 32 bytes at a time.
fn findEither(t: []const u8, from: usize, a: u8, b: u8) ?usize {
    const V = @Vector(32, u8);
    var i = from;
    while (i + 32 <= t.len) : (i += 32) {
        const v: V = t[i..][0..32].*;
        const hit = (v == @as(V, @splat(a))) | (v == @as(V, @splat(b)));
        if (std.simd.firstTrue(hit)) |k| return i + k;
    }
    while (i < t.len) : (i += 1) if (t[i] == a or t[i] == b) return i;
    return null;
}

/// Last index in `[lo, hi)` holding byte `a` or `b`, 32 bytes at a time.
fn findEitherBack(t: []const u8, lo: usize, hi: usize, a: u8, b: u8) ?usize {
    const V = @Vector(32, u8);
    var i = hi;
    while (i - lo >= 32) {
        i -= 32;
        const v: V = t[i..][0..32].*;
        const hit = (v == @as(V, @splat(a))) | (v == @as(V, @splat(b)));
        if (std.simd.lastTrue(hit)) |k| return i + k;
    }
    while (i > lo) {
        i -= 1;
        if (t[i] == a or t[i] == b) return i;
    }
    return null;
}

/// Whether a folded match of a query starting with non-ASCII byte `q0`
/// could start at byte `c`: the same byte, or a lead byte of the same length.
fn foldStart(c: u8, q0: u8) bool {
    if (c == q0) return true;
    if (c < 0xC0) return false;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return false;
    const m = std.unicode.utf8ByteSequenceLength(q0) catch return false;
    return n == m;
}

/// Next spot at or after `i`, before `stop`, where `q` could start.
fn candidate(t: []const u8, i: usize, stop: usize, q: []const u8, rule: Rule) ?usize {
    switch (rule) {
        .exact => {
            if (q.len <= 4) return std.mem.indexOfScalarPos(u8, t[0..stop], i, q[0]);
            return std.mem.indexOfPos(u8, t[0 .. stop + q.len - 1], i, q);
        },
        .ascii => return findEither(t[0..stop], i, std.ascii.toLower(q[0]), std.ascii.toUpper(q[0])),
        .unicode => {
            if (q[0] < 0x80) return findEither(t[0..stop], i, std.ascii.toLower(q[0]), std.ascii.toUpper(q[0]));
            var j = i;
            while (j < stop) : (j += 1) if (foldStart(t[j], q[0])) return j;
            return null;
        },
    }
}

/// Last spot in `[lo, hi)` where `q` could start.
fn candidateBack(t: []const u8, lo: usize, hi: usize, q: []const u8, rule: Rule) ?usize {
    switch (rule) {
        .exact => {
            if (q.len <= 4) return findEitherBack(t, lo, hi, q[0], q[0]);
            const k = std.mem.lastIndexOf(u8, t[lo .. hi + q.len - 1], q) orelse return null;
            return lo + k;
        },
        .ascii => return findEitherBack(t, lo, hi, std.ascii.toLower(q[0]), std.ascii.toUpper(q[0])),
        .unicode => {
            if (q[0] < 0x80) return findEitherBack(t, lo, hi, std.ascii.toLower(q[0]), std.ascii.toUpper(q[0]));
            var j = hi;
            while (j > lo) {
                j -= 1;
                if (foldStart(t[j], q[0])) return j;
            }
            return null;
        },
    }
}

/// First match of `q` at or after `from`, before `stop`, without wrapping.
pub fn nextMatch(t: []const u8, q: []const u8, from: usize, stop: usize, opts: SearchOpts) ?usize {
    if (q.len == 0 or q.len > t.len) return null;
    const end = @min(stop, t.len - q.len + 1);
    const rule = ruleOf(opts.sensitive(q), q);
    var i = from;
    while (i < end) {
        const p = candidate(t, i, end, q, rule) orelse return null;
        if (matchAt(t, p, q, rule, opts.whole_word)) return p;
        i = p + 1;
    }
    return null;
}

/// `nextMatch` that also takes regular expressions, whose matches end by
/// `stop`. Fails with `error.InvalidPattern` for a bad pattern.
pub fn nextMatchWith(gpa: Allocator, t: []const u8, q: []const u8, from: usize, stop: usize, opts: SearchOpts) !?Match {
    if (opts.regex) return regex.findNext(gpa, t, q, from, @min(stop, t.len), !opts.sensitive(q), opts.whole_word);
    const p = nextMatch(t, q, from, stop, opts) orelse return null;
    return .{ .start = p, .end = p + q.len };
}

/// The match of `q` at or after `from`, or the last one before `from` when
/// `back`, wrapping around.
pub fn searchWith(t: []const u8, q: []const u8, from: usize, back: bool, opts: SearchOpts) ?usize {
    return searchRange(t, q, from, back, opts, 0, t.len);
}

/// `searchWith` for matches inside `lo..hi`, wrapping around inside it.
fn searchRange(t: []const u8, q: []const u8, from: usize, back: bool, opts: SearchOpts, lo: usize, hi: usize) ?usize {
    if (q.len == 0 or hi > t.len or lo > hi or q.len > hi - lo) return null;
    const end = hi - q.len + 1;
    const start = std.math.clamp(from, lo, end);
    const rule = ruleOf(opts.sensitive(q), q);
    for (0..2) |pass| {
        if (!back) {
            var i: usize = if (pass == 0) start else lo;
            const stop = if (pass == 0) end else start;
            while (i < stop) {
                const p = candidate(t, i, stop, q, rule) orelse break;
                if (matchAt(t, p, q, rule, opts.whole_word)) return p;
                i = p + 1;
            }
        } else {
            const l: usize = if (pass == 0) lo else start;
            var h: usize = if (pass == 0) start else end;
            while (h > l) {
                const p = candidateBack(t, l, h, q, rule) orelse break;
                if (matchAt(t, p, q, rule, opts.whole_word)) return p;
                h = p;
            }
        }
    }
    return null;
}

/// Counting stops at this many matches, so a one-letter query in a huge
/// file returns within a frame.
pub const count_cap = 10_000;

/// Non-overlapping matches ending at or before `before`, and in all the
/// text, both counted up to `count_cap`.
pub fn countMatches(t: []const u8, q: []const u8, before: usize, opts: SearchOpts) [2]usize {
    return countRange(t, q, before, opts, 0, t.len);
}

fn countRange(t: []const u8, q: []const u8, before: usize, opts: SearchOpts, lo: usize, hi: usize) [2]usize {
    var n = [2]usize{ 0, 0 };
    if (q.len == 0 or hi > t.len or lo > hi or q.len > hi - lo) return n;
    const rule = ruleOf(opts.sensitive(q), q);
    const end = hi - q.len + 1;
    var i: usize = lo;
    while (i < end and n[1] < count_cap) {
        const p = candidate(t, i, end, q, rule) orelse break;
        if (matchAt(t, p, q, rule, opts.whole_word)) {
            n[0] += @intFromBool(p + q.len <= before);
            n[1] += 1;
            i = p + q.len;
        } else i = p + 1;
    }
    return n;
}

/// `countMatches` inside `range` when given, with regular expressions
/// when `opts.regex`. Fails with `error.InvalidPattern` for a bad pattern.
pub fn countMatchesInRange(gpa: Allocator, t: []const u8, q: []const u8, before: usize, opts: SearchOpts, range: ?[2]usize) ![2]usize {
    const r = range orelse [2]usize{ 0, t.len };
    if (opts.regex) {
        if (q.len == 0) return .{ 0, 0 };
        return regex.countMatches(gpa, t, q, before, r[0], r[1], count_cap, !opts.sensitive(q), opts.whole_word);
    }
    return countRange(t, q, before, opts, r[0], r[1]);
}

fn leadingWs(l: []const u8) usize {
    var i: usize = 0;
    while (i < l.len and (l[i] == ' ' or l[i] == '\t')) i += 1;
    return i;
}

fn class(c: u8) u8 {
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) return 0;
    if (c == ' ' or c == '\t') return 1;
    if (c == '\n' or c == '\r') return 2;
    return 3;
}

fn closerOf(c: u8) ?u8 {
    return switch (c) {
        '(' => ')',
        '[' => ']',
        '{' => '}',
        '"', '\'', '`' => c,
        else => null,
    };
}

fn isCloser(c: u8) bool {
    return c == ')' or c == ']' or c == '}' or c == '"' or c == '\'' or c == '`';
}

fn wordLeftIn(t: anytype, from: usize) usize {
    var i = from;
    while (i > 0 and class(t.byteAt(i - 1)) == 1) i -= 1;
    if (i > 0 and t.byteAt(i - 1) == '\n') return if (i > 1 and t.byteAt(i - 2) == '\r') i - 2 else i - 1;
    if (i == 0) return 0;
    const k = class(t.byteAt(i - 1));
    while (i > 0 and class(t.byteAt(i - 1)) == k) i -= 1;
    return i;
}

fn wordRightIn(t: anytype, from: usize) usize {
    const n = t.len();
    var i = from;
    while (i < n and class(t.byteAt(i)) == 1) i += 1;
    if (i < n and class(t.byteAt(i)) == 2) return if (t.byteAt(i) == '\r' and i + 1 < n and t.byteAt(i + 1) == '\n') i + 2 else i + 1;
    if (i == n) return i;
    const k = class(t.byteAt(i));
    while (i < n and class(t.byteAt(i)) == k) i += 1;
    return i;
}

pub fn wordLeft(t: []const u8, from: usize) usize {
    return wordLeftIn(Bytes{ .s = t }, from);
}

pub fn wordRight(t: []const u8, from: usize) usize {
    return wordRightIn(Bytes{ .s = t }, from);
}

pub fn wordLeftBuf(b: *const Buffer, from: usize) usize {
    return wordLeftIn(b, from);
}

pub fn wordRightBuf(b: *const Buffer, from: usize) usize {
    return wordRightIn(b, from);
}

pub fn nextChar(t: []const u8, i: usize) usize {
    if (i >= t.len) return t.len;
    return i + decode(t, i).len;
}

pub fn charStart(t: []const u8, i: usize) usize {
    if (i >= t.len or t[i] & 0xC0 != 0x80) return i;
    // Only a valid UTF-8 sequence can own a continuation byte. Invalid
    // bytes each stand alone, matching decode, with at most three bytes
    // of lookbehind for a four-byte code point.
    const limit = i -| 3;
    var j = i;
    while (j > limit) {
        j -= 1;
        if (t[j] & 0xC0 != 0x80) return if (decode(t, j).len > i - j) j else i;
    }
    return i;
}

/// `charStart` in a buffer, reading only the line around `pos`: a line
/// break is never a continuation byte, so no character crosses one.
pub fn charStartBuf(b: *const Buffer, pos: usize) usize {
    if (pos >= b.len() or b.byteAt(pos) & 0xC0 != 0x80) return pos;
    const row = b.lineOf(pos);
    const ls = b.lineStart(row);
    return ls + charStart(b.line(row), pos - ls);
}

pub fn prevChar(t: []const u8, i: usize) usize {
    return if (i == 0) 0 else charStart(t, i - 1);
}

const Decoded = struct { cp: u21, len: usize };

/// The codepoint at `i` and its byte length; bad bytes read as U+FFFD.
pub fn decode(t: []const u8, i: usize) Decoded {
    const n = std.unicode.utf8ByteSequenceLength(t[i]) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (i + n > t.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(t[i .. i + n]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Whether `cp` is a regional indicator, half of a flag.
fn isFlag(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// Whether `cp` belongs to the character before it, taking no cells of its
/// own: combining marks, the zero width joiner, variation selectors, skin
/// tones, tags, and Hangul vowel and final consonant jamo.
fn isExtend(cp: u21) bool {
    return switch (cp) {
        0x0300...0x036F, 0x1160...0x11FF, 0x1AB0...0x1AFF, 0x1DC0...0x1DFF, 0x200D, 0x20D0...0x20FF, 0xD7B0...0xD7FF, 0xFE00...0xFE0F, 0xFE20...0xFE2F, 0x1F3FB...0x1F3FF, 0xE0020...0xE007F, 0xE0100...0xE01EF => true,
        else => false,
    };
}

fn nextClusterFrom(t: []const u8, i: usize, first: Decoded) usize {
    var j = i + first.len;
    if (isFlag(first.cp) and j < t.len) {
        const d = decode(t, j);
        if (isFlag(d.cp)) return j + d.len;
    }
    var joined = first.cp == 0x200D;
    while (j < t.len) {
        const d = decode(t, j);
        if (d.cp < 0x20 or !(joined or isExtend(d.cp))) break;
        joined = d.cp == 0x200D;
        j += d.len;
    }
    return j;
}

/// The end of the user-visible character that starts at `i`: a code point
/// with the extending code points after it, the code points that zero width
/// joiners join to it, or both halves of a flag. Control characters, line
/// breaks among them, always stand alone.
pub fn nextCluster(t: []const u8, i: usize) usize {
    if (i >= t.len) return t.len;
    if (t[i] < 0x80 and (t[i] < 0x20 or i + 1 == t.len or t[i + 1] < 0x80)) return i + 1;
    return nextClusterFrom(t, i, decode(t, i));
}

/// `nextCluster` in a buffer, reading only the line around `pos`, since
/// control characters end every cluster.
pub fn nextClusterBuf(b: *const Buffer, pos: usize) usize {
    if (pos >= b.len()) return b.len();
    const row = b.lineOf(pos);
    const ls = b.lineStart(row);
    const l = b.line(row);
    if (pos - ls >= l.len) return pos + 1;
    return ls + nextCluster(l, pos - ls);
}

/// The start of the user-visible character that ends at `i`; the reverse of
/// `nextCluster`.
pub fn prevCluster(t: []const u8, i: usize) usize {
    if (i == 0) return 0;
    var p = prevChar(t, i);
    while (p > 0) {
        const d = decode(t, p);
        if (d.cp < 0x20) break;
        const q = prevChar(t, p);
        const before = decode(t, q).cp;
        if (before < 0x20) break;
        if (isExtend(d.cp) or before == 0x200D) {
            p = q;
            continue;
        }
        if (isFlag(d.cp)) {
            // Flags pair up from the first of a run, so `p` is a second
            // half when an odd number of them comes before it.
            var n: usize = 0;
            var k = p;
            while (k > 0) {
                const s = prevChar(t, k);
                if (!isFlag(decode(t, s).cp)) break;
                n += 1;
                k = s;
            }
            if (n % 2 == 1) p = q;
        }
        break;
    }
    return p;
}

/// `prevCluster` in a buffer, reading only the line around `pos`.
pub fn prevClusterBuf(b: *const Buffer, pos: usize) usize {
    if (pos == 0) return 0;
    const row = b.lineOf(pos);
    const ls = b.lineStart(row);
    if (pos == ls) return pos - 1;
    const l = b.line(row);
    if (pos - ls > l.len) return pos - 1;
    return ls + prevCluster(l, pos - ls);
}

/// Whether `s` is one user-visible character, by `nextCluster`.
fn oneCluster(s: []const u8) bool {
    return s.len > 0 and nextCluster(s, 0) == s.len;
}

/// How many cells a codepoint takes: 2 for East Asian wide and emoji.
fn width(cp: u21) usize {
    return switch (cp) {
        0x1100...0x115F, 0x2600...0x27BF, 0x2E80...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x1F1E6...0x1F1FF, 0x1F300...0x1F64F, 0x1F680...0x1F6FF, 0x1F900...0x1F9FF, 0x1FA70...0x1FAFF, 0x20000...0x3FFFD => 2,
        else => 1,
    };
}

/// One user-visible character on screen: its first codepoint, the cells it
/// takes and its byte length.
pub const Cell = struct { cp: u21, w: usize, len: usize, cp_len: u4 = 1 };

/// The character at byte `i`, at column `col`, with tab stops every `tw`
/// columns. A character's extending code points take no cells of their own,
/// and an emoji variation selector makes it two cells wide.
pub fn cells(l: []const u8, i: usize, col: usize, tw: usize) Cell {
    if (l[i] == '\t') return .{ .cp = '\t', .w = tw - col % tw, .len = 1 };
    if (l[i] < 0x80 and (l[i] < 0x20 or i + 1 == l.len or l[i + 1] < 0x80)) return .{ .cp = l[i], .w = 1, .len = 1 };
    const d = decode(l, i);
    const end = nextClusterFrom(l, i, d);
    var w = width(d.cp);
    if (w == 1 and std.mem.indexOf(u8, l[i + d.len .. end], "\u{FE0F}") != null) w = 2;
    return .{ .cp = d.cp, .w = w, .len = end - i, .cp_len = @intCast(d.len) };
}

/// Display column of byte `n`, starting at byte `from` and column `col0`,
/// with tab stops every `tw` columns.
pub fn colOf(l: []const u8, from: usize, col0: usize, n: usize, tw: usize) usize {
    var col = col0;
    var i = from;
    while (i < n and i < l.len) {
        const c = cells(l, i, col, tw);
        col += c.w;
        i += c.len;
    }
    return col;
}

/// The byte in `l` nearest to display column `x`, never inside a character,
/// with tab stops every `tw` columns.
pub fn byteAtCol(l: []const u8, x: f64, tw: usize) usize {
    var col: usize = 0;
    var i: usize = 0;
    while (i < l.len) {
        const c = cells(l, i, col, tw);
        if (x < @as(f64, @floatFromInt(col)) + @as(f64, @floatFromInt(c.w)) / 2) return i;
        col += c.w;
        i += c.len;
    }
    return l.len;
}

/// How far a bracket match looks before giving up, so a stray bracket in a
/// huge file costs a bounded scan.
pub const bracket_scan_cap = 1 << 20;

/// The partner of the bracket at byte `pos`, counting nesting of the same
/// kind. Null when `pos` isn't a bracket or its partner isn't within
/// `bracket_scan_cap` bytes.
pub fn matchingBracketAt(t: []const u8, pos: usize) ?usize {
    return matchingBracketIn(Bytes{ .s = t }, pos);
}

/// `matchingBracketAt` read through a buffer, without moving its gap.
pub fn matchingBracketAtBuf(b: *const Buffer, pos: usize) ?usize {
    return matchingBracketIn(b, pos);
}

fn matchingBracketIn(t: anytype, pos: usize) ?usize {
    const n = t.len();
    if (pos >= n) return null;
    const c = t.byteAt(pos);
    const other: u8 = switch (c) {
        '(' => ')',
        ')' => '(',
        '[' => ']',
        ']' => '[',
        '{' => '}',
        '}' => '{',
        else => return null,
    };
    const fwd = c == '(' or c == '[' or c == '{';
    var depth: usize = 0;
    var i = pos;
    for (0..bracket_scan_cap) |_| {
        if (fwd) {
            i += 1;
            if (i >= n) return null;
        } else {
            if (i == 0) return null;
            i -= 1;
        }
        const x = t.byteAt(i);
        if (x == c) {
            depth += 1;
        } else if (x == other) {
            if (depth == 0) return i;
            depth -= 1;
        }
    }
    return null;
}

/// Where a position in or just past a block of swapped lines goes: `by`
/// bytes down or up, or to `past` when it was after the block's end `hi`.
fn mapSwap(p: usize, hi: usize, by: usize, down: bool, past: usize) usize {
    if (p > hi) return past;
    return if (down) p + by else p - by;
}

/// The end of a screen row: its last byte (exclusive) and the line's display
/// column there, which is where the next row starts.
pub const RowEnd = struct { end: usize, col: usize };

/// Where the screen row that starts at byte `start` of `line`, at display
/// column `col`, ends when rows are `cols` cells wide: after the last space
/// that fits, or mid-word when a word is longer than a row. Ends at
/// `line.len` when the rest fits.
pub fn rowEnd(line: []const u8, start: usize, col: usize, cols: usize, tw: usize) RowEnd {
    var i = start;
    var c = col;
    var brk: ?RowEnd = null;
    while (i < line.len) {
        const x = cells(line, i, c, tw);
        if (c + x.w > col + cols and i > start) return brk orelse .{ .end = i, .col = c };
        c += x.w;
        i += x.len;
        if (line[i - 1] == ' ' or line[i - 1] == '\t') brk = .{ .end = i, .col = c };
    }
    return .{ .end = line.len, .col = c };
}

const t_ = std.testing;
const gpa_t = t_.allocator;

test "word and line queries leave selection and motion state alone" {
    var e = try Editor.init(gpa_t, "one two\r\n漢字");
    defer e.deinit(gpa_t);
    e.select(0, 3);
    e.want = 5;
    e.typing = true;
    try t_.expectEqual(@as(?[2]usize, .{ 4, 7 }), e.wordAt(5));
    try t_.expectEqual(@as(?[2]usize, .{ 7, 7 }), e.wordAt(7));
    try t_.expectEqual([2]usize{ 0, 9 }, e.lineAt(5));
    try t_.expectEqual([2]usize{ 9, 15 }, e.lineAt(15));
    try t_.expectEqual([2]usize{ 0, 3 }, e.sel());
    try t_.expectEqual(@as(?usize, 5), e.want);
    try t_.expect(e.typing);
    try t_.expectEqual(@as(usize, 9), charStart(e.text(), 11));
    try t_.expectEqual(@as(usize, 15), charStart(e.text(), 15));
    try t_.expectEqual(@as(usize, 12), prevChar(e.text(), 15));
    try t_.expectEqual(@as(usize, 6), colOf("漢\t字", 3, 2, 7, default_tab_width));
    var empty = try Editor.init(gpa_t, "");
    defer empty.deinit(gpa_t);
    try t_.expectEqual(@as(?[2]usize, null), empty.wordAt(0));
    try t_.expectEqual([2]usize{ 0, 0 }, empty.lineAt(0));
    try t_.expectEqual(@as(?[2]usize, null), try empty.undo(gpa_t));
    try t_.expectEqual(@as(?[2]usize, null), try empty.redo(gpa_t));
}

test "cells returns the decoded codepoint with its width and byte length" {
    const cases = .{
        .{ "a", 0, @as(u21, 'a'), 1, 1 },
        .{ "\t", 1, @as(u21, '\t'), default_tab_width - 1, 1 },
        .{ "ü", 0, @as(u21, 'ü'), 1, 2 },
        .{ "漢", 0, @as(u21, '漢'), 2, 3 },
        .{ "😀", 0, @as(u21, 0x1F600), 2, 4 },
        .{ "\xff", 0, @as(u21, 0xFFFD), 1, 1 },
        .{ "\xe2\x82", 0, @as(u21, 0xFFFD), 1, 1 },
    };
    inline for (cases) |c| {
        const got = cells(c[0], 0, c[1], default_tab_width);
        try t_.expectEqual(c[2], got.cp);
        try t_.expectEqual(@as(usize, c[3]), got.w);
        try t_.expectEqual(@as(usize, c[4]), got.len);
    }
    try t_.expectEqual(@as(usize, 7), byteAtCol("漢字abc", 5.0, default_tab_width));
}

test "newline keeps indentation and undo is one step per typing run" {
    var e = try Editor.init(gpa_t, "fn x() {\n    a");
    defer e.deinit(gpa_t);
    e.move(.bottom, false);
    try e.newline(gpa_t);
    for ("bc") |c| try e.insert(gpa_t, &.{c});
    try t_.expectEqualStrings("fn x() {\n    a\n    bc", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("fn x() {\n    a\n    ", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("fn x() {\n    a", e.text());
}

test "CRLF files get CRLF newlines" {
    var e = try Editor.init(gpa_t, "a\r\nb");
    defer e.deinit(gpa_t);
    e.move(.end, false);
    try e.newline(gpa_t);
    try t_.expectEqualStrings("a\r\n\r\nb", e.text());
}

test "pasted breaks take the file's line ending" {
    var crlf = try Editor.init(gpa_t, "a\r\nb");
    defer crlf.deinit(gpa_t);
    crlf.moveTo(1, false);
    try crlf.paste(gpa_t, "x\ny\r\nz");
    try t_.expectEqualStrings("ax\r\ny\r\nz\r\nb", crlf.text());
    var lf = try Editor.init(gpa_t, "a\nb");
    defer lf.deinit(gpa_t);
    lf.moveTo(1, false);
    try lf.paste(gpa_t, "x\r\ny\n");
    try t_.expectEqualStrings("ax\ny\n\nb", lf.text());
}

test "editor regression: matching paste allocates only what insert needs" {
    const Case = struct { eol: []const u8, text: []const u8 };
    for ([_]Case{
        .{ .eol = "\n", .text = "" },
        .{ .eol = "\n", .text = "x" },
        .{ .eol = "\n", .text = "plain\rtext" },
        .{ .eol = "\n", .text = "a\nb\n" },
        .{ .eol = "\r\n", .text = "plain text" },
        .{ .eol = "\r\n", .text = "a\r\nb\r\n" },
    }) |c| {
        var pasted_alloc = t_.FailingAllocator.init(gpa_t, .{});
        var inserted_alloc = t_.FailingAllocator.init(gpa_t, .{});
        const pg = pasted_alloc.allocator();
        const ig = inserted_alloc.allocator();
        var pasted = try Editor.init(pg, "");
        defer pasted.deinit(pg);
        var inserted = try Editor.init(ig, "");
        defer inserted.deinit(ig);
        pasted.eol = c.eol;
        inserted.eol = c.eol;
        try pasted.insert(pg, "q");
        try inserted.insert(ig, "q");
        try pasted.paste(pg, c.text);
        try inserted.insert(ig, c.text);
        try t_.expectEqual(inserted_alloc.allocations, pasted_alloc.allocations);
        try t_.expectEqual(inserted_alloc.allocated_bytes, pasted_alloc.allocated_bytes);
        try t_.expectEqualStrings(inserted.text(), pasted.text());
        try t_.expectEqual(inserted.sel(), pasted.sel());
        try t_.expectEqual(inserted.typing, pasted.typing);
        _ = try pasted.undo(pg);
        _ = try inserted.undo(ig);
        try t_.expectEqualStrings(inserted.text(), pasted.text());
        _ = try pasted.redo(pg);
        _ = try inserted.redo(ig);
        try t_.expectEqualStrings(inserted.text(), pasted.text());
    }
}

test "editor regression: paste converts after matching breaks and undoes once" {
    const Case = struct { eol: []const u8, text: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .eol = "\n", .text = "a\nb\r\nc\rd", .want = "a\nb\nc\rd" },
        .{ .eol = "\r\n", .text = "a\r\nb\nc\rd", .want = "a\r\nb\r\nc\rd" },
    }) |c| {
        var e = try Editor.init(gpa_t, "old");
        defer e.deinit(gpa_t);
        e.eol = c.eol;
        e.selectAll();
        try e.paste(gpa_t, c.text);
        try t_.expectEqualStrings(c.want, e.text());
        _ = try e.undo(gpa_t);
        try t_.expectEqualStrings("old", e.text());
        _ = try e.redo(gpa_t);
        try t_.expectEqualStrings(c.want, e.text());
    }
}

test "line deletes at a line's edge take the whole CRLF break" {
    var e = try Editor.init(gpa_t, "a\r\nb\r\n");
    defer e.deinit(gpa_t);
    e.select(3, 3);
    try e.deleteBack(gpa_t, .line);
    try t_.expectEqualStrings("ab\r\n", e.text());
    e.select(2, 2);
    try e.deleteForward(gpa_t, .line);
    try t_.expectEqualStrings("ab", e.text());
}

test "typed characters outside ASCII join the typing run" {
    var e = try Editor.init(gpa_t, "");
    defer e.deinit(gpa_t);
    for ([_][]const u8{ "ü", "b", "😀", "r" }) |s| try e.insert(gpa_t, s);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("", e.text());
}

test "emoji built from several code points join the typing run" {
    var e = try Editor.init(gpa_t, "");
    defer e.deinit(gpa_t);
    for ([_][]const u8{ "h", "\u{2764}\u{FE0F}", "\u{1F44D}\u{1F3FD}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{1F1EF}\u{1F1F5}", "e\u{0301}", "x" }) |s| try e.insert(gpa_t, s);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("", e.text());
    for ([_][]const u8{ "ab", "\u{1F1EF}\u{1F1F5}\u{1F1EF}", "\r\n" }) |s| try t_.expect(!oneCluster(s));
}

test "comment toggle adds at the shallowest indent and removes again" {
    var e = try Editor.init(gpa_t, "  a\n\n    b\n");
    defer e.deinit(gpa_t);
    e.select(0, 9);
    try e.toggleComment(gpa_t, "//");
    try t_.expectEqualStrings("  // a\n\n  //   b\n", e.text());
    try e.toggleComment(gpa_t, "//");
    try t_.expectEqualStrings("  a\n\n    b\n", e.text());
}

test "comment toggle and outdent with only a caret keep the caret on its character" {
    var e = try Editor.init(gpa_t, "    ab\n");
    defer e.deinit(gpa_t);
    e.select(5, 5);
    try e.toggleComment(gpa_t, "//");
    try t_.expectEqualStrings("    // ab\n", e.text());
    try t_.expectEqual([2]usize{ 8, 8 }, e.sel());
    try e.toggleComment(gpa_t, "//");
    try t_.expectEqual([2]usize{ 5, 5 }, e.sel());
    try e.outdent(gpa_t);
    try t_.expectEqualStrings("ab\n", e.text());
    try t_.expectEqual([2]usize{ 1, 1 }, e.sel());
}

test "format JSON indents nesting and keeps keys, numbers and strings as written" {
    var e = try Editor.init(gpa_t, "\n{\"b\":[1.50,{},[ ]],\"a\":\"x\\\"{,\"}\n");
    defer e.deinit(gpa_t);
    const want = "\n{\n    \"b\": [\n        1.50,\n        {},\n        []\n    ],\n    \"a\": \"x\\\"{,\"\n}\n";
    try t_.expectEqual(JsonResult{ .ok = .{ 1, want.len - 1 } }, try e.formatJson(gpa_t));
    try t_.expectEqualStrings(want, e.text());
    try t_.expectEqual(JsonResult{ .ok = .{ 1, want.len - 1 } }, try e.formatJson(gpa_t));
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("\n{\"b\":[1.50,{},[ ]],\"a\":\"x\\\"{,\"}\n", e.text());
}

test "format JSON keeps the caret on the token or string byte it was on" {
    const src = "\n{\"b\":[1.50,{},[ ]],\"a\":\"x\\\"{,\"}\n";
    for ([_][2]usize{ .{ 9, 24 }, .{ 28, 71 }, .{ 31, 75 }, .{ 32, 76 }, .{ 0, 0 } }) |c| {
        var e = try Editor.init(gpa_t, src);
        defer e.deinit(gpa_t);
        e.select(c[0], c[0]);
        try t_.expect((try e.formatJson(gpa_t)) == .ok);
        try t_.expectEqual([2]usize{ c[1], c[1] }, e.sel());
    }
}

test "format JSON leaves text that isn't JSON alone and works on a selection" {
    var e = try Editor.init(gpa_t, "x = {\"a\":1}\n{oops}");
    defer e.deinit(gpa_t);
    try t_.expectEqual(JsonResult{ .bad = .{ .at = 0, .end = false } }, try e.formatJson(gpa_t));
    try t_.expectEqualStrings("x = {\"a\":1}\n{oops}", e.text());
    e.select(1, 2);
    try t_.expectEqual(JsonResult.empty, try e.formatJson(gpa_t));
    e.select(4, 11);
    try t_.expectEqual(JsonResult{ .ok = .{ 4, 18 } }, try e.formatJson(gpa_t));
    try t_.expectEqualStrings("x = {\n    \"a\": 1\n}\n{oops}", e.text());
    var cut = try Editor.init(gpa_t, "  {\"a\": ");
    defer cut.deinit(gpa_t);
    try t_.expectEqual(JsonResult{ .bad = .{ .at = 7, .end = true } }, try cut.formatJson(gpa_t));
}

test "indent and outdent a block, skipping a line the selection only touches" {
    var e = try Editor.init(gpa_t, "a\nb\nc");
    defer e.deinit(gpa_t);
    e.select(0, 4);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("    a\n    b\nc", e.text());
    try e.outdent(gpa_t);
    try t_.expectEqualStrings("a\nb\nc", e.text());
}

test "tab indents one whole selected line in either direction" {
    var e = try Editor.init(gpa_t, "ab\nc");
    defer e.deinit(gpa_t);
    e.select(0, 2);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("    ab\nc", e.text());
    e.select(6, 0);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("        ab\nc", e.text());
}

test "search wraps and backs up past the current match" {
    const s = "foo bar Foo";
    try t_.expectEqual(@as(?usize, 8), searchWith(s, "foo", 1, false, .{}));
    try t_.expectEqual(@as(?usize, 0), searchWith(s, "foo", 9, false, .{}));
    try t_.expectEqual(@as(?usize, 8), searchWith(s, "foo", 0, true, .{}));
    try t_.expectEqual(@as(?usize, 8), searchWith(s, "Foo", 0, false, .{}));
    try t_.expectEqual([2]usize{ 2, 2 }, countMatches(s, "foo", s.len, .{}));
    try t_.expectEqual([2]usize{ 1, 2 }, countMatches(s, "foo", 8, .{}));
    try t_.expectEqual([2]usize{ 0, 2 }, countMatches(s, "foo", 2, .{}));
    try t_.expectEqual([2]usize{ 0, 1 }, countMatches(s, "Foo", 8, .{}));
    try t_.expectEqual([2]usize{ 1, 2 }, countMatches("aaaaa", "aa", 3, .{}));
    try t_.expectEqual([2]usize{ 0, 0 }, countMatches(s, "", 0, .{}));
}

test "search jumps with punctuation, case folding and wrapping in both directions" {
    const s = ".no .Foo .fOO .foo";
    try t_.expectEqual(@as(?usize, 4), searchWith(s, ".foo", 0, false, .{}));
    try t_.expectEqual(@as(?usize, 4), searchWith(s, ".foo", s.len, false, .{}));
    try t_.expectEqual(@as(?usize, 14), searchWith(s, ".foo", 0, true, .{}));
    try t_.expectEqual(@as(?usize, 9), searchWith(s, ".foo", 14, true, .{}));
    try t_.expectEqual(@as(?usize, 14), searchWith(s, ".foo", 4, true, .{}));
    try t_.expectEqual(@as(?usize, 4), searchWith(s, ".Foo", 4, true, .{}));
    try t_.expectEqual(@as(?usize, null), searchWith(s, ".missing", 0, true, .{}));
    try t_.expectEqual(@as(?usize, 1), searchWith("aaaa", "aa", 2, true, .{}));
    try t_.expectEqual([2]usize{ 1, 3 }, countMatches(s, ".foo", 8, .{}));
    try t_.expectEqual([2]usize{ 1, 1 }, countMatches(s, ".Foo", 8, .{}));
}

test "search finds folded matches past the 32-byte blocks and counting stops at the cap" {
    var buf: [116]u8 = @splat('x');
    @memcpy(buf[70..73], "Foo");
    @memcpy(buf[113..], "fOO");
    const long: []const u8 = &buf;
    try t_.expectEqual(@as(?usize, 70), searchWith(long, "foo", 0, false, .{}));
    try t_.expectEqual(@as(?usize, 113), searchWith(long, "foo", 71, false, .{}));
    try t_.expectEqual(@as(?usize, 113), searchWith(long, "foo", 0, true, .{}));
    try t_.expectEqual([2]usize{ 1, 2 }, countMatches(long, "foo", 100, .{}));
    const many: [count_cap + 5]u8 = @splat('a');
    try t_.expectEqual([2]usize{ 3, count_cap }, countMatches(&many, "a", 3, .{}));
    try t_.expectEqual([2]usize{ count_cap, count_cap }, countMatches(&many, "a", many.len, .{}));
}

test "word motion stops at punctuation and line ends" {
    const s = "foo.bar  baz\nq";
    try t_.expectEqual(@as(usize, 3), wordRight(s, 0));
    try t_.expectEqual(@as(usize, 4), wordRight(s, 3));
    try t_.expectEqual(@as(usize, 13), wordRight(s, 12));
    try t_.expectEqual(@as(usize, 9), wordLeft(s, 12));
    try t_.expectEqual(@as(usize, 12), wordLeft(s, 13));
}

test "pairs close openers, step over closers, wrap selections and delete empty pairs" {
    var e = try Editor.init(gpa_t, "it");
    defer e.deinit(gpa_t);
    e.moveTo(2, false);
    try e.typePaired(gpa_t, "'");
    try t_.expectEqualStrings("it'", e.text());
    try e.typePaired(gpa_t, " ");
    try e.typePaired(gpa_t, "(");
    try e.typePaired(gpa_t, "\"");
    try t_.expectEqualStrings("it' (\"\")", e.text());
    try e.typePaired(gpa_t, "\"");
    try e.typePaired(gpa_t, ")");
    try t_.expectEqualStrings("it' (\"\")", e.text());
    try t_.expectEqual(@as(usize, 8), e.cur);
    e.moveTo(6, false);
    try t_.expect(try e.deletePair(gpa_t));
    try t_.expectEqualStrings("it' ()", e.text());
    e.select(0, 2);
    try e.typePaired(gpa_t, "[");
    try t_.expectEqualStrings("[it]' ()", e.text());
    try t_.expectEqual([2]usize{ 1, 3 }, e.sel());
}

test "replace all is one undo step and keeps the case rule" {
    var e = try Editor.init(gpa_t, "a foo b FOO foo");
    defer e.deinit(gpa_t);
    var spots: [2][2]usize = undefined;
    try t_.expectEqual(@as(usize, 3), try e.replaceAll(gpa_t, "foo", "x", &spots, .{}));
    try t_.expectEqual([2][2]usize{ .{ 2, 3 }, .{ 6, 7 } }, spots);
    try t_.expectEqualStrings("a x b x x", e.text());
    try t_.expectEqual(@as(?[2]usize, .{ 2, 15 }), try e.undo(gpa_t));
    try t_.expectEqualStrings("a foo b FOO foo", e.text());
    try t_.expectEqual(@as(usize, 1), try e.replaceAll(gpa_t, "FOO", "y", &.{}, .{}));
    try t_.expectEqualStrings("a foo b y foo", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqual(@as(usize, 3), try e.replaceAll(gpa_t, "foo", "longer", &spots, .{}));
    try t_.expectEqual([2][2]usize{ .{ 2, 8 }, .{ 11, 17 } }, spots);
    try t_.expectEqual(@as(?[2]usize, .{ 2, 15 }), try e.undo(gpa_t));
    try t_.expectEqual(@as(?[2]usize, .{ 2, 24 }), try e.redo(gpa_t));
    try t_.expectEqual(@as(usize, 24), e.cur);
}

test "rows break after the last space that fits, or mid-word, and tabs can overflow" {
    const testRowCount = struct {
        fn f(line: []const u8, cols: usize) usize {
            var n: usize = 1;
            var r = rowEnd(line, 0, 0, cols, default_tab_width);
            while (r.end < line.len) : (n += 1) r = rowEnd(line, r.end, r.col, cols, default_tab_width);
            return n;
        }
    }.f;
    const l = "aaa bbb ccccccccc d";
    try t_.expectEqual(@as(usize, 8), rowEnd(l, 0, 0, 9, default_tab_width).end);
    try t_.expectEqual(@as(usize, 17), rowEnd(l, 8, 8, 9, default_tab_width).end);
    try t_.expectEqual(@as(usize, 3), testRowCount(l, 9));
    try t_.expectEqual(@as(usize, 1), testRowCount("", 9));
    try t_.expectEqual(@as(usize, 1), testRowCount("abc", 9));
    try t_.expectEqual(@as(usize, 1), testRowCount("abcdefgh", 8));
    try t_.expectEqual(@as(usize, 1), testRowCount("漢😀a", 8));
    try t_.expectEqual(@as(usize, 1), testRowCount("\xff", 1));
    try t_.expect(testRowCount("a\tb", 3) > 1);
}

test "newline keeps untouched wrap counts and incremental counts match a full count" {
    const testRowCount = struct {
        fn f(line: []const u8, cols: usize) u32 {
            var n: u32 = 1;
            var r = rowEnd(line, 0, 0, cols, default_tab_width);
            while (r.end < line.len) : (n += 1) r = rowEnd(line, r.end, r.col, cols, default_tab_width);
            return n;
        }
    }.f;
    var e = try Editor.init(gpa_t, "abcdefghijklmnop\nabcde fghij\nabcdefghijklmnopqrst");
    defer e.deinit(gpa_t);
    const b = e.buf;
    b.wraps_cols = 8;
    try b.wraps.resize(gpa_t, b.lines());
    for (b.wraps.items, 0..) |*w, i| w.* = testRowCount(b.line(i), b.wraps_cols);
    try t_.expectEqualSlices(u32, &.{ 2, 2, 3 }, b.wraps.items);
    e.moveTo(b.lineStart(1) + 5, false);
    try e.insert(gpa_t, "\n");
    try t_.expectEqualSlices(u32, &.{ 2, 0, 0, 3 }, b.wraps.items);
    try t_.expectEqual(@as(usize, 1), b.wraps_from);
    for (b.wraps.items[b.wraps_from..], b.wraps_from..) |*w, i| {
        if (w.* == 0) w.* = testRowCount(b.line(i), b.wraps_cols);
    }
    for (b.wraps.items, 0..) |w, i| {
        try t_.expectEqual(testRowCount(b.line(i), b.wraps_cols), w);
    }
}

test "reload keeps the caret and undoes back to the old text" {
    var e = try Editor.init(gpa_t, "one\ntwo\nthree\n");
    defer e.deinit(gpa_t);
    e.moveTo(10, false);
    try e.reload(gpa_t, "zero\none\ntwo\nthree\n");
    try t_.expectEqualStrings("zero\none\ntwo\nthree\n", e.text());
    try t_.expectEqual(@as(usize, 15), e.cur);
    try t_.expect(!e.buf.dirty());
    try e.reload(gpa_t, "zero\none\nTWO\nthree\n");
    try t_.expectEqual(@as(usize, 15), e.cur);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("zero\none\ntwo\nthree\n", e.text());
}

test "reload picks up the new file's line ending and indent" {
    var e = try Editor.init(gpa_t, "a\r\n\tb\r\n");
    defer e.deinit(gpa_t);
    try t_.expectEqualStrings("\r\n", e.eol);
    try t_.expectEqualStrings("\t", e.indent);
    try e.reload(gpa_t, "a\n    b\n");
    try t_.expectEqualStrings("\n", e.eol);
    try t_.expectEqualStrings("    ", e.indent);
}

test "reload keeps a changed multi-byte character whole for undo and redo" {
    var e = try Editor.init(gpa_t, "\xC3\xA1");
    defer e.deinit(gpa_t);
    try e.reload(gpa_t, "\xC2\xA1");
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("\xC3\xA1", e.text());
    _ = try e.redo(gpa_t);
    try t_.expectEqualStrings("\xC2\xA1", e.text());
    try t_.expectEqual(@as(usize, 2), e.cur);
}

test "editor regression: reload aligns malformed UTF-8 changes before editing" {
    for ([_][2]usize{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 1 } }) |selection| {
        var e = try Editor.init(gpa_t, "\xE0\x80\x80");
        defer e.deinit(gpa_t);
        e.select(selection[0], selection[1]);
        try e.reload(gpa_t, "\xE0\xA0\x80");
        try t_.expectEqualStrings("\xE0\xA0\x80", e.text());
        try t_.expectEqual([2]usize{ 0, 0 }, e.sel());
        try e.deleteBack(gpa_t, .char);
        try t_.expectEqualStrings("\xE0\xA0\x80", e.text());
        e.move(.right, false);
        try t_.expectEqual(@as(usize, 3), e.cur);
        try e.deleteBack(gpa_t, .char);
        try t_.expectEqualStrings("", e.text());
        try t_.expectEqual(@as(usize, 0), e.cur);
        _ = try e.undo(gpa_t);
        try t_.expectEqualStrings("\xE0\xA0\x80", e.text());
        _ = try e.undo(gpa_t);
        try t_.expectEqualStrings("\xE0\x80\x80", e.text());
        try t_.expectEqual(selection[1], e.cur);
        _ = try e.redo(gpa_t);
        try t_.expectEqualStrings("\xE0\xA0\x80", e.text());
        try t_.expectEqual(@as(usize, 3), e.cur);
        try e.deleteBack(gpa_t, .char);
        try t_.expectEqualStrings("", e.text());
    }
}

test "editor regression: reload aligns a shared suffix against both texts" {
    for ([_]bool{ false, true }) |reverse| {
        const malformed = "x\x80\x80z";
        const valid = "x\xE0\xA0\x80z";
        const before = if (reverse) valid else malformed;
        const after = if (reverse) malformed else valid;
        var e = try Editor.init(gpa_t, before);
        defer e.deinit(gpa_t);
        e.select(1, before.len - 1);
        try e.reload(gpa_t, after);
        try t_.expectEqualStrings(after, e.text());
        try t_.expectEqual([2]usize{ 1, after.len - 1 }, e.sel());
        try e.deleteForward(gpa_t, .char);
        try t_.expectEqualStrings("xz", e.text());
        _ = try e.undo(gpa_t);
        try t_.expectEqualStrings(after, e.text());
        _ = try e.undo(gpa_t);
        try t_.expectEqualStrings(before, e.text());
        _ = try e.redo(gpa_t);
        try t_.expectEqualStrings(after, e.text());
        try t_.expectEqual(after.len - 1, e.cur);
        try t_.expectEqual(e.cur, charStart(e.text(), e.cur));
    }
}

test "matching bracket prefers the one after the caret and counts nesting" {
    var e = try Editor.init(gpa_t, "f(a[b]{c})");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try t_.expectEqual(@as(?[2]usize, .{ 1, 9 }), e.matchingBracket());
    e.moveTo(10, false);
    try t_.expectEqual(@as(?[2]usize, .{ 9, 1 }), e.matchingBracket());
    e.moveTo(4, false);
    try t_.expectEqual(@as(?[2]usize, .{ 3, 5 }), e.matchingBracket());
    e.moveTo(0, false);
    try t_.expectEqual(@as(?[2]usize, null), e.matchingBracket());
    try t_.expectEqual(@as(?usize, null), matchingBracketAt("(()", 0));
}

test "clusters keep combining marks, joined emoji and flags whole" {
    const accent = "e\u{0301}x";
    try t_.expectEqual(@as(usize, 3), nextCluster(accent, 0));
    try t_.expectEqual(@as(usize, 0), prevCluster(accent, 3));
    const family = "\u{1F468}\u{200D}\u{1F469}";
    try t_.expectEqual(@as(usize, family.len), nextCluster(family, 0));
    try t_.expectEqual(@as(usize, 0), prevCluster(family, family.len));
    const flags = "\u{1F1EF}\u{1F1F5}\u{1F1EF}\u{1F1F5}";
    try t_.expectEqual(@as(usize, 8), nextCluster(flags, 0));
    try t_.expectEqual(@as(usize, 8), prevCluster(flags, 16));
    try t_.expectEqual(@as(usize, 0), prevCluster(flags, 8));
    try t_.expectEqual(@as(usize, 2), nextCluster("a\n\u{0301}", 1));
    const c = cells(accent, 0, 0, default_tab_width);
    try t_.expectEqual(@as(usize, 1), c.w);
    try t_.expectEqual(@as(usize, 3), c.len);
    try t_.expectEqual(@as(usize, 2), colOf(accent, 0, 0, accent.len, default_tab_width));
    try t_.expectEqual(@as(usize, 3), byteAtCol(accent, 0.9, default_tab_width));
    try t_.expectEqual(@as(usize, 2), cells("\u{2764}\u{FE0F}", 0, 0, default_tab_width).w);
    try t_.expectEqual(@as(usize, 2), cells("\u{1F680}", 0, 0, default_tab_width).w);
    try t_.expectEqual(@as(usize, 2), cells("\u{1F1EF}\u{1F1F5}", 0, 0, default_tab_width).w);
    try t_.expectEqual(@as(usize, 9), colOf("\tx", 0, 0, 2, 8));
}

test "caret motion and backspace step over a whole emoji with a skin tone" {
    var e = try Editor.init(gpa_t, "a\u{1F44D}\u{1F3FD}b");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    e.move(.right, false);
    try t_.expectEqual(@as(usize, 9), e.cur);
    e.move(.left, false);
    try t_.expectEqual(@as(usize, 1), e.cur);
    e.moveTo(9, false);
    try e.deleteBack(gpa_t, .char);
    try t_.expectEqualStrings("ab", e.text());
}

test "editor regression: character boundaries match decoding of malformed UTF-8" {
    for ([_][]const u8{
        "a\x80b", "\x80\x81\x82\x83\x84\x85", "a\xC2b", "\xC0\xAF",
        "\xE0\x80\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\xFF",
        "\xC2", "\xE2\x82", "\xF0\x9F\x98", "\xE2\xC2\xA2",
        "aü漢😀\x80b", "\x80e\u{0301}\xFF",
    }) |s| {
        var i: usize = 0;
        while (i < s.len) {
            const end = i + decode(s, i).len;
            try t_.expectEqual(end, nextChar(s, i));
            try t_.expectEqual(i, prevChar(s, end));
            for (i..end) |j| try t_.expectEqual(i, charStart(s, j));
            i = end;
        }
        try t_.expectEqual(s.len, charStart(s, s.len));
        try t_.expectEqual(s.len, nextChar(s, s.len));
        try t_.expectEqual(@as(usize, 0), prevChar(s, 0));
    }
}

test "editor regression: malformed bytes preserve neighboring grapheme edits" {
    for ([_][]const u8{
        "a\x80b", "a\xC2b", "\xE2\x82", "\xF0\x9F\x98",
        "aü漢😀\x80b", "\x80e\u{0301}\xFF",
        "a\x80\u{1F44D}\u{1F3FD}\xFFb",
        "\x80\u{1F468}\u{200D}\u{1F469}\x81",
        "\x80\u{1F1EF}\u{1F1F5}\x81",
    }) |s| {
        var start: usize = 0;
        while (start < s.len) {
            const end = nextCluster(s, start);
            try t_.expectEqual(start, prevCluster(s, end));
            var e = try Editor.init(gpa_t, s);
            defer e.deinit(gpa_t);
            e.moveTo(start, false);
            e.move(.right, false);
            try t_.expectEqual(end, e.cur);
            e.move(.left, false);
            try t_.expectEqual(start, e.cur);
            e.move(.right, false);
            try e.deleteBack(gpa_t, .char);
            try t_.expectEqualStrings(s[0..start], e.text()[0..start]);
            try t_.expectEqualStrings(s[end..], e.text()[start..]);
            _ = try e.undo(gpa_t);
            try t_.expectEqualStrings(s, e.text());
            e.moveTo(start, false);
            try e.deleteForward(gpa_t, .char);
            try t_.expectEqualStrings(s[0..start], e.text()[0..start]);
            try t_.expectEqualStrings(s[end..], e.text()[start..]);
            start = end;
        }
    }
}

test "search options set the case rule and whole-word matching" {
    const s = "foo food Foo";
    try t_.expectEqual([2]usize{ 2, 2 }, countMatches(s, "foo", s.len, .{ .whole_word = true }));
    try t_.expectEqual([2]usize{ 2, 2 }, countMatches(s, "foo", s.len, .{ .case_mode = .sensitive }));
    try t_.expectEqual([2]usize{ 1, 1 }, countMatches(s, "foo", s.len, .{ .case_mode = .sensitive, .whole_word = true }));
    try t_.expectEqual([2]usize{ 3, 3 }, countMatches(s, "Foo", s.len, .{ .case_mode = .insensitive }));
    try t_.expectEqual(@as(?usize, 9), searchWith(s, "foo", 1, false, .{ .whole_word = true }));
    try t_.expectEqual([2]usize{ 1, 1 }, countMatches("x.foo", ".foo", 5, .{ .whole_word = true }));
    var e = try Editor.init(gpa_t, "foo food foo");
    defer e.deinit(gpa_t);
    try t_.expectEqual(@as(usize, 2), try e.replaceAll(gpa_t, "foo", "x", &.{}, .{ .whole_word = true }));
    try t_.expectEqualStrings("x food x", e.text());
    try t_.expect(e.find("FOOD", 0, false, .{ .case_mode = .insensitive }));
    try t_.expect(try e.replaceOne(gpa_t, "FOOD", "y", .{ .case_mode = .insensitive }));
    try t_.expectEqualStrings("x y x", e.text());
}

test "duplicate, move, join and delete lines are one undo step each" {
    var e = try Editor.init(gpa_t, "a\nb");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try e.duplicateLine(gpa_t);
    try t_.expectEqualStrings("a\na\nb", e.text());
    try t_.expectEqual([2]usize{ 3, 3 }, e.sel());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a\nb", e.text());

    var m = try Editor.init(gpa_t, "a\nb\nc");
    defer m.deinit(gpa_t);
    try m.moveLinesUp(gpa_t);
    try t_.expectEqualStrings("a\nb\nc", m.text());
    try m.moveLinesDown(gpa_t);
    try t_.expectEqualStrings("b\na\nc", m.text());
    try t_.expectEqual([2]usize{ 2, 2 }, m.sel());
    try m.moveLinesUp(gpa_t);
    try t_.expectEqualStrings("a\nb\nc", m.text());
    try t_.expectEqual([2]usize{ 0, 0 }, m.sel());
    m.select(0, 4);
    try m.moveLinesDown(gpa_t);
    try t_.expectEqualStrings("c\na\nb", m.text());
    try t_.expectEqual([2]usize{ 2, 5 }, m.sel());
    _ = try m.undo(gpa_t);
    try t_.expectEqualStrings("a\nb\nc", m.text());

    var j = try Editor.init(gpa_t, "a\n  b\n\nc ");
    defer j.deinit(gpa_t);
    try j.joinLines(gpa_t);
    try t_.expectEqualStrings("a b\n\nc ", j.text());
    try t_.expectEqual([2]usize{ 1, 1 }, j.sel());
    j.selectAll();
    try j.joinLines(gpa_t);
    try t_.expectEqualStrings("a b c ", j.text());
    try t_.expectEqual([2]usize{ 0, 6 }, j.sel());

    var d = try Editor.init(gpa_t, "a\nbc\nd");
    defer d.deinit(gpa_t);
    d.moveTo(3, false);
    try d.deleteLine(gpa_t);
    try t_.expectEqualStrings("a\nd", d.text());
    try t_.expectEqual([2]usize{ 3, 3 }, d.sel());
    try d.deleteLine(gpa_t);
    try t_.expectEqualStrings("a", d.text());
    try t_.expectEqual([2]usize{ 1, 1 }, d.sel());
}

test "editor regression: delete line distinguishes final terminated and actual final rows" {
    inline for ([_][]const u8{ "\n", "\r\n" }) |eol| {
        const text = "a" ++ eol ++ "b" ++ eol ++ "c" ++ eol;
        const b = 1 + eol.len;
        const c = b * 2;
        const Case = struct { range: [2]usize, want: []const u8 };
        for ([_]Case{
            .{ .range = .{ c, c }, .want = "a" ++ eol ++ "b" ++ eol },
            .{ .range = .{ c, c + 1 }, .want = "a" ++ eol ++ "b" ++ eol },
            .{ .range = .{ c, text.len }, .want = "a" ++ eol ++ "b" ++ eol },
            .{ .range = .{ b, c + 1 }, .want = "a" ++ eol },
            .{ .range = .{ b, text.len }, .want = "a" ++ eol },
            .{ .range = .{ text.len, text.len }, .want = "a" ++ eol ++ "b" ++ eol ++ "c" },
            .{ .range = .{ 0, text.len }, .want = "" },
        }) |case| {
            for ([_]bool{ false, true }) |reverse| {
                var e = try Editor.init(gpa_t, text);
                defer e.deinit(gpa_t);
                e.select(case.range[@intFromBool(reverse)], case.range[@intFromBool(!reverse)]);
                try e.deleteLine(gpa_t);
                try t_.expectEqualStrings(case.want, e.text());
                try t_.expect(!e.hasSel());
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(text, e.text());
                _ = try e.redo(gpa_t);
                try t_.expectEqualStrings(case.want, e.text());
            }
        }
        for ([_]bool{ false, true }) |selected| {
            var e = try Editor.init(gpa_t, "a" ++ eol ++ "b" ++ eol ++ "c");
            defer e.deinit(gpa_t);
            e.select(if (selected) b else c + 1, c + 1);
            try e.deleteLine(gpa_t);
            try t_.expectEqualStrings(if (selected) "a" else "a" ++ eol ++ "b", e.text());
        }
        var empty = try Editor.init(gpa_t, "");
        defer empty.deinit(gpa_t);
        try empty.deleteLine(gpa_t);
        try t_.expectEqualStrings("", empty.text());
    }
}

test "trim trailing whitespace and final newline keep the caret on its character" {
    var e = try Editor.init(gpa_t, "a  \n b\t\r\nc");
    defer e.deinit(gpa_t);
    e.select(2, 9);
    try e.trimTrailingWhitespace(gpa_t);
    try t_.expectEqualStrings("a\n b\r\nc", e.text());
    try t_.expectEqual([2]usize{ 1, 6 }, e.sel());
    try e.ensureFinalNewline(gpa_t);
    try t_.expectEqualStrings("a\n b\r\nc\n", e.text());
    try e.ensureFinalNewline(gpa_t);
    try t_.expectEqualStrings("a\n b\r\nc\n", e.text());
    var empty = try Editor.init(gpa_t, "");
    defer empty.deinit(gpa_t);
    try empty.ensureFinalNewline(gpa_t);
    try t_.expectEqualStrings("", empty.text());
}

test "tab width sets tab stops, indent and outdent" {
    var e = try Editor.init(gpa_t, "x");
    defer e.deinit(gpa_t);
    e.tab_width = 2;
    e.moveTo(1, false);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("x ", e.text());
    e.select(0, 2);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("  x ", e.text());
    var o = try Editor.init(gpa_t, "    a");
    defer o.deinit(gpa_t);
    o.tab_width = 2;
    try o.outdent(gpa_t);
    try t_.expectEqualStrings("  a", o.text());
}

test "nextMatch stops at stop without wrapping and respects options" {
    const s = "foo bar foo food Foo";
    try t_.expectEqual(@as(?usize, 0), nextMatch(s, "foo", 0, s.len, .{}));
    try t_.expectEqual(@as(?usize, 8), nextMatch(s, "foo", 1, s.len, .{}));
    try t_.expectEqual(@as(?usize, null), nextMatch(s, "foo", 1, 8, .{}));
    try t_.expectEqual(@as(?usize, 8), nextMatch(s, "foo", 1, 9, .{}));
    try t_.expectEqual(@as(?usize, 8), nextMatch(s, "foo", 1, 100, .{}));
    try t_.expectEqual(@as(?usize, 17), nextMatch(s, "Foo", 0, s.len, .{}));
    try t_.expectEqual(@as(?usize, null), nextMatch(s, "Foo", 18, s.len, .{}));
    try t_.expectEqual(@as(?usize, 17), nextMatch(s, "foo", 12, s.len, .{ .whole_word = true }));
    try t_.expectEqual(@as(?usize, null), nextMatch(s, "foo", 12, s.len, .{ .whole_word = true, .case_mode = .sensitive }));
    try t_.expectEqual(@as(?usize, null), nextMatch(s, "", 0, s.len, .{}));
    try t_.expectEqual(@as(?usize, null), nextMatch("hi", "longer", 0, 2, .{}));
}

test "backward searchWith handles long, short, SIMD blocks, and whole-word matches" {
    var buf: [160]u8 = @splat('x');
    @memcpy(buf[5..11], "Target");
    @memcpy(buf[75..81], "target");
    @memcpy(buf[140..146], "Target");
    const s: []const u8 = &buf;
    try t_.expectEqual(@as(?usize, 140), searchWith(s, "target", 0, true, .{}));
    try t_.expectEqual(@as(?usize, 75), searchWith(s, "target", 140, true, .{}));
    try t_.expectEqual(@as(?usize, 5), searchWith(s, "target", 75, true, .{}));
    try t_.expectEqual(@as(?usize, 140), searchWith(s, "Target", 0, true, .{}));
    try t_.expectEqual(@as(?usize, 5), searchWith(s, "Target", 140, true, .{}));
    try t_.expectEqual(@as(?usize, 140), searchWith(s, "Target", 5, true, .{}));
    const w = "foobar foo foobaz";
    try t_.expectEqual(@as(?usize, 7), searchWith(w, "foo", w.len, true, .{ .whole_word = true }));
    try t_.expectEqual(@as(?usize, 7), searchWith(w, "foo", 7, true, .{ .whole_word = true }));
    const wlong = "prefixword_1234 prefixword";
    try t_.expectEqual(@as(?usize, 16), searchWith(wlong, "prefixword", 16, true, .{ .whole_word = true }));
    try t_.expectEqual(@as(?usize, 16), searchWith(wlong, "prefixword", wlong.len, true, .{ .whole_word = true }));
}

test "indentMarks reads the step between lines, and tabs when they hold their own" {
    var e1 = try Editor.init(gpa_t, "fn a()\n\tb\n  c\n    d\n");
    defer e1.deinit(gpa_t);
    try t_.expectEqual(IndentMarks{ .spaces = 2 }, indentMarks(e1.buf));

    var e2 = try Editor.init(gpa_t, "\tfirst\n  second\n");
    defer e2.deinit(gpa_t);
    try t_.expectEqual(IndentMarks{ .tab = true }, indentMarks(e2.buf));

    var e3 = try Editor.init(gpa_t, "a\n    b\n");
    defer e3.deinit(gpa_t);
    try t_.expectEqual(IndentMarks{ .spaces = 4 }, indentMarks(e3.buf));

    const owned = try gpa_t.dupe(u8, "a\r\n\tb\r\n");
    var e4 = try Editor.initOwned(gpa_t, owned);
    defer e4.deinit(gpa_t);
    try t_.expectEqualStrings("\r\n", e4.eol);
    try t_.expectEqualStrings("\t", e4.indent);
    try t_.expectEqual(@as(u4, 1), cells("a", 0, 0, default_tab_width).cp_len);
    try t_.expectEqual(@as(u4, 2), cells("ü", 0, 0, default_tab_width).cp_len);
    try t_.expectEqual(@as(u4, 3), cells("漢", 0, 0, default_tab_width).cp_len);
    try t_.expectEqual(@as(u4, 4), cells("😀", 0, 0, default_tab_width).cp_len);
}

test "editor regression: malformed find queries never split valid scalars" {
    const Case = struct { query: []const u8, scalar: []const u8 };
    for ([_]Case{
        .{ .query = "\xA2", .scalar = "¢" },
        .{ .query = "\xC2", .scalar = "¢" },
        .{ .query = "\x82", .scalar = "€" },
        .{ .query = "\xE2\x82", .scalar = "€" },
        .{ .query = "\x9F\x98", .scalar = "😀" },
        .{ .query = "\xF0\x9F\x98", .scalar = "😀" },
    }) |c| {
        const before = try std.mem.concat(gpa_t, u8, &.{ c.query, " ", c.scalar, " ", c.query });
        defer gpa_t.free(before);
        const after = try std.mem.concat(gpa_t, u8, &.{ "X ", c.scalar, " X" });
        defer gpa_t.free(after);
        const last = before.len - c.query.len;
        for ([_]SearchOpts.CaseMode{ .smart, .sensitive, .insensitive }) |mode| {
            for ([_]bool{ false, true }) |whole| {
                const opts: SearchOpts = .{ .case_mode = mode, .whole_word = whole };
                try t_.expectEqual(@as(?usize, null), searchWith(c.scalar, c.query, 0, false, opts));
                try t_.expectEqual(@as(?usize, null), searchWith(c.scalar, c.query, c.scalar.len, true, opts));
                try t_.expectEqual([2]usize{ 0, 0 }, countMatches(c.scalar, c.query, c.scalar.len, opts));
                try t_.expectEqual(@as(?usize, last), nextMatch(before, c.query, c.query.len, before.len, opts));
                try t_.expectEqual(@as(?usize, last), searchWith(before, c.query, c.query.len, false, opts));
                try t_.expectEqual(@as(?usize, 0), searchWith(before, c.query, last, true, opts));
                try t_.expectEqual(@as(?usize, 0), searchWith(before, c.query, before.len, false, opts));
                try t_.expectEqual(@as(?usize, last), searchWith(before, c.query, 0, true, opts));
                try t_.expectEqual([2]usize{ 1, 2 }, countMatches(before, c.query, last, opts));
                var e = try Editor.init(gpa_t, before);
                defer e.deinit(gpa_t);
                try t_.expect(e.find(c.query, c.query.len, false, opts));
                try t_.expectEqual([2]usize{ last, before.len }, e.sel());
                try t_.expect(try e.replaceOne(gpa_t, c.query, "X", opts));
                try t_.expectEqualStrings(before[0..last], e.text()[0..last]);
                try t_.expectEqualStrings("X", e.text()[last..]);
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(before, e.text());
                _ = try e.redo(gpa_t);
                try t_.expectEqualStrings(before[0..last], e.text()[0..last]);
                try t_.expectEqualStrings("X", e.text()[last..]);
                _ = try e.undo(gpa_t);
                try t_.expectEqual(@as(usize, 2), try e.replaceAll(gpa_t, c.query, "X", &.{}, opts));
                try t_.expectEqualStrings(after, e.text());
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(before, e.text());
                _ = try e.redo(gpa_t);
                try t_.expectEqualStrings(after, e.text());
            }
        }
        var valid = try Editor.init(gpa_t, c.scalar);
        defer valid.deinit(gpa_t);
        const interior = std.mem.indexOf(u8, c.scalar, c.query).?;
        // Exercise Replace One's predicate independently of select's normalization.
        valid.anchor = interior;
        valid.cur = interior + c.query.len;
        try t_.expect(!try valid.replaceOne(gpa_t, c.query, "X", .{}));
        try t_.expectEqual(@as(usize, 0), try valid.replaceAll(gpa_t, c.query, "X", &.{}, .{}));
        try t_.expectEqualStrings(c.scalar, valid.text());
        try t_.expectEqual(@as(usize, 0), valid.buf.undos.items.len);
    }
}

test "editor regression: splice seams normalize carets without changing history bytes" {
    const Op = enum { forward, backward, cut, reverse_cut, pair, replace_one, replace_all, insert, replace_byte };
    for ([_][]const u8{ "¢", "€", "😀" }) |scalar| {
        for (1..scalar.len) |split| {
            for ([_]Op{ .forward, .backward, .cut, .reverse_cut, .pair, .replace_one, .replace_all, .insert, .replace_byte }) |op| {
                const adds_byte = op == .insert or op == .replace_byte;
                const middle: []const u8 = if (op == .pair) "()" else if (op == .insert) "" else "x";
                const before = try std.mem.concat(gpa_t, u8, &.{ scalar[0..split], middle, scalar[split + @intFromBool(adds_byte) ..] });
                defer gpa_t.free(before);
                var e = try Editor.init(gpa_t, before);
                defer e.deinit(gpa_t);
                e.select(split, split);
                switch (op) {
                    .forward => try e.deleteForward(gpa_t, .char),
                    .backward => {
                        e.select(split + 1, split + 1);
                        try e.deleteBack(gpa_t, .char);
                    },
                    .cut, .reverse_cut => {
                        e.select(split + @intFromBool(op == .reverse_cut), split + @intFromBool(op == .cut));
                        try e.deleteSelection(gpa_t);
                    },
                    .pair => {
                        e.select(split + 1, split + 1);
                        try t_.expect(try e.deletePair(gpa_t));
                    },
                    .replace_one, .replace_byte => {
                        e.select(split, split + 1);
                        try t_.expect(try e.replaceOne(gpa_t, "x", if (adds_byte) scalar[split .. split + 1] else "", .{}));
                    },
                    .replace_all => try t_.expectEqual(@as(usize, 1), try e.replaceAll(gpa_t, "x", "", &.{}, .{})),
                    .insert => try e.insert(gpa_t, scalar[split .. split + 1]),
                }
                const caret: usize = if (adds_byte and split + 1 == scalar.len) scalar.len else 0;
                try t_.expectEqualStrings(scalar, e.text());
                try t_.expectEqual([2]usize{ caret, caret }, e.sel());
                const step = e.buf.undos.items[0];
                try t_.expectEqual(split, step.pos);
                try t_.expectEqualStrings(middle, step.old);
                try t_.expectEqualStrings(if (adds_byte) scalar[split .. split + 1] else "", step.new);
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(before, e.text());
                try t_.expectEqual(e.cur, charStart(e.text(), e.cur));
                try t_.expectEqual(e.anchor, charStart(e.text(), e.anchor));
                _ = try e.redo(gpa_t);
                try t_.expectEqualStrings(scalar, e.text());
                try t_.expectEqual([2]usize{ caret, caret }, e.sel());
                try e.insert(gpa_t, "z");
                const typed = try std.mem.concat(gpa_t, u8, &.{ scalar[0..caret], "z", scalar[caret..] });
                defer gpa_t.free(typed);
                try t_.expectEqualStrings(typed, e.text());
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(scalar, e.text());
                _ = try e.undo(gpa_t);
                try t_.expectEqualStrings(before, e.text());
            }
        }
    }
}

test "editor regression: deletion and replacement allocation failures preserve command state" {
    const Cases = struct {
        const Op = enum { insert, typing, paired, wrap, pair, back, forward, back_selection, forward_selection, selection, line, one, one_empty, all, all_empty, joined_back, joined_forward, undo, redo };

        fn fixture(op: Op, typing: bool) !Editor {
            var e = try Editor.init(gpa_t, "() abc\r\nxyz q\r\n");
            errdefer e.deinit(gpa_t);
            e.select(3, 3);
            try e.insert(gpa_t, "q");
            if (op == .joined_back) {
                e.select(5, 5);
                try e.deleteBack(gpa_t, .char);
            } else if (op == .joined_forward) {
                e.select(4, 4);
                try e.deleteForward(gpa_t, .char);
            }
            // Retain both a prior undo step and an abandoned redo branch.
            e.select(e.text().len, e.text().len);
            try e.insert(gpa_t, "!");
            _ = try e.undo(gpa_t);
            switch (op) {
                .pair => e.select(1, 1),
                .paired => e.select(2, 2),
                .selection, .back_selection, .forward_selection, .one, .one_empty, .wrap => e.select(4, 3),
                else => e.select(4, 4),
            }
            e.want = 7;
            e.typing = typing;
            inline for (.{ "raw", "starts", "undos", "redos" }) |field| {
                const list = &@field(e.buf, field);
                list.* = .fromOwnedSlice(try list.toOwnedSlice(gpa_t));
            }
            return e;
        }

        fn apply(e: *Editor, gpa: Allocator, op: Op, unit: Editor.Unit) !void {
            const replacement = "replacement\nwith\nseveral\nnew\nlines\nand a longer final line";
            switch (op) {
                .insert => try e.insert(gpa, replacement),
                .typing => try e.insert(gpa, "z"),
                .paired, .wrap => try e.typePaired(gpa, "("),
                .pair => try t_.expect(try e.deletePair(gpa)),
                .back, .back_selection, .joined_back => try e.deleteBack(gpa, unit),
                .forward, .forward_selection, .joined_forward => try e.deleteForward(gpa, unit),
                .selection => try e.deleteSelection(gpa),
                .line => try e.deleteLine(gpa),
                .one, .one_empty => try t_.expect(try e.replaceOne(gpa, "q", if (op == .one) replacement else "", .{})),
                .all, .all_empty => try t_.expectEqual(@as(usize, 2), try e.replaceAll(gpa, "q", if (op == .all) replacement else "", &.{}, .{})),
                .undo => _ = try e.undo(gpa),
                .redo => _ = try e.redo(gpa),
            }
        }

        /// Compares what the editors hold, flattening both so the gap's
        /// place, which a failed edit may have moved, doesn't count.
        fn expectState(want: *Editor, got: *Editor) !void {
            try t_.expectEqualStrings(want.text(), got.text());
            inline for (.{ "cur", "anchor", "want", "typing" }) |field| {
                try t_.expectEqual(@field(want, field), @field(got, field));
            }
            try t_.expectEqualSlices(u32, want.buf.starts.items, got.buf.starts.items);
            inline for (.{ "undos", "redos" }) |field| {
                const expected = @field(want.buf, field).items;
                const actual = @field(got.buf, field).items;
                try t_.expectEqual(expected.len, actual.len);
                for (expected, actual) |a, b| {
                    try t_.expectEqual(a.pos, b.pos);
                    try t_.expectEqualStrings(a.old, b.old);
                    try t_.expectEqualStrings(a.new, b.new);
                    try t_.expectEqual(a.before, b.before);
                    try t_.expectEqual(a.seq, b.seq);
                }
            }
            inline for (.{
                "seq", "saved", "changes", "touched", "touched_end", "lines_shifted",
                "shift_at", "line_delta", "words", "wraps_cols", "wraps_from",
            }) |field| {
                try t_.expectEqual(@field(want.buf, field), @field(got.buf, field));
            }
            try t_.expectEqual(want.buf.dirty(), got.buf.dirty());
        }
    };
    for ([_]Cases.Op{ .insert, .typing, .paired, .wrap, .pair, .back, .forward, .back_selection, .forward_selection, .selection, .line, .one, .one_empty, .all, .all_empty, .joined_back, .joined_forward, .undo, .redo }) |op| {
        for ([_]Editor.Unit{ .char, .word, .line }) |unit| {
            if (unit != .char and op != .back and op != .forward) continue;
            for ([_]bool{ false, true }) |typing| {
                var failures: usize = 0;
                var fail_index: usize = 0;
                while (true) : (fail_index += 1) {
                    var control = try Cases.fixture(op, typing);
                    defer control.deinit(gpa_t);
                    var e = try Cases.fixture(op, typing);
                    defer e.deinit(gpa_t);
                    var failing = t_.FailingAllocator.init(gpa_t, .{ .fail_index = fail_index, .resize_fail_index = 0 });
                    Cases.apply(&e, failing.allocator(), op, unit) catch |err| {
                        try t_.expectEqual(error.OutOfMemory, err);
                        try t_.expect(failing.has_induced_failure);
                        try Cases.expectState(&control, &e);
                        // A failed selection expansion must not consume the next key,
                        // and a failed typing reset must not change its undo group.
                        try control.insert(gpa_t, "z");
                        try e.insert(gpa_t, "z");
                        try Cases.expectState(&control, &e);
                        _ = try control.undo(gpa_t);
                        _ = try e.undo(gpa_t);
                        try Cases.expectState(&control, &e);
                        _ = try control.redo(gpa_t);
                        _ = try e.redo(gpa_t);
                        try Cases.expectState(&control, &e);
                        failures += 1;
                        continue;
                    };
                    try t_.expect(!failing.has_induced_failure);
                    try Cases.apply(&control, gpa_t, op, unit);
                    try Cases.expectState(&control, &e);
                    break;
                }
                try t_.expect(failures > 0);
            }
        }
    }
}

test "typing, motion and deletes keep the gap where the caret is" {
    var e = try Editor.init(gpa_t, "hello (wide) world");
    defer e.deinit(gpa_t);
    e.moveTo(5, false);
    try e.insert(gpa_t, "x");
    e.move(.right, false);
    e.move(.word_right, false);
    e.move(.word_left, false);
    try e.deleteBack(gpa_t, .char);
    try t_.expect(e.buf.gap_end < e.buf.raw.items.len);
    try t_.expectEqual(@as(?[2]usize, .{ 7, 11 }), e.wordAt(8));
    e.moveTo(6, false);
    try t_.expectEqual(@as(?[2]usize, .{ 6, 11 }), e.matchingBracket());
    try t_.expect(e.buf.gap_end < e.buf.raw.items.len);
    try t_.expectEqual(e.buf.len(), e.len());
    try t_.expectEqualStrings("hellox(wide) world", e.text());
}

test "buffer-aware character, cluster, word and bracket helpers match the slice ones" {
    const src = "a\u{1F44D}\u{1F3FD} (é\r\nx\u{0301}) [\x80] \u{1F1EF}\u{1F1F5}.end";
    for (0..src.len + 1) |gap| {
        var e = try Editor.init(gpa_t, src);
        defer e.deinit(gpa_t);
        // Park the gap at `gap` with an edit and its undo.
        try e.buf.replace(gpa_t, gap, gap, "z", 0, false);
        _ = try e.buf.undo(gpa_t);
        const b = e.buf;
        const t = try b.dupeRange(gpa_t, 0, b.len());
        defer gpa_t.free(t);
        try t_.expectEqualStrings(src, t);
        for (0..t.len + 1) |i| {
            try t_.expectEqual(charStart(t, i), charStartBuf(b, i));
            try t_.expectEqual(wordLeft(t, i), wordLeftBuf(b, i));
            try t_.expectEqual(wordRight(t, i), wordRightBuf(b, i));
            try t_.expectEqual(matchingBracketAt(t, i), matchingBracketAtBuf(b, i));
            if (charStart(t, i) == i) {
                try t_.expectEqual(nextCluster(t, i), nextClusterBuf(b, i));
                try t_.expectEqual(prevCluster(t, i), prevClusterBuf(b, i));
            }
        }
    }
}

test "regex find selects matches and replacements fill in groups" {
    var e = try Editor.init(gpa_t, "a1 b22 c3");
    defer e.deinit(gpa_t);
    const re: SearchOpts = .{ .regex = true };
    const pat = "([a-z])(\\d+)";
    try t_.expect(try e.findInRange(gpa_t, pat, 1, false, re, null));
    try t_.expectEqual([2]usize{ 3, 6 }, e.sel());
    try t_.expect(try e.replaceOneWith(gpa_t, pat, "$2$1", re));
    try t_.expectEqualStrings("a1 22b c3", e.text());
    try t_.expect(!try e.replaceOneWith(gpa_t, pat, "$2$1", re));
    try t_.expect(try e.findInRange(gpa_t, pat, 0, true, re, null));
    try t_.expectEqual([2]usize{ 7, 9 }, e.sel());
    var spots: [2][2]usize = undefined;
    try t_.expectEqual(@as(usize, 2), try e.replaceAllInRange(gpa_t, pat, "<$2$1>", &spots, re, null));
    try t_.expectEqualStrings("<1a> 22b <3c>", e.text());
    try t_.expectEqual([2][2]usize{ .{ 0, 4 }, .{ 9, 13 } }, spots);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a1 22b c3", e.text());
    try t_.expectError(error.InvalidPattern, e.findInRange(gpa_t, "(", 0, false, re, null));
    try t_.expect(!e.find("(", 0, false, re));
    try t_.expect(e.find("\\d\\d", 0, false, re));
    try t_.expectEqual([2]usize{ 3, 5 }, e.sel());
    try t_.expectEqual(@as(usize, 0), try e.replaceAll(gpa_t, "(", "x", &.{}, re));
    try t_.expect(!try e.replaceOne(gpa_t, "(", "x", re));
    try t_.expectEqual([2]usize{ 1, 3 }, try countMatchesInRange(gpa_t, e.text(), "\\d+", 3, re, null));
    try t_.expectEqual([2]usize{ 1, 1 }, try countMatchesInRange(gpa_t, e.text(), "\\d+", 6, re, .{ 2, 6 }));
    try t_.expectEqual([2]usize{ 1, 1 }, try countMatchesInRange(gpa_t, e.text(), "22", 6, .{}, .{ 2, 6 }));
    try t_.expectEqual(@as(?Match, .{ .start = 3, .end = 5 }), try nextMatchWith(gpa_t, e.text(), "\\d+", 2, 9, re));
    try t_.expectEqual(@as(?Match, .{ .start = 3, .end = 5 }), try nextMatchWith(gpa_t, e.text(), "22", 0, 9, .{}));
    try t_.expectError(error.InvalidPattern, countMatchesInRange(gpa_t, e.text(), "[", 0, re, null));
}

test "smart case reads uppercase in any script, and regex escapes don't count" {
    try t_.expect((SearchOpts{}).sensitive("Über"));
    try t_.expect(!(SearchOpts{}).sensitive("über"));
    try t_.expect(!(SearchOpts{ .regex = true }).sensitive("\\S+\\d"));
    try t_.expect((SearchOpts{ .regex = true }).sensitive("\\SA"));
    try t_.expect((SearchOpts{ .regex = true }).sensitive("Ä"));
}

test "literal search folds case beyond ASCII" {
    const s = "Ünïcode ÜBER über";
    try t_.expectEqual(@as(?usize, 10), searchWith(s, "über", 0, false, .{}));
    try t_.expectEqual(@as(?usize, 16), searchWith(s, "über", 11, false, .{}));
    try t_.expectEqual(@as(?usize, 16), searchWith(s, "über", 0, true, .{}));
    try t_.expectEqual([2]usize{ 2, 2 }, countMatches(s, "über", s.len, .{}));
    try t_.expectEqual([2]usize{ 0, 0 }, countMatches(s, "Über", s.len, .{}));
    try t_.expectEqual([2]usize{ 2, 2 }, countMatches(s, "ÜBER", s.len, .{ .case_mode = .insensitive }));
    try t_.expectEqual(@as(?usize, 0), searchWith(s, "ÜNÏ", 0, false, .{ .case_mode = .insensitive }));
    try t_.expectEqual(@as(?usize, 16), searchWith(s, "über", 0, false, .{ .case_mode = .sensitive, .whole_word = true }));
    try t_.expectEqual(@as(?usize, 2), nextMatch(s, "NÏ", 0, s.len, .{ .case_mode = .insensitive }));
    var e = try Editor.init(gpa_t, s);
    defer e.deinit(gpa_t);
    try t_.expectEqual(@as(usize, 2), try e.replaceAll(gpa_t, "über", "x", &.{}, .{ .whole_word = true }));
    try t_.expectEqualStrings("Ünïcode x x", e.text());
}

test "replace in selection stays inside the range and keeps it selected" {
    var e = try Editor.init(gpa_t, "a a a a");
    defer e.deinit(gpa_t);
    var spots: [2][2]usize = undefined;
    try t_.expectEqual(@as(usize, 2), try e.replaceAllInRange(gpa_t, "a", "bb", &spots, .{}, .{ 2, 5 }));
    try t_.expectEqualStrings("a bb bb a", e.text());
    try t_.expectEqual([2][2]usize{ .{ 2, 4 }, .{ 5, 7 } }, spots);
    try t_.expectEqual([2]usize{ 2, 7 }, e.sel());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a a a a", e.text());
    try t_.expectEqual(@as(usize, 2), try e.replaceAllInRange(gpa_t, "a", "c", &.{}, .{ .regex = true }, .{ 0, 3 }));
    try t_.expectEqualStrings("c c a a", e.text());
    try t_.expectEqual([2]usize{ 0, 3 }, e.sel());
    try t_.expect(try e.findInRange(gpa_t, "a", 0, false, .{}, .{ 3, 7 }));
    try t_.expectEqual([2]usize{ 4, 5 }, e.sel());
    try t_.expect(!try e.findInRange(gpa_t, "a", 0, false, .{}, .{ 0, 3 }));
    try t_.expectEqual(@as(usize, 0), try e.replaceAllInRange(gpa_t, "a", "c", &.{}, .{}, .{ 0, 3 }));
}

test "several carets type, delete and undo as one step each" {
    var e = try Editor.init(gpa_t, "ab\nab\nab");
    defer e.deinit(gpa_t);
    e.select(0, 0);
    try e.addCaret(gpa_t, 3, 3);
    try e.addCaret(gpa_t, 6, 6);
    try e.addCaret(gpa_t, 6, 6);
    try t_.expectEqual(@as(usize, 3), e.caretCount());
    try e.insert(gpa_t, "x");
    try t_.expectEqualStrings("xab\nxab\nxab", e.text());
    try t_.expectEqual(Caret{ .anchor = 1, .cur = 1 }, e.caretAt(0));
    try t_.expectEqual(Caret{ .anchor = 5, .cur = 5 }, e.caretAt(1));
    try t_.expectEqual(Caret{ .anchor = 9, .cur = 9 }, e.caretAt(2));
    try e.insert(gpa_t, "y");
    try e.deleteBack(gpa_t, .char);
    try t_.expectEqualStrings("xab\nxab\nxab", e.text());
    try e.deleteForward(gpa_t, .char);
    try t_.expectEqualStrings("xb\nxb\nxb", e.text());
    try e.newline(gpa_t);
    try t_.expectEqualStrings("x\nb\nx\nb\nx\nb", e.text());
    _ = try e.undo(gpa_t);
    try t_.expect(!e.hasMulti());
    try t_.expectEqualStrings("xb\nxb\nxb", e.text());
    _ = try e.undo(gpa_t);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("xyab\nxyab\nxyab", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqual(@as(?[2]usize, .{ 0, 6 }), try e.undo(gpa_t));
    try t_.expectEqualStrings("ab\nab\nab", e.text());
    try t_.expectEqual(@as(?[2]usize, .{ 0, 9 }), try e.redo(gpa_t));
    try t_.expectEqualStrings("xab\nxab\nxab", e.text());
}

test "carets that meet merge, and select drops the others" {
    var e = try Editor.init(gpa_t, "abc\nabc");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try e.addCaret(gpa_t, 5, 5);
    e.move(.right, false);
    try t_.expectEqual(@as(usize, 2), e.cur);
    try t_.expectEqual(@as(usize, 6), e.caretAt(1).cur);
    e.move(.left, true);
    try t_.expectEqual(Caret{ .anchor = 2, .cur = 1 }, e.caretAt(0));
    try t_.expectEqual(Caret{ .anchor = 6, .cur = 5 }, e.caretAt(1));
    try e.deleteSelection(gpa_t);
    try t_.expectEqualStrings("ac\nac", e.text());
    e.move(.top, false);
    try t_.expectEqual(@as(usize, 1), e.caretCount());
    try e.addCaret(gpa_t, 0, 4);
    try t_.expectEqual(@as(usize, 1), e.caretCount());
    try t_.expectEqual([2]usize{ 0, 4 }, e.sel());
    try e.addCaret(gpa_t, 5, 5);
    e.select(1, 1);
    try t_.expect(!e.hasMulti());
}

test "vertical motion keeps each caret's column" {
    var e = try Editor.init(gpa_t, "abcd\nab\nabcd");
    defer e.deinit(gpa_t);
    e.moveTo(3, false);
    e.moveVert(1, false);
    try t_.expectEqual(@as(usize, 7), e.cur);
    e.moveVert(1, false);
    try t_.expectEqual(@as(usize, 11), e.cur);
    e.moveTo(1, false);
    try e.addCaret(gpa_t, 6, 6);
    e.moveVert(1, false);
    try t_.expectEqual(@as(usize, 6), e.cur);
    try t_.expectEqual(@as(usize, 9), e.caretAt(1).cur);
    e.moveVert(-5, true);
    try t_.expectEqual(@as(usize, 1), e.caretCount());
    try t_.expectEqual(@as(usize, 0), e.cur);
}

test "pasting one line per caret spreads them in document order" {
    var e = try Editor.init(gpa_t, "a\nb\nc");
    defer e.deinit(gpa_t);
    e.select(3, 3);
    try e.addCaret(gpa_t, 1, 1);
    try e.addCaret(gpa_t, 5, 5);
    try e.paste(gpa_t, "1\r\n2\r\n3\r\n");
    try t_.expectEqualStrings("a1\nb2\nc3", e.text());
    try e.paste(gpa_t, "z");
    try t_.expectEqualStrings("a1z\nb2z\nc3z", e.text());
    try e.paste(gpa_t, "p\nq");
    try t_.expectEqualStrings("a1zp\nq\nb2zp\nq\nc3zp\nq", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a1z\nb2z\nc3z", e.text());
}

test "column selection puts a caret on every line" {
    var e = try Editor.init(gpa_t, "abcd\nabcd\nab");
    defer e.deinit(gpa_t);
    try e.setColumnSelection(gpa_t, 0, 1, 2, 3);
    try t_.expectEqual(@as(usize, 3), e.caretCount());
    try t_.expectEqual([2]usize{ 11, 12 }, e.sel());
    try t_.expectEqual(Caret{ .anchor = 1, .cur = 3, .want = 3 }, e.caretAt(1));
    try e.deleteSelection(gpa_t);
    try t_.expectEqualStrings("ad\nad\na", e.text());
    try e.insert(gpa_t, "X");
    try t_.expectEqualStrings("aXd\naXd\naX", e.text());
    try e.setColumnSelection(gpa_t, 2, 0, 0, 0);
    try t_.expectEqual(@as(usize, 0), e.cur);
    try e.insert(gpa_t, "-");
    try t_.expectEqualStrings("-aXd\n-aXd\n-aX", e.text());
}

test "next occurrence adds carets until every match has one" {
    var e = try Editor.init(gpa_t, "foo bar foo foo");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try t_.expect(try e.addNextOccurrence(gpa_t));
    try t_.expectEqual([2]usize{ 0, 3 }, e.sel());
    try t_.expectEqual(@as(usize, 1), e.caretCount());
    try t_.expect(try e.addNextOccurrence(gpa_t));
    try t_.expect(try e.addNextOccurrence(gpa_t));
    try t_.expectEqual(@as(usize, 3), e.caretCount());
    try t_.expect(!try e.addNextOccurrence(gpa_t));
    try e.insert(gpa_t, "x");
    try t_.expectEqualStrings("x bar x x", e.text());

    var all = try Editor.init(gpa_t, "foo bar foo foo");
    defer all.deinit(gpa_t);
    all.moveTo(9, false);
    try t_.expectEqual(@as(usize, 3), try all.selectAllOccurrences(gpa_t));
    try t_.expectEqual([2]usize{ 8, 11 }, all.sel());
    try t_.expect(try all.transformCase(gpa_t, .upper));
    try t_.expectEqualStrings("FOO bar FOO FOO", all.text());
    var none = try Editor.init(gpa_t, "  ");
    defer none.deinit(gpa_t);
    try t_.expect(!try none.addNextOccurrence(gpa_t));
}

test "add caret line goes one line past the furthest caret" {
    var e = try Editor.init(gpa_t, "abc\nabc\nabc");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try t_.expect(!try e.addCaretLine(gpa_t, false));
    try t_.expect(try e.addCaretLine(gpa_t, true));
    try t_.expect(try e.addCaretLine(gpa_t, true));
    try t_.expect(!try e.addCaretLine(gpa_t, true));
    try e.insert(gpa_t, "-");
    try t_.expectEqualStrings("a-bc\na-bc\na-bc", e.text());
}

test "several carets pair, indent, outdent and comment" {
    var e = try Editor.init(gpa_t, "a\nb");
    defer e.deinit(gpa_t);
    e.moveTo(1, false);
    try e.addCaret(gpa_t, 3, 3);
    try e.typePaired(gpa_t, "(");
    try t_.expectEqualStrings("a()\nb()", e.text());
    try t_.expectEqual(@as(usize, 2), e.cur);
    try t_.expectEqual(@as(usize, 6), e.caretAt(1).cur);
    try e.typePaired(gpa_t, ")");
    try t_.expectEqualStrings("a()\nb()", e.text());
    try t_.expectEqual(@as(usize, 3), e.cur);
    e.move(.left, false);
    try t_.expect(try e.deletePair(gpa_t));
    try t_.expectEqualStrings("a\nb", e.text());
    e.move(.line_start, false);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("    a\n    b", e.text());
    try e.outdent(gpa_t);
    try t_.expectEqualStrings("a\nb", e.text());
    try t_.expectEqual(@as(usize, 0), e.cur);
    try t_.expectEqual(@as(usize, 2), e.caretAt(1).cur);
    try e.toggleComment(gpa_t, "//");
    try t_.expectEqualStrings("// a\n// b", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a\nb", e.text());
}

test "indent detection tells two, four and tab indents apart" {
    const Case = struct { src: []const u8, marks: IndentMarks, indent: []const u8, tw: u8 };
    for ([_]Case{
        .{ .src = "a\n  b\n    c\n  d\n", .marks = .{ .spaces = 2 }, .indent = "  ", .tw = 2 },
        .{ .src = "def f():\n  if x:\n    y\nz\n", .marks = .{ .spaces = 2 }, .indent = "  ", .tw = 2 },
        .{ .src = "a\n    b\n        c\n    d\n", .marks = .{ .spaces = 4 }, .indent = "    ", .tw = 4 },
        .{ .src = "a {\n\tb\n\t\tc\n  d\n", .marks = .{ .tab = true }, .indent = "\t", .tw = 4 },
        .{ .src = "a\nb\n", .marks = .{}, .indent = "    ", .tw = 4 },
    }) |c| {
        var e = try Editor.init(gpa_t, c.src);
        defer e.deinit(gpa_t);
        try t_.expectEqual(c.marks, indentMarks(e.buf));
        try t_.expectEqualStrings(c.indent, e.indent);
        try t_.expectEqual(c.tw, e.tab_width);
        try t_.expectEqual(c.marks.tab or c.marks.spaces != null, e.detected_indent);
    }
    var e = try Editor.init(gpa_t, "a\n  b");
    defer e.deinit(gpa_t);
    e.moveTo(5, false);
    try e.newline(gpa_t);
    try e.tab(gpa_t);
    try t_.expectEqualStrings("a\n  b\n    ", e.text());
    e.setIndent(true, 8);
    try t_.expectEqualStrings("\t", e.indent);
    try t_.expectEqual(@as(u8, 8), e.tab_width);
}

test "indent and line ending conversion are one undo step each" {
    var e = try Editor.init(gpa_t, "a\n    b\n        c");
    defer e.deinit(gpa_t);
    e.moveTo(16, false);
    try t_.expect(try e.convertIndent(gpa_t, true, 4));
    try t_.expectEqualStrings("a\n\tb\n\t\tc", e.text());
    try t_.expectEqual(@as(usize, 7), e.cur);
    try t_.expectEqualStrings("\t", e.indent);
    try t_.expect(!try e.convertIndent(gpa_t, true, 4));
    try t_.expect(try e.convertIndent(gpa_t, false, 2));
    try t_.expectEqualStrings("a\n  b\n    c", e.text());
    try t_.expectEqualStrings("  ", e.indent);
    try t_.expectEqual(@as(u8, 2), e.tab_width);
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a\n\tb\n\t\tc", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("a\n    b\n        c", e.text());

    var l = try Editor.init(gpa_t, "a\nb\r\nc");
    defer l.deinit(gpa_t);
    l.moveTo(1, false);
    try t_.expect(try l.convertEol(gpa_t, true));
    try t_.expectEqualStrings("a\r\nb\r\nc", l.text());
    try t_.expectEqualStrings("\r\n", l.eol);
    try t_.expectEqual(@as(usize, 1), l.cur);
    try t_.expect(!try l.convertEol(gpa_t, true));
    _ = try l.undo(gpa_t);
    try t_.expectEqualStrings("a\nb\r\nc", l.text());
    try t_.expect(try l.convertEol(gpa_t, false));
    try t_.expectEqualStrings("a\nb\nc", l.text());
    try t_.expectEqualStrings("\n", l.eol);
}

test "markdown return continues lists and quotes and ends empty items" {
    const Case = struct { src: []const u8, want: []const u8, ok: bool };
    for ([_]Case{
        .{ .src = "- item", .want = "- item\n- ", .ok = true },
        .{ .src = "  * a", .want = "  * a\n  * ", .ok = true },
        .{ .src = "3. x", .want = "3. x\n4. ", .ok = true },
        .{ .src = "9) x", .want = "9) x\n10) ", .ok = true },
        .{ .src = "- [x] done", .want = "- [x] done\n- [ ] ", .ok = true },
        .{ .src = "+ [ ] todo", .want = "+ [ ] todo\n+ [ ] ", .ok = true },
        .{ .src = "> quote", .want = "> quote\n> ", .ok = true },
        .{ .src = "> > deep", .want = "> > deep\n> > ", .ok = true },
        .{ .src = "> - a", .want = "> - a\n> - ", .ok = true },
        .{ .src = "- ", .want = "", .ok = true },
        .{ .src = "- [ ] ", .want = "", .ok = true },
        .{ .src = "> ", .want = "", .ok = true },
        .{ .src = "plain", .want = "plain", .ok = false },
        .{ .src = "-not a list", .want = "-not a list", .ok = false },
    }) |c| {
        var e = try Editor.init(gpa_t, c.src);
        defer e.deinit(gpa_t);
        e.moveTo(c.src.len, false);
        try t_.expectEqual(c.ok, try e.markdownNewline(gpa_t));
        try t_.expectEqualStrings(c.want, e.text());
        try t_.expectEqual(c.want.len, e.cur);
    }
    var mid = try Editor.init(gpa_t, "- ab");
    defer mid.deinit(gpa_t);
    mid.moveTo(3, false);
    try t_.expect(try mid.markdownNewline(gpa_t));
    try t_.expectEqualStrings("- a\n- b", mid.text());
    mid.moveTo(0, false);
    try t_.expect(!try mid.markdownNewline(gpa_t));
}

test "markdown task toggle, wrap and link paste" {
    var e = try Editor.init(gpa_t, "- [ ] a\n- [x] b\nc");
    defer e.deinit(gpa_t);
    e.select(0, 14);
    try t_.expect(try e.toggleMarkdownTask(gpa_t));
    try t_.expectEqualStrings("- [x] a\n- [ ] b\nc", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("- [ ] a\n- [x] b\nc", e.text());

    var p = try Editor.init(gpa_t, "- a\n1. b\nc");
    defer p.deinit(gpa_t);
    p.selectAll();
    try t_.expect(try p.toggleMarkdownTask(gpa_t));
    try t_.expectEqualStrings("- [ ] a\n1. [ ] b\nc", p.text());
    p.moveTo(10, false);
    try t_.expect(try p.toggleMarkdownTask(gpa_t));
    try t_.expectEqualStrings("- [ ] a\n1. [x] b\nc", p.text());

    var w = try Editor.init(gpa_t, "foo bar");
    defer w.deinit(gpa_t);
    w.moveTo(1, false);
    try t_.expect(try w.wrapSelection(gpa_t, "**", "**"));
    try t_.expectEqualStrings("**foo** bar", w.text());
    try t_.expectEqual([2]usize{ 2, 5 }, w.sel());
    try t_.expect(try w.wrapSelection(gpa_t, "**", "**"));
    try t_.expectEqualStrings("foo bar", w.text());
    try t_.expectEqual([2]usize{ 0, 3 }, w.sel());
    w.select(4, 7);
    try t_.expect(try w.wrapSelection(gpa_t, "`", "`"));
    try t_.expectEqualStrings("foo `bar`", w.text());
    w.select(4, 9);
    try t_.expect(try w.wrapSelection(gpa_t, "`", "`"));
    try t_.expectEqualStrings("foo bar", w.text());
    w.moveTo(1, false);
    try w.addCaret(gpa_t, 5, 5);
    try w.addCaret(gpa_t, 2, 2);
    try t_.expect(try w.wrapSelection(gpa_t, "_", "_"));
    try t_.expectEqualStrings("_foo_ _bar_", w.text());
    _ = try w.undo(gpa_t);
    try t_.expectEqualStrings("foo bar", w.text());

    var l = try Editor.init(gpa_t, "see docs");
    defer l.deinit(gpa_t);
    try t_.expect(!try l.pasteMarkdownLink(gpa_t, "https://x.dev/a"));
    l.select(4, 8);
    try t_.expect(!try l.pasteMarkdownLink(gpa_t, "not a url"));
    try t_.expect(!try l.pasteMarkdownLink(gpa_t, "https://a b"));
    try t_.expect(!try l.pasteMarkdownLink(gpa_t, "https://"));
    try t_.expect(try l.pasteMarkdownLink(gpa_t, "https://x.dev/a"));
    try t_.expectEqualStrings("see [docs](https://x.dev/a)", l.text());
    try t_.expectEqual(@as(usize, l.len()), l.cur);
}

test "bracket jump and expanding and shrinking the selection" {
    var e = try Editor.init(gpa_t, "x\nf(a, \"bc\")\n");
    defer e.deinit(gpa_t);
    e.moveTo(3, false);
    try t_.expect(e.jumpMatchingBracket());
    try t_.expectEqual(@as(usize, 11), e.cur);
    try t_.expect(e.jumpMatchingBracket());
    try t_.expectEqual(@as(usize, 3), e.cur);
    e.moveTo(0, false);
    try t_.expect(!e.jumpMatchingBracket());
    e.moveTo(9, false);
    const steps = [_][2]usize{ .{ 8, 10 }, .{ 7, 11 }, .{ 4, 11 }, .{ 3, 12 }, .{ 2, 12 }, .{ 2, 13 }, .{ 0, 13 } };
    for (steps) |s| {
        try t_.expect(try e.expandSelection(gpa_t));
        try t_.expectEqual(s, e.sel());
    }
    try t_.expect(!try e.expandSelection(gpa_t));
    var i = steps.len - 1;
    while (i > 0) {
        i -= 1;
        try t_.expect(e.shrinkSelection());
        try t_.expectEqual(steps[i], e.sel());
    }
    try t_.expect(e.shrinkSelection());
    try t_.expectEqual([2]usize{ 9, 9 }, e.sel());
    try t_.expect(!e.shrinkSelection());
    try t_.expect(try e.expandSelection(gpa_t));
    e.select(1, 1);
    try t_.expect(!e.shrinkSelection());
}

test "copy and cut take the whole line with nothing selected" {
    var e = try Editor.init(gpa_t, "one\ntwo\nthree");
    defer e.deinit(gpa_t);
    e.moveTo(5, false);
    const c = try e.copyText(gpa_t);
    defer gpa_t.free(c.text);
    try t_.expectEqualStrings("two\n", c.text);
    try t_.expect(c.whole_line);
    const x = try e.cutSelectionOrLine(gpa_t);
    defer gpa_t.free(x.text);
    try t_.expectEqualStrings("two\n", x.text);
    try t_.expectEqualStrings("one\nthree", e.text());
    try t_.expectEqual(@as(usize, 5), e.cur);
    const last = try e.cutSelectionOrLine(gpa_t);
    defer gpa_t.free(last.text);
    try t_.expectEqualStrings("three\n", last.text);
    try t_.expect(last.whole_line);
    try t_.expectEqualStrings("one", e.text());
    try e.pasteWholeLineAbove(gpa_t, last.text);
    try t_.expectEqualStrings("three\none", e.text());
    try t_.expectEqual(@as(usize, 7), e.cur);
    try e.pasteWholeLineAbove(gpa_t, "x");
    try t_.expectEqualStrings("three\nx\none", e.text());
    e.select(0, 2);
    const part = try e.copyText(gpa_t);
    defer gpa_t.free(part.text);
    try t_.expectEqualStrings("th", part.text);
    try t_.expect(!part.whole_line);
    const cut_part = try e.cutSelectionOrLine(gpa_t);
    defer gpa_t.free(cut_part.text);
    try t_.expectEqualStrings("ree\nx\none", e.text());

    var m = try Editor.init(gpa_t, "one\ntwo\nsix");
    defer m.deinit(gpa_t);
    m.moveTo(1, false);
    try m.addCaret(gpa_t, 4, 6);
    const mc = try m.copyText(gpa_t);
    defer gpa_t.free(mc.text);
    try t_.expectEqualStrings("one\ntw", mc.text);
    try t_.expect(!mc.whole_line);
    const mx = try m.cutSelectionOrLine(gpa_t);
    defer gpa_t.free(mx.text);
    try t_.expectEqualStrings("o\nsix", m.text());
}

test "sort, dedupe and case transforms are one undo step each" {
    var e = try Editor.init(gpa_t, "b\nA\nc\na\n");
    defer e.deinit(gpa_t);
    try t_.expect(try e.sortLines(gpa_t, .asc));
    try t_.expectEqualStrings("A\na\nb\nc\n", e.text());
    try t_.expect(!try e.sortLines(gpa_t, .asc));
    try t_.expect(try e.sortLines(gpa_t, .desc));
    try t_.expectEqualStrings("c\nb\na\nA\n", e.text());
    _ = try e.undo(gpa_t);
    try t_.expectEqualStrings("A\na\nb\nc\n", e.text());

    var ci = try Editor.init(gpa_t, "b\na\r\nC\nA");
    defer ci.deinit(gpa_t);
    try t_.expect(try ci.sortLines(gpa_t, .asc_ci));
    try t_.expectEqualStrings("a\nA\r\nb\nC", ci.text());

    var n = try Editor.init(gpa_t, "10\n9\n-2\nx\n1.5\n1.25\n007");
    defer n.deinit(gpa_t);
    try t_.expect(try n.sortLines(gpa_t, .numeric));
    try t_.expectEqualStrings("-2\n1.25\n1.5\n007\n9\n10\nx", n.text());

    var s = try Editor.init(gpa_t, "c\nb\na\nz");
    defer s.deinit(gpa_t);
    s.select(0, 5);
    try t_.expect(try s.sortLines(gpa_t, .asc));
    try t_.expectEqualStrings("a\nb\nc\nz", s.text());
    try t_.expectEqual([2]usize{ 0, 5 }, s.sel());

    var d = try Editor.init(gpa_t, "a\nb\na\nc\nb\n");
    defer d.deinit(gpa_t);
    try t_.expectEqual(@as(usize, 2), try d.dedupeLines(gpa_t));
    try t_.expectEqualStrings("a\nb\nc\n", d.text());
    try t_.expectEqual(@as(usize, 0), try d.dedupeLines(gpa_t));
    _ = try d.undo(gpa_t);
    try t_.expectEqualStrings("a\nb\na\nc\nb\n", d.text());

    var c = try Editor.init(gpa_t, "hello wörld αβγ");
    defer c.deinit(gpa_t);
    c.selectAll();
    try t_.expect(try c.transformCase(gpa_t, .upper));
    try t_.expectEqualStrings("HELLO WÖRLD ΑΒΓ", c.text());
    try t_.expect(try c.transformCase(gpa_t, .lower));
    try t_.expectEqualStrings("hello wörld αβγ", c.text());
    try t_.expect(try c.transformCase(gpa_t, .title));
    try t_.expectEqualStrings("Hello Wörld Αβγ", c.text());
    try t_.expectEqual([2]usize{ 0, c.len() }, c.sel());
    _ = try c.undo(gpa_t);
    try t_.expectEqualStrings("hello wörld αβγ", c.text());
    c.moveTo(9, false);
    try t_.expect(try c.transformCase(gpa_t, .upper));
    try t_.expectEqualStrings("hello WÖRLD αβγ", c.text());
    try t_.expectEqual(@as(usize, 9), c.cur);
    try t_.expect(!try c.transformCase(gpa_t, .upper));
    c.moveTo(1, false);
    try c.addCaret(gpa_t, 2, 2);
    try c.addCaret(gpa_t, 15, 15);
    try t_.expect(try c.transformCase(gpa_t, .title));
    try t_.expectEqualStrings("Hello WÖRLD Αβγ", c.text());
}

test "a multi-caret edit that runs out of memory leaves the text as it was" {
    var failures: usize = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var e = try Editor.init(gpa_t, "ab\nab\nab\nab");
        defer e.deinit(gpa_t);
        e.moveTo(1, false);
        for ([_]usize{ 4, 7, 10 }) |p| try e.addCaret(gpa_t, p, p);
        var failing = t_.FailingAllocator.init(gpa_t, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        e.insert(failing.allocator(), "a long replacement that makes the buffer grow its gap") catch |err| {
            try t_.expectEqual(error.OutOfMemory, err);
            try t_.expectEqualStrings("ab\nab\nab\nab", e.text());
            try t_.expectEqual(@as(usize, 0), e.buf.undos.items.len);
            for (0..e.caretCount()) |i| try t_.expect(e.caretAt(i).cur <= e.len());
            failures += 1;
            continue;
        };
        try t_.expectEqual(@as(usize, 4), e.caretCount());
        break;
    }
    try t_.expect(failures > 0);
}

test "editors sharing a buffer see each other's edits and keep their own carets" {
    var a = try Editor.init(gpa_t, "alpha\nbeta\ngamma");
    defer a.deinit(gpa_t);
    var b = Editor.initShared(a.buf);
    try t_.expect(a.isShared() and b.isShared());
    b.select(11, 16);
    a.select(6, 6);
    try a.insert(gpa_t, "new ");
    try t_.expectEqualStrings("alpha\nnew beta\ngamma", b.text());
    a.follow();
    b.follow();
    try t_.expectEqual([2]usize{ 15, 20 }, b.sel());
    try t_.expectEqual(@as(usize, 10), a.cur);
    b.select(8, 12);
    a.select(6, 14);
    try a.deleteBack(gpa_t, .char);
    b.follow();
    try t_.expectEqual([2]usize{ 6, 6 }, b.sel());
    try t_.expectEqual(@as(usize, 6), a.cur);
    _ = try b.undo(gpa_t);
    a.follow();
    try t_.expectEqualStrings("alpha\nnew beta\ngamma", a.text());
    try t_.expectEqual(@as(usize, 6), a.cur);
    b.deinit(gpa_t);
    try t_.expect(!a.isShared());
}

test "follow maps carets through a multi-caret edit without clamping early" {
    var a = try Editor.init(gpa_t, "a1\nb1\nc1\nzzzz");
    defer a.deinit(gpa_t);
    var b = Editor.initShared(a.buf);
    defer b.deinit(gpa_t);
    a.select(13, 13);
    b.select(2, 2);
    try b.addCaret(gpa_t, 5, 5);
    try b.addCaret(gpa_t, 8, 8);
    try b.deleteBack(gpa_t, .char);
    try t_.expectEqualStrings("a\nb\nc\nzzzz", b.text());
    a.follow();
    try t_.expectEqual(@as(usize, 10), a.cur);
    try t_.expectEqual(@as(usize, 10), a.anchor);
    // One undo restores all three bytes; the peer caret goes back to the end.
    _ = try b.undo(gpa_t);
    try t_.expectEqualStrings("a1\nb1\nc1\nzzzz", a.text());
    a.follow();
    try t_.expectEqual(@as(usize, 13), a.cur);
}

test "follow keeps a peer's carets on character starts after multi-byte inserts" {
    var a = try Editor.init(gpa_t, "ab\ncd\nef");
    defer a.deinit(gpa_t);
    var b = Editor.initShared(a.buf);
    defer b.deinit(gpa_t);
    a.select(3, 3);
    try a.addCaret(gpa_t, 4, 4);
    try a.addCaret(gpa_t, 8, 8);
    b.select(2, 2);
    try b.addCaret(gpa_t, 5, 5);
    try b.addCaret(gpa_t, 8, 8);
    try b.insert(gpa_t, "\xc3\xa9");
    try t_.expectEqualStrings("ab\xc3\xa9\ncd\xc3\xa9\nef\xc3\xa9", b.text());
    a.follow();
    try t_.expectEqual(@as(usize, 3), a.caretCount());
    const want = [_]usize{ 5, 6, 12 };
    for (want, 0..) |w, i| try t_.expectEqual(w, a.caretAt(i).cur);
    _ = try b.undo(gpa_t);
    a.follow();
    try t_.expectEqualStrings("ab\ncd\nef", a.text());
    const back = [_]usize{ 3, 4, 8 };
    for (back, 0..) |w, i| try t_.expectEqual(w, a.caretAt(i).cur);
}
