//! The text of one file: bytes in a gap buffer, where each line starts, and undo history.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// One change: `old` at `pos` was replaced by `new`. `seq` tells saved
/// states apart; `before` is where the caret was. Edits that share a
/// nonzero `group` came from one action, such as typing with several
/// carets, and undo together; 0 marks an edit that stands alone.
pub const Edit = struct { pos: usize, old: []u8, new: []u8, before: usize, seq: u64, group: u64 = 0 };

/// One splice as the journal keeps it: `old_len` bytes at `pos` became
/// `new_len` bytes, starting on line `line`, made by editor `author`.
pub const Change = struct { pos: usize, old_len: usize, new_len: usize, line: usize, author: u32 = 0 };

/// How many recent splices a buffer remembers for the editors sharing it.
pub const journal_len = 64;

pub const Buffer = struct {
    /// The text with unused bytes at `gap_start..gap_end`. An edit moves the
    /// gap to itself and fills or widens it, so typing in one place moves
    /// no other bytes. Read the text through `byteAt`, `line`,
    /// `rangeSlices` or `flat`, never this directly.
    raw: std.ArrayList(u8) = .empty,
    gap_start: usize = 0,
    gap_end: usize = 0,
    /// The line that holds `gap_start`.
    gap_line: usize = 0,
    /// A copy of `gap_line` while the gap splits it, so `line` can return
    /// one slice; empty otherwise.
    gap_line_buf: std.ArrayList(u8) = .empty,
    /// Where each line's first byte sits. Always starts with 0. Lines up to
    /// `gap_line` hold the text offset; later lines hold the offset in `raw`,
    /// past the gap, so an edit inside the gap's line shifts none of them.
    /// Read through `lineStart`.
    starts: std.ArrayList(u32) = .empty,
    /// UTF-16 units before each line's first byte, as NSString counts them,
    /// in step with `starts`. Empty until `unitStarts` first builds it.
    units: std.ArrayList(u32) = .empty,
    undos: std.ArrayList(Edit) = .empty,
    redos: std.ArrayList(Edit) = .empty,
    seq: u64 = 0,
    saved: u64 = 0,
    /// Counts every change to the text, undo and redo too.
    changes: u64 = 0,
    /// The first line changed since the syntax cache last looked.
    touched: usize = 0,
    /// Exclusive end of the changed lines; shifting line numbers invalidates
    /// the whole suffix instead. Both reset when the syntax cache catches up.
    touched_end: usize = 0,
    lines_shifted: bool = true,
    shift_at: usize = 0,
    line_delta: ?isize = null,
    /// Runs of non-white-space bytes, counted on first `wordCount` and then
    /// maintained at the splice boundaries; null until something asks.
    words: ?usize = null,
    /// Screen rows of each line for soft wrap, kept by the view; empty while
    /// wrap is off. An edit zeroes the lines it touches, and `wraps_from` is
    /// the first line zeroed since the view last caught up.
    wraps: std.ArrayList(u32) = .empty,
    /// Column width the cached row counts were measured at.
    wraps_cols: usize = 0,
    wraps_from: usize = std.math.maxInt(usize),
    /// Group id that `beginGroup` gives recorded edits; 0 outside a group.
    group: u64 = 0,
    /// Last group id handed out.
    groups: u64 = 0,
    /// Editors holding this buffer: `create` makes one, `retain` adds
    /// one and `release` frees the buffer when the last one lets go.
    refs: u32 = 1,
    /// The last `journal_len` splices, splice `n` at `n % journal_len`,
    /// so an editor sharing the buffer can follow another's edits.
    journal: [journal_len]Change = undefined,
    /// The editor making the edits now, for the journal; 0 for none.
    author: u32 = 0,

    /// Byte and UTF-16 line offsets must fit in u32, including EOF after a
    /// newline. `raw`, gap included, stays within it too, so offsets past
    /// the gap fit as well.
    const max_bytes: usize = std.math.maxInt(u32);
    /// Smallest widening of a full gap.
    const min_gap: usize = 4096;

    fn prospectiveLength(current: usize, removed: usize, added: usize) error{BufferTooLarge}!usize {
        const result = @addWithOverflow(current - removed, added);
        if (result[1] != 0 or result[0] > max_bytes) return error.BufferTooLarge;
        return result[0];
    }

    pub fn init(gpa: Allocator, bytes: []const u8) !Buffer {
        _ = try prospectiveLength(0, 0, bytes.len);
        return initOwned(gpa, try gpa.dupe(u8, bytes));
    }

    /// Takes unconditional ownership of `bytes` and indexes its line starts.
    /// The gap starts empty at the end.
    pub fn initOwned(gpa: Allocator, bytes: []u8) !Buffer {
        var b: Buffer = .{ .raw = .fromOwnedSlice(bytes), .gap_start = bytes.len, .gap_end = bytes.len };
        errdefer b.deinit(gpa);
        _ = try prospectiveLength(0, 0, bytes.len);
        try b.fillStarts(gpa);
        b.gap_line = b.lines() - 1;
        return b;
    }

    /// A shared buffer on the heap holding a copy of `bytes`, with one reference.
    pub fn create(gpa: Allocator, bytes: []const u8) !*Buffer {
        _ = try prospectiveLength(0, 0, bytes.len);
        return createOwned(gpa, try gpa.dupe(u8, bytes));
    }

    /// `create` that takes unconditional ownership of `bytes`.
    pub fn createOwned(gpa: Allocator, bytes: []u8) !*Buffer {
        const b = gpa.create(Buffer) catch |err| {
            gpa.free(bytes);
            return err;
        };
        errdefer gpa.destroy(b);
        b.* = try initOwned(gpa, bytes);
        return b;
    }

    /// Another holder of a `create`d buffer.
    pub fn retain(b: *Buffer) *Buffer {
        b.refs += 1;
        return b;
    }

    /// Drops one holder; the last one frees the buffer.
    pub fn release(b: *Buffer, gpa: Allocator) void {
        b.refs -= 1;
        if (b.refs == 0) {
            b.deinit(gpa);
            gpa.destroy(b);
        }
    }

    /// Splice `n` (the one that took `changes` from `n` to `n + 1`), or
    /// null once it has left the journal or hasn't happened.
    pub fn changeAt(b: *const Buffer, n: u64) ?Change {
        if (n >= b.changes or b.changes - n > journal_len) return null;
        return b.journal[@intCast(n % journal_len)];
    }

    fn fillStarts(b: *Buffer, gpa: Allocator) !void {
        const bytes = b.raw.items;
        try b.starts.ensureTotalCapacityPrecise(gpa, std.mem.count(u8, bytes, "\n") + 1);
        b.starts.appendAssumeCapacity(0);
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, bytes, pos, '\n')) |i| {
            pos = i + 1;
            b.starts.appendAssumeCapacity(@intCast(pos));
        }
    }

    pub fn deinit(b: *Buffer, gpa: Allocator) void {
        for (b.undos.items) |e| free(gpa, e);
        for (b.redos.items) |e| free(gpa, e);
        b.undos.deinit(gpa);
        b.redos.deinit(gpa);
        b.wraps.deinit(gpa);
        b.units.deinit(gpa);
        b.starts.deinit(gpa);
        b.gap_line_buf.deinit(gpa);
        b.raw.deinit(gpa);
    }

    /// Bytes of text, gap excluded.
    pub fn len(b: *const Buffer) usize {
        return b.raw.items.len - b.gapLen();
    }

    pub fn gapLen(b: *const Buffer) usize {
        return b.gap_end - b.gap_start;
    }

    pub fn byteAt(b: *const Buffer, pos: usize) u8 {
        return b.raw.items[if (pos < b.gap_start) pos else pos + b.gapLen()];
    }

    pub fn lines(b: *const Buffer) usize {
        return b.starts.items.len;
    }

    pub fn lineStart(b: *const Buffer, i: usize) usize {
        const s = b.starts.items[i];
        return if (i <= b.gap_line) s else s - b.gapLen();
    }

    /// End of line `i`, before its `\n` (and a `\r` in front of it).
    pub fn lineEnd(b: *const Buffer, i: usize) usize {
        if (i + 1 >= b.starts.items.len) return b.len();
        var e: usize = b.lineStart(i + 1) - 1;
        if (e > b.lineStart(i) and b.byteAt(e - 1) == '\r') e -= 1;
        return e;
    }

    /// Start of the next line, or the end of the text.
    pub fn lineStop(b: *const Buffer, i: usize) usize {
        return if (i + 1 < b.lines()) b.lineStart(i + 1) else b.len();
    }

    /// Line `i` without its line break. Valid until the next edit or `flat`.
    pub fn line(b: *const Buffer, i: usize) []const u8 {
        const s = b.lineStart(i);
        const e = b.lineEnd(i);
        if (e <= b.gap_start or b.gap_start == b.gap_end) return b.raw.items[s..e];
        if (s >= b.gap_start) return b.raw.items[s + b.gapLen() .. e + b.gapLen()];
        std.debug.assert(b.gap_line_buf.items.len == e - s);
        return b.gap_line_buf.items;
    }

    /// Line `i` without its line break, in the one or two pieces around the gap.
    pub fn lineSlices(b: *const Buffer, i: usize) [2][]const u8 {
        return b.rangeSlices(b.lineStart(i), b.lineEnd(i));
    }

    /// The whole text: the bytes before the gap and the bytes after it.
    pub fn slices(b: *const Buffer) [2][]const u8 {
        return .{ b.raw.items[0..b.gap_start], b.raw.items[b.gap_end..] };
    }

    /// Text `start..end` in order, split in two only where the gap falls inside it.
    pub fn rangeSlices(b: *const Buffer, start: usize, end: usize) [2][]const u8 {
        const g = b.gapLen();
        if (end <= b.gap_start) return .{ b.raw.items[start..end], &.{} };
        if (start >= b.gap_start) return .{ b.raw.items[start + g .. end + g], &.{} };
        return .{ b.raw.items[start..b.gap_start], b.raw.items[b.gap_end .. end + g] };
    }

    /// Copies text `start..end` into `dst`, which holds exactly that many bytes.
    pub fn copyRange(b: *const Buffer, start: usize, end: usize, dst: []u8) void {
        std.debug.assert(dst.len == end - start);
        const parts = b.rangeSlices(start, end);
        @memcpy(dst[0..parts[0].len], parts[0]);
        @memcpy(dst[parts[0].len..], parts[1]);
    }

    pub fn dupeRange(b: *const Buffer, gpa: Allocator, start: usize, end: usize) ![]u8 {
        const out = try gpa.alloc(u8, end - start);
        b.copyRange(start, end, out);
        return out;
    }

    /// Whether the text at `pos` reads `needle`.
    pub fn eqlRange(b: *const Buffer, pos: usize, needle: []const u8) bool {
        if (pos > b.len() or needle.len > b.len() - pos) return false;
        const parts = b.rangeSlices(pos, pos + needle.len);
        return std.mem.eql(u8, parts[0], needle[0..parts[0].len]) and
            std.mem.eql(u8, parts[1], needle[parts[0].len..]);
    }

    /// The whole text as one slice. Moves the gap to the end, which copies
    /// the bytes after it and allocates nothing. Valid until the next edit.
    pub fn flat(b: *Buffer) []const u8 {
        b.moveGap(b.len());
        b.gap_line_buf.clearRetainingCapacity();
        return b.raw.items[0..b.gap_start];
    }

    /// The line that holds byte `pos`.
    pub fn lineOf(b: *const Buffer, pos: usize) usize {
        // Stored starts ascend: text offsets up to the gap, raw offsets past it.
        return lastAtMost(b.starts.items, if (pos <= b.gap_start) pos else pos + b.gapLen());
    }

    /// UTF-16 units before each line's start, built on first call and then
    /// maintained by every edit, so VoiceOver's ranges cost one line's walk.
    pub fn unitStarts(b: *Buffer, gpa: Allocator) ![]const u32 {
        if (b.units.items.len == 0) {
            try b.units.ensureTotalCapacityPrecise(gpa, b.lines());
            var u: u32 = 0;
            b.units.appendAssumeCapacity(0);
            for (1..b.lines()) |k| {
                u += @intCast(b.utf16UnitsRange(b.lineStart(k - 1), b.lineStart(k)));
                b.units.appendAssumeCapacity(u);
            }
        }
        return b.units.items;
    }

    /// `utf16Units` over text `from..to`, read across the gap.
    pub fn utf16UnitsRange(b: *const Buffer, from: usize, to: usize) usize {
        const s = b.raw.items;
        if (b.gap_end == s.len) return utf16Units(s[0..b.gap_start], from, to);
        if (b.gap_start == b.gap_end) return utf16Units(s, from, to);
        if (from >= b.gap_start) return utf16Units(s[b.gap_end..], from - b.gap_start, to - b.gap_start);
        // A character that starts before `to` reads at most three bytes past it.
        if (to + 3 <= b.gap_start) return utf16Units(s[0..b.gap_start], from, to);
        const total = b.len();
        var n: usize = 0;
        var i = from;
        while (i < to and i < total) {
            const c = b.byteAt(i);
            if (c < 0x80) {
                n += 1;
                i += 1;
                continue;
            }
            const k = std.unicode.utf8ByteSequenceLength(c) catch 1;
            var seq: [4]u8 = undefined;
            const ok = k > 1 and i + k <= total and decodes: {
                b.copyRange(i, i + k, seq[0..k]);
                break :decodes if (std.unicode.utf8Decode(seq[0..k])) |_| true else |_| false;
            };
            n += if (ok and k == 4) 2 else 1;
            i += if (ok) k else 1;
        }
        return n;
    }

    pub fn dirty(b: *const Buffer) bool {
        return b.top() != b.saved;
    }

    pub fn markSaved(b: *Buffer) void {
        b.saved = b.top();
    }

    pub fn markUnsaved(b: *Buffer) void {
        b.saved = std.math.maxInt(u64);
    }

    fn top(b: *const Buffer) u64 {
        return if (b.undos.items.len > 0) b.undos.items[b.undos.items.len - 1].seq else 0;
    }

    /// Tags every edit recorded until `endGroup` with a fresh nonzero id and
    /// returns it. To undo the group as one step, keep calling `undo` while
    /// `undoGroup` matches the first undone edit's `group`; redo likewise.
    pub fn beginGroup(b: *Buffer) u64 {
        b.groups += 1;
        b.group = b.groups;
        return b.group;
    }

    pub fn endGroup(b: *Buffer) void {
        b.group = 0;
    }

    /// Group of the edit `undo` would restore next; 0 when none or standalone.
    pub fn undoGroup(b: *const Buffer) u64 {
        return if (b.undos.items.len > 0) b.undos.items[b.undos.items.len - 1].group else 0;
    }

    /// Group of the edit `redo` would restore next; 0 when none or standalone.
    pub fn redoGroup(b: *const Buffer) u64 {
        return if (b.redos.items.len > 0) b.redos.items[b.redos.items.len - 1].group else 0;
    }

    /// Replaces `start..end` with `new` and records it for undo. With `join`,
    /// typing or deleting next to the last edit of the same group extends it
    /// instead. `new` may borrow bytes from this buffer.
    /// Returns BufferTooLarge before allocating or changing state if indexes would overflow.
    pub fn replace(b: *Buffer, gpa: Allocator, start: usize, end: usize, new: []const u8, caret: usize, join: bool) !void {
        const new_len = try prospectiveLength(b.len(), end - start, new.len);
        if (start == end and new.len == 0) return;
        // Never extend an edit that is the saved state, or undo would step past it.
        if (join and b.undos.items.len > 0 and b.top() != b.saved and b.undoGroup() == b.group) {
            const last = &b.undos.items[b.undos.items.len - 1];
            const insert = start == end and last.old.len == 0 and start == last.pos + last.new.len;
            const prepend = new.len == 0 and last.new.len == 0 and end == last.pos;
            const append = new.len == 0 and last.new.len == 0 and start == last.pos;
            if (!insert and !prepend and !append) return b.record(gpa, start, end, new, caret, new_len);
            // Reserving storage can move a replacement borrowed from this buffer.
            const borrow = b.borrowOf(new);
            const change = try b.prepareSplice(gpa, start, end, new, new_len);
            var replacement: []const u8 = "";
            if (insert) {
                const previous_len = last.new.len;
                last.new = try grow(gpa, last.new, .{ b.reborrow(new, borrow), &.{} }, false);
                replacement = last.new[previous_len..];
            } else {
                last.old = try grow(gpa, last.old, b.rangeSlices(start, end), prepend);
                if (prepend) last.pos = start;
            }
            b.seq += 1;
            last.seq = b.seq;
            b.splice(gpa, start, end, replacement, change);
            for (b.redos.items) |r| free(gpa, r);
            b.redos.clearRetainingCapacity();
            return;
        }
        try b.record(gpa, start, end, new, caret, new_len);
    }

    fn record(b: *Buffer, gpa: Allocator, start: usize, end: usize, new: []const u8, caret: usize, new_len: usize) !void {
        const old = try b.dupeRange(gpa, start, end);
        errdefer gpa.free(old);
        const replacement = try gpa.dupe(u8, new);
        errdefer gpa.free(replacement);
        try b.undos.ensureUnusedCapacity(gpa, 1);
        const change = try b.prepareSplice(gpa, start, end, replacement, new_len);
        b.seq += 1;
        b.undos.appendAssumeCapacity(.{
            .pos = start,
            .old = old,
            .new = replacement,
            .before = caret,
            .seq = b.seq,
            .group = b.group,
        });
        b.splice(gpa, start, end, replacement, change);
        for (b.redos.items) |r| free(gpa, r);
        b.redos.clearRetainingCapacity();
    }

    /// Where a slice borrowed from this buffer sits, as an offset that
    /// survives `raw` or `gap_line_buf` moving.
    const Borrow = union(enum) { none, raw: usize, line: usize };

    fn borrowOf(b: *const Buffer, bytes: []const u8) Borrow {
        const p = @intFromPtr(bytes.ptr);
        const raw = @intFromPtr(b.raw.items.ptr);
        if (p >= raw and p < raw + b.raw.items.len) return .{ .raw = p - raw };
        const buf = @intFromPtr(b.gap_line_buf.items.ptr);
        if (p >= buf and p < buf + b.gap_line_buf.items.len) return .{ .line = p - buf };
        return .none;
    }

    fn reborrow(b: *const Buffer, bytes: []const u8, borrow: Borrow) []const u8 {
        return switch (borrow) {
            .none => bytes,
            .raw => |offset| b.raw.items[offset..][0..bytes.len],
            .line => |offset| b.gap_line_buf.items[offset..][0..bytes.len],
        };
    }

    /// Undoes the last edit and returns the restored change.
    pub fn undo(b: *Buffer, gpa: Allocator) !?Edit {
        if (b.undos.items.len == 0) return null;
        const e = b.undos.items[b.undos.items.len - 1];
        const new_len = try prospectiveLength(b.len(), e.new.len, e.old.len);
        try b.redos.ensureUnusedCapacity(gpa, 1);
        const change = try b.prepareSplice(gpa, e.pos, e.pos + e.new.len, e.old, new_len);
        _ = b.undos.pop();
        b.redos.appendAssumeCapacity(e);
        b.splice(gpa, e.pos, e.pos + e.new.len, e.old, change);
        return e;
    }

    pub fn redo(b: *Buffer, gpa: Allocator) !?Edit {
        if (b.redos.items.len == 0) return null;
        const e = b.redos.items[b.redos.items.len - 1];
        const new_len = try prospectiveLength(b.len(), e.old.len, e.new.len);
        try b.undos.ensureUnusedCapacity(gpa, 1);
        const change = try b.prepareSplice(gpa, e.pos, e.pos + e.old.len, e.new, new_len);
        _ = b.redos.pop();
        b.undos.appendAssumeCapacity(e);
        b.splice(gpa, e.pos, e.pos + e.old.len, e.new, change);
        return e;
    }

    /// `widen` is how many bytes the gap grows by before it takes `new`.
    const Splice = struct { first: usize, last: usize, added: usize, widen: usize };

    /// Reserves authoritative storage for a checked byte length without changing logical state.
    fn prepareSplice(b: *Buffer, gpa: Allocator, start: usize, end: usize, new: []const u8, new_len: usize) !Splice {
        const first = b.lineOf(start);
        const last = b.lineOf(end);
        const added = std.mem.count(u8, new, "\n");
        const line_count = b.lines() - (last - first) + added;
        // The gap swallows `start..end` and then holds `new` at its front.
        const room = b.gapLen() + (end - start);
        const want = if (room >= new.len) 0 else @min(@max(new.len - room, min_gap), max_bytes - b.raw.items.len);
        // The gap ends up after `new`; while it splits that line, `line`
        // serves a copy, which needs at most the line's new length.
        const gap_at = start + new.len;
        const from = if (std.mem.findScalarLast(u8, new, '\n')) |nl| start + nl + 1 else b.lineStart(first);
        const to = if (last + 1 < b.lines()) b.lineStart(last + 1) - 1 - end + start + new.len else new_len;
        const copy = if (from < gap_at and gap_at < to) to - from else 0;
        try b.starts.ensureTotalCapacity(gpa, line_count);
        if (b.wraps.items.len > 0) try b.wraps.ensureTotalCapacity(gpa, line_count);
        try b.raw.ensureTotalCapacity(gpa, b.raw.items.len + want);
        try b.gap_line_buf.ensureTotalCapacity(gpa, copy);
        // Spare capacity joins the gap too, so typing in one place stays cheap.
        const widen = if (want == 0) 0 else @min(b.raw.capacity, max_bytes) - b.raw.items.len;
        return .{ .first = first, .last = last, .added = added, .widen = widen };
    }

    /// Commits a prepared edit; only the disposable UTF-16 cache can allocate.
    fn splice(b: *Buffer, gpa: Allocator, start: usize, end: usize, new: []const u8, change: Splice) void {
        const first = change.first;
        const last = change.last;
        const old_lines = last - first;
        const new_lines = change.added;
        const removed_words = if (b.words != null) b.wordStartsRange(start, @min(end + 1, b.len())) else 0;
        // Bring the gap into `start..end`, let it swallow those bytes, and
        // write `new` at its front. Bytes past `end` stay where they are.
        if (b.gap_start < start) b.moveGap(start) else if (b.gap_start > end) b.moveGap(end);
        if (change.widen > 0) b.widenGap(change.widen);
        b.gap_end += end - b.gap_start;
        @memcpy(b.raw.items[start..][0..new.len], new);
        b.gap_start = start + new.len;
        if (b.words) |*w| w.* = w.* - removed_words + b.wordStartsRange(start, @min(start + new.len + 1, b.len()));
        b.journal[@intCast(b.changes % journal_len)] = .{ .pos = start, .old_len = end - start, .new_len = new.len, .line = first, .author = b.author };
        b.changes += 1;

        // Lines up to `first` keep their text offsets and lines past `last`
        // keep their raw offsets; only the edited lines' starts change.
        if (new_lines > old_lines) {
            _ = b.starts.addManyAtAssumeCapacity(first + 1, new_lines - old_lines);
        } else if (old_lines > new_lines) {
            b.starts.replaceRangeAssumeCapacity(first + 1, old_lines - new_lines, &.{});
        }
        var row = first + 1;
        for (new, 0..) |c, i| if (c == '\n') {
            b.starts.items[row] = @intCast(start + i + 1);
            row += 1;
        };
        b.gap_line = first + new_lines;
        b.copyGapLine();
        if (b.wraps.items.len > 0) {
            if (new_lines > old_lines) {
                _ = b.wraps.addManyAtAssumeCapacity(first + 1, new_lines - old_lines);
            } else if (old_lines > new_lines) {
                b.wraps.replaceRangeAssumeCapacity(first + 1, old_lines - new_lines, &.{});
            }
            @memset(b.wraps.items[first .. first + new_lines + 1], 0);
            b.wraps_from = @min(b.wraps_from, first);
        }

        if (b.units.items.len > 0) b.spliceUnits(gpa, first, last, new_lines);
        const prev_end = b.touched_end;
        b.touched = @min(b.touched, first);
        b.touched_end = @max(b.touched_end, first + new_lines + 1);
        if (old_lines != new_lines) {
            const d_lines: isize = @as(isize, @intCast(new_lines)) - @as(isize, @intCast(old_lines));
            if (!b.lines_shifted) {
                b.lines_shifted = true;
                b.shift_at = first;
                b.line_delta = if (prev_end > first + 1) null else d_lines;
            } else {
                b.line_delta = null;
            }
        } else if (b.lines_shifted and first <= b.shift_at) {
            b.line_delta = null;
        }
    }

    /// Moves the gap to text offset `pos`, copying only the bytes between,
    /// and converts the starts of the lines it passes.
    fn moveGap(b: *Buffer, pos: usize) void {
        const g = b.gapLen();
        const to_line = b.lineOf(pos);
        if (pos < b.gap_start) {
            const n = b.gap_start - pos;
            @memmove(b.raw.items[b.gap_end - n .. b.gap_end], b.raw.items[pos..b.gap_start]);
            for (b.starts.items[to_line + 1 .. b.gap_line + 1]) |*s| s.* += @intCast(g);
            b.gap_end -= n;
        } else if (pos > b.gap_start) {
            const n = pos - b.gap_start;
            @memmove(b.raw.items[b.gap_start..][0..n], b.raw.items[b.gap_end..][0..n]);
            for (b.starts.items[b.gap_line + 1 .. to_line + 1]) |*s| s.* -= @intCast(g);
            b.gap_end += n;
        }
        b.gap_start = pos;
        b.gap_line = to_line;
    }

    /// Grows the gap by `n` bytes of reserved capacity, shifting the text after it.
    fn widenGap(b: *Buffer, n: usize) void {
        const tail = b.raw.items.len - b.gap_end;
        _ = b.raw.addManyAsSliceAssumeCapacity(n);
        @memmove(b.raw.items[b.gap_end + n ..][0..tail], b.raw.items[b.gap_end..][0..tail]);
        b.gap_end += n;
        for (b.starts.items[b.gap_line + 1 ..]) |*s| s.* += @intCast(n);
    }

    /// Refills `gap_line_buf` for the current gap into reserved capacity.
    fn copyGapLine(b: *Buffer) void {
        b.gap_line_buf.clearRetainingCapacity();
        if (b.gap_start == b.gap_end) return;
        const s = b.lineStart(b.gap_line);
        const e = b.lineEnd(b.gap_line);
        if (b.gap_start <= s or b.gap_start >= e) return;
        b.gap_line_buf.appendSliceAssumeCapacity(b.raw.items[s..b.gap_start]);
        b.gap_line_buf.appendSliceAssumeCapacity(b.raw.items[b.gap_end .. e + b.gapLen()]);
    }

    /// Recounts the edited lines' units and shifts the lines after them.
    /// Runs after `starts` is up to date; a failed grow drops the table.
    fn spliceUnits(b: *Buffer, gpa: Allocator, first: usize, last: usize, added: usize) void {
        b.units.replaceRange(gpa, first + 1, last - first, b.starts.items[first + 1 .. first + 1 + added]) catch {
            b.units.clearAndFree(gpa);
            return;
        };
        const u = b.units.items;
        const stop = first + 1 + added;
        for (first + 1..@min(stop + 1, u.len)) |k| {
            const n: u32 = @intCast(b.utf16UnitsRange(b.lineStart(k - 1), b.lineStart(k)));
            if (k == stop) {
                const delta = @as(i64, u[k - 1] + n) - u[k];
                for (u[stop..]) |*x| x.* = @intCast(@as(i64, x.*) + delta);
            } else u[k] = u[k - 1] + n;
        }
    }

    pub fn wordCount(b: *Buffer) usize {
        if (b.words == null) b.words = b.wordStartsRange(0, b.len());
        return b.words.?;
    }

    /// Word starts whose byte lies in text `start..end`, including boundary context.
    fn wordStartsRange(b: *const Buffer, start: usize, end: usize) usize {
        if (start >= end) return 0;
        var prev_white = start == 0 or std.ascii.isWhitespace(b.byteAt(start - 1));
        var n: usize = 0;
        for (b.rangeSlices(start, end)) |part| for (part) |c| {
            const white = std.ascii.isWhitespace(c);
            n += @intFromBool(!white and prev_white);
            prev_white = white;
        };
        return n;
    }

    fn free(gpa: Allocator, e: Edit) void {
        gpa.free(e.old);
        gpa.free(e.new);
    }
};

/// Index of the last sorted entry at or before `pos`; `v` starts with zero.
pub fn lastAtMost(v: []const u32, pos: usize) usize {
    var lo: usize = 0;
    var hi: usize = v.len;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (v[mid] <= pos) lo = mid else hi = mid;
    }
    return lo;
}

/// UTF-16 units in `s[from..to]`, both at character starts, as NSString
/// counts them; each bad byte is one U+FFFD, as `editor.decode` reads it.
pub fn utf16Units(s: []const u8, from: usize, to: usize) usize {
    var n: usize = 0;
    var i = from;
    while (i < to and i < s.len) {
        if (s[i] < 0x80) {
            n += 1;
            i += 1;
            continue;
        }
        const k = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const ok = k > 1 and i + k <= s.len and if (std.unicode.utf8Decode(s[i .. i + k])) |_| true else |_| false;
        n += if (ok and k == 4) 2 else 1;
        i += if (ok) k else 1;
    }
    return n;
}

/// Extends `old` with `parts` in order, preserving it across reallocations.
fn grow(gpa: Allocator, old: []u8, parts: [2][]const u8, prepend: bool) ![]u8 {
    const n = parts[0].len + parts[1].len;
    const out = try gpa.realloc(old, old.len + n);
    if (prepend) @memmove(out[n..], out[0..old.len]);
    const dst = if (prepend) out[0..n] else out[old.len..];
    @memcpy(dst[0..parts[0].len], parts[0]);
    @memcpy(dst[parts[0].len..], parts[1]);
    return out;
}

const t = std.testing;

/// The text as one owned slice, read without moving the gap.
fn textOf(b: *const Buffer) ![]u8 {
    return b.dupeRange(t.allocator, 0, b.len());
}

fn expectText(b: *const Buffer, want: []const u8) !void {
    const got = try textOf(b);
    defer t.allocator.free(got);
    try t.expectEqualStrings(want, got);
}

/// Checks line starts, the gap's bookkeeping, and every line read against the text.
fn expectStarts(b: *const Buffer) !void {
    const text = try textOf(b);
    defer t.allocator.free(text);
    var want: std.ArrayList(u32) = .empty;
    defer want.deinit(t.allocator);
    try want.append(t.allocator, 0);
    for (text, 0..) |c, i| if (c == '\n') try want.append(t.allocator, @intCast(i + 1));
    try t.expectEqual(want.items.len, b.lines());
    for (want.items, 0..) |s, i| try t.expectEqual(@as(usize, s), b.lineStart(i));
    try t.expect(b.gap_start <= b.gap_end and b.gap_end <= b.raw.items.len);
    try t.expect(b.raw.items.len <= Buffer.max_bytes);
    try t.expectEqual(lastAtMost(want.items, b.gap_start), b.gap_line);
    for (0..text.len + 1) |pos| try t.expectEqual(lastAtMost(want.items, pos), b.lineOf(pos));
    var split = false;
    for (0..b.lines()) |i| {
        const s = b.lineStart(i);
        const e = b.lineEnd(i);
        try t.expectEqualStrings(text[s..e], b.line(i));
        const parts = b.lineSlices(i);
        try t.expectEqual(e - s, parts[0].len + parts[1].len);
        try t.expect(b.eqlRange(s, text[s..e]));
        try t.expectEqual(if (i + 1 < b.lines()) want.items[i + 1] else text.len, b.lineStop(i));
        if (b.gapLen() > 0 and s < b.gap_start and b.gap_start < e) split = true;
    }
    if (!split) try t.expectEqual(@as(usize, 0), b.gap_line_buf.items.len);
    const parts = b.slices();
    try t.expectEqual(text.len, parts[0].len + parts[1].len);
}

fn countWords(text: []const u8) usize {
    var words = std.mem.tokenizeAny(u8, text, " \t\n\r\x0b\x0c");
    var count: usize = 0;
    while (words.next() != null) count += 1;
    return count;
}

/// Leaves the text in place with no gap and exact capacity, as `init` does.
fn dropGap(b: *Buffer) !void {
    _ = b.flat();
    b.raw.items.len = b.gap_start;
    b.gap_end = b.gap_start;
    b.raw = .fromOwnedSlice(try b.raw.toOwnedSlice(t.allocator));
}

test "initial text and line starts have exact capacity" {
    for ([_][]const u8{ "", "one", "\n", "one\ntwo\n", "one\r\n\r\ntwo" }) |bytes| {
        var b = try Buffer.init(t.allocator, bytes);
        defer b.deinit(t.allocator);
        try expectText(&b, bytes);
        try t.expectEqual(bytes.len, b.raw.capacity);
        try t.expectEqual(@as(usize, 0), b.gapLen());
        try t.expectEqual(bytes.len, b.gap_start);
        try t.expectEqual(b.lines() - 1, b.gap_line);
        try t.expectEqual(std.mem.count(u8, bytes, "\n") + 1, b.starts.capacity);
        try expectStarts(&b);
    }
}

test "line starts stay right through random edits, undo and redo" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var b = try Buffer.init(t.allocator, "one\ntwo\n\nthree\r\nfour");
    defer b.deinit(t.allocator);
    try b.wraps.appendNTimes(t.allocator, 1, b.lines());
    const pieces = [_][]const u8{ "", "x", "\n", "a\nb", "\n\n", "long piece\nwith\nlines\n" };
    for (0..400) |_| {
        const n = b.len();
        const s = r.uintAtMost(usize, n);
        const e = s + r.uintAtMost(usize, @min(n - s, 6));
        switch (r.uintLessThan(u8, 4)) {
            0 => _ = try b.undo(t.allocator),
            1 => _ = try b.redo(t.allocator),
            else => try b.replace(t.allocator, s, e, pieces[r.uintLessThan(usize, pieces.len)], s, r.boolean()),
        }
        try expectStarts(&b);
        const text = try textOf(&b);
        defer t.allocator.free(text);
        try t.expectEqual(countWords(text), b.wordCount());
        try t.expectEqual(b.lines(), b.wraps.items.len);
    }
}

test "UTF-16 line offsets match a fresh count through random edits, undo and redo" {
    try t.expectEqual(@as(usize, 8), utf16Units("a\xc3\xa9\xf0\x9f\x98\x80\xff\xe2\x82\n", 0, 11));
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var b = try Buffer.init(t.allocator, "one\nt\xc3\xa9o\n\n\xf0\x9f\x98\x80\r\nfour");
    defer b.deinit(t.allocator);
    _ = try b.unitStarts(t.allocator);
    const pieces = [_][]const u8{ "", "x", "\n", "\xc3\xa9", "\xf0\x9f\x98\x80\n", "\xff", "a\n\xe2\x82\xacb\n" };
    for (0..600) |_| {
        const n = b.len();
        const s = r.uintAtMost(usize, n);
        const e = s + r.uintAtMost(usize, @min(n - s, 6));
        switch (r.uintLessThan(u8, 4)) {
            0 => _ = try b.undo(t.allocator),
            1 => _ = try b.redo(t.allocator),
            else => try b.replace(t.allocator, s, e, pieces[r.uintLessThan(usize, pieces.len)], s, r.boolean()),
        }
        const text = try textOf(&b);
        defer t.allocator.free(text);
        var fresh = try Buffer.init(t.allocator, text);
        defer fresh.deinit(t.allocator);
        try t.expectEqualSlices(u32, try fresh.unitStarts(t.allocator), b.units.items);
        var from: usize = 0;
        while (from <= text.len) : (from += 5) {
            try t.expectEqual(utf16Units(text, from, text.len), b.utf16UnitsRange(from, text.len));
        }
    }
}

test "UTF-16 counts read characters split by the gap" {
    // Put the gap inside each byte of a four-byte character and a bad sequence.
    const text = "a\xf0\x9f\x98\x80b\xe2\x82c\n\xc3\xa9";
    for (0..text.len + 1) |at| {
        var b = try Buffer.init(t.allocator, text);
        defer b.deinit(t.allocator);
        try b.replace(t.allocator, at, at, "Q", at, false);
        try b.replace(t.allocator, at, at + 1, "", at, false);
        try t.expectEqual(at, b.gap_start);
        try t.expect(b.gapLen() > 0);
        for (0..text.len + 1) |from| for (from..text.len + 1) |to| {
            try t.expectEqual(utf16Units(text, from, to), b.utf16UnitsRange(from, to));
        };
        var fresh = try Buffer.init(t.allocator, text);
        defer fresh.deinit(t.allocator);
        try t.expectEqualSlices(u32, try fresh.unitStarts(t.allocator), try b.unitStarts(t.allocator));
    }
}

test "undo walks typing back to the saved text and clears dirty" {
    var b = try Buffer.init(t.allocator, "hi");
    defer b.deinit(t.allocator);
    try b.replace(t.allocator, 2, 2, "!", 2, false);
    b.markSaved();
    for (" there", 3..) |c, i| try b.replace(t.allocator, i, i, &.{c}, i, true);
    try t.expect(b.dirty());
    try t.expectEqual(@as(usize, 3), (try b.undo(t.allocator)).?.before);
    try expectText(&b, "hi!");
    try t.expect(!b.dirty());
    _ = try b.redo(t.allocator);
    try expectText(&b, "hi! there");
    try t.expect(b.dirty());
}

test "joining an edit after a save still leaves the buffer dirty" {
    var b = try Buffer.init(t.allocator, "");
    defer b.deinit(t.allocator);
    try b.replace(t.allocator, 0, 0, "a", 0, true);
    b.markSaved();
    try b.replace(t.allocator, 1, 1, "b", 1, true);
    try t.expect(b.dirty());
}

test "lineEnd stops before a CRLF" {
    var b = try Buffer.init(t.allocator, "ab\r\ncd");
    defer b.deinit(t.allocator);
    try t.expectEqualStrings("ab", b.line(0));
    try t.expectEqualStrings("cd", b.line(1));
    try t.expectEqual(@as(usize, 4), b.lineStop(0));
    try t.expectEqual(@as(usize, 6), b.lineStop(1));
}

test "joined typing and both deletion directions undo and redo whole runs" {
    for (0..3) |mode| {
        var b = try Buffer.init(t.allocator, if (mode == 0) "" else "abcdef");
        defer b.deinit(t.allocator);
        for (0..6) |i| {
            if (mode == 0) {
                try b.replace(t.allocator, i, i, "abcdef"[i .. i + 1], i, true);
            } else {
                const start = if (mode == 1) 5 - i else 0;
                try b.replace(t.allocator, start, start + 1, "", start + 1, true);
            }
        }
        try expectText(&b, if (mode == 0) "abcdef" else "");
        _ = try b.undo(t.allocator);
        try expectText(&b, if (mode == 0) "" else "abcdef");
        _ = try b.redo(t.allocator);
        try expectText(&b, if (mode == 0) "abcdef" else "");
    }
}

test "word count tracks splitting and joining words at either boundary" {
    var b = try Buffer.init(t.allocator, "one two");
    defer b.deinit(t.allocator);
    try t.expectEqual(@as(usize, 2), b.wordCount());
    try b.replace(t.allocator, 3, 4, "", 3, false);
    try t.expectEqual(@as(?usize, 1), b.words);
    try b.replace(t.allocator, 2, 2, "\t", 2, false);
    try t.expectEqual(@as(?usize, 2), b.words);
    try b.replace(t.allocator, 0, b.len(), "", 0, false);
    try t.expectEqual(@as(?usize, 0), b.words);
    _ = try b.undo(t.allocator);
    try t.expectEqual(@as(?usize, 2), b.words);
    _ = try b.redo(t.allocator);
    try t.expectEqual(@as(?usize, 0), b.words);
}

test "initOwned takes ownership of bytes and builds exact line starts" {
    for ([_][]const u8{ "", "one", "\n", "one\ntwo\n", "one\r\n\r\ntwo" }) |src| {
        const owned = try t.allocator.dupe(u8, src);
        var b = try Buffer.initOwned(t.allocator, owned);
        defer b.deinit(t.allocator);
        try expectText(&b, src);
        try t.expectEqual(src.len, b.raw.capacity);
        try t.expectEqual(std.mem.count(u8, src, "\n") + 1, b.starts.capacity);
        try expectStarts(&b);
    }
}

test "line_delta tracks single Return, Backspace line join, and stacked Returns" {
    var b = try Buffer.init(t.allocator, "one\ntwo\nthree");
    defer b.deinit(t.allocator);
    // Reset initial sync state as syntax sync does.
    b.touched = std.math.maxInt(usize);
    b.touched_end = 0;
    b.lines_shifted = false;
    b.line_delta = null;

    // Single Return at end of line 0.
    try b.replace(t.allocator, 3, 3, "\n", 3, false);
    try t.expect(b.lines_shifted);
    try t.expectEqual(@as(usize, 0), b.shift_at);
    try t.expectEqual(@as(?isize, 1), b.line_delta);

    // Same-line edit after shift_at keeps line_delta; at or before clears it.
    try b.replace(t.allocator, 5, 5, "x", 5, false);
    try t.expectEqual(@as(?isize, 1), b.line_delta);
    try b.replace(t.allocator, 0, 0, "y", 0, false);
    try t.expectEqual(@as(?isize, null), b.line_delta);

    // Reset and test Backspace line join.
    b.touched = std.math.maxInt(usize);
    b.touched_end = 0;
    b.lines_shifted = false;
    b.line_delta = null;
    try b.replace(t.allocator, 4, 5, "", 5, false);
    try t.expect(b.lines_shifted);
    try t.expectEqual(@as(usize, 0), b.shift_at);
    try t.expectEqual(@as(?isize, -1), b.line_delta);

    // Reset and test two stacked Returns.
    b.touched = std.math.maxInt(usize);
    b.touched_end = 0;
    b.lines_shifted = false;
    b.line_delta = null;
    try b.replace(t.allocator, 4, 4, "\n", 4, false);
    try t.expectEqual(@as(?isize, 1), b.line_delta);
    try b.replace(t.allocator, 5, 5, "\n", 5, false);
    try t.expect(b.lines_shifted);
    try t.expectEqual(@as(?isize, null), b.line_delta);
}

const AtomicPath = enum { record, fallback, typing, backward, forward, undo, redo, midline };
const atomic_text = "alpha\nbeta\ngamma\ndelta\nepsilon\nzeta\neta\ntheta\niota\nkappa\nlambda\nmu\nnu\nxi\nomicron\n";

fn atomicFixture(path: AtomicPath, caches: bool) !Buffer {
    var b = try Buffer.init(t.allocator, if (path == .undo) atomic_text else "one\ntwo\nthree");
    errdefer b.deinit(t.allocator);
    switch (path) {
        .record, .fallback, .typing => {
            try b.replace(t.allocator, 0, 0, "x", 0, false);
            try b.replace(t.allocator, b.len(), b.len(), "!", b.len(), false);
            _ = try b.undo(t.allocator);
        },
        .backward => try b.replace(t.allocator, b.len() - 1, b.len(), "", b.len(), false),
        .forward => try b.replace(t.allocator, 0, 1, "", 0, false),
        .undo => try b.replace(t.allocator, 0, b.len(), "x", 0, false),
        .redo => {
            try b.replace(t.allocator, 0, b.len(), atomic_text, 0, false);
            _ = try b.undo(t.allocator);
        },
        .midline => {},
    }
    switch (path) {
        .fallback, .typing, .backward, .forward => {},
        else => b.markSaved(),
    }
    if (caches) {
        _ = try b.unitStarts(t.allocator);
        try b.wraps.appendNTimes(t.allocator, 2, b.lines());
        b.wraps_cols = 80;
    }
    _ = b.wordCount();
    b.touched = std.math.maxInt(usize);
    b.touched_end = 0;
    b.lines_shifted = false;
    b.shift_at = 0;
    b.line_delta = null;
    b.wraps_from = std.math.maxInt(usize);
    // Force every growth path, the gap and history transfers included, to reserve storage.
    try dropGap(&b);
    inline for (.{ "gap_line_buf", "starts", "units", "wraps", "undos", "redos" }) |field| {
        const list = &@field(b, field);
        list.* = .fromOwnedSlice(try list.toOwnedSlice(t.allocator));
    }
    return b;
}

fn atomicOperation(b: *Buffer, gpa: Allocator, path: AtomicPath) !void {
    // Enter coalescing, then reject the nonempty replacement as a joined edit.
    if (path == .fallback) try t.expect(b.undos.items.len > 0 and b.dirty());
    switch (path) {
        .record, .fallback => try b.replace(gpa, 1, 2, atomic_text, 2, path == .fallback),
        .typing => try b.replace(gpa, 1, 1, atomic_text, 1, true),
        .backward, .forward => try b.replace(gpa, 0, b.len(), "", b.len(), true),
        .undo => _ = try b.undo(gpa),
        .redo => _ = try b.redo(gpa),
        // Leaves the gap inside "tabco", so `line` needs its copy.
        .midline => try b.replace(gpa, 5, 6, "abc", 5, false),
    }
}

fn expectBufferState(want: *const Buffer, got: *const Buffer) !void {
    const want_text = try textOf(want);
    defer t.allocator.free(want_text);
    const got_text = try textOf(got);
    defer t.allocator.free(got_text);
    try t.expectEqualStrings(want_text, got_text);
    inline for (.{ "starts", "units", "wraps" }) |field| {
        try t.expectEqualSlices(u32, @field(want, field).items, @field(got, field).items);
    }
    try t.expectEqualStrings(want.gap_line_buf.items, got.gap_line_buf.items);
    inline for (.{ "undos", "redos" }) |field| {
        const expected = @field(want, field).items;
        const actual = @field(got, field).items;
        try t.expectEqual(expected.len, actual.len);
        for (expected, actual) |a, b| {
            try t.expectEqual(a.pos, b.pos);
            try t.expectEqualStrings(a.old, b.old);
            try t.expectEqualStrings(a.new, b.new);
            try t.expectEqual(a.before, b.before);
            try t.expectEqual(a.seq, b.seq);
            try t.expectEqual(a.group, b.group);
        }
    }
    inline for (.{
        "seq",      "saved",      "changes", "touched",    "touched_end", "lines_shifted",
        "shift_at", "line_delta", "words",   "wraps_cols", "wraps_from",  "gap_start",
        "gap_end",  "gap_line",   "group",   "groups",
    }) |field| {
        try t.expectEqual(@field(want, field), @field(got, field));
    }
    try t.expectEqual(want.raw.items.len, got.raw.items.len);
    try t.expectEqual(want.dirty(), got.dirty());
}

test "buffer allocation failures leave edits and history atomic" {
    for ([_]AtomicPath{ .record, .fallback, .typing, .backward, .forward, .undo, .redo, .midline }) |path| {
        for ([_]bool{ false, true }) |caches| {
            var before = try atomicFixture(path, caches);
            defer before.deinit(t.allocator);
            var after = try atomicFixture(path, caches);
            defer after.deinit(t.allocator);
            try atomicOperation(&after, t.allocator, path);
            try expectStarts(&after);
            if (path == .midline) try t.expectEqual(@as(usize, 5), after.gap_line_buf.items.len);
            var failures: usize = 0;
            var discarded_units = false;
            var fail_index: usize = 0;
            while (true) : (fail_index += 1) {
                var b = try atomicFixture(path, caches);
                defer b.deinit(t.allocator);
                var failing = t.FailingAllocator.init(t.allocator, .{
                    .fail_index = fail_index,
                    .resize_fail_index = 0,
                });
                atomicOperation(&b, failing.allocator(), path) catch |err| {
                    try t.expectEqual(error.OutOfMemory, err);
                    try t.expect(failing.has_induced_failure);
                    try expectBufferState(&before, &b);
                    try expectStarts(&b);
                    failures += 1;
                    continue;
                };
                if (failing.has_induced_failure) {
                    // A failed UTF-16 cache grow must not fail the committed edit.
                    try t.expect(caches);
                    try t.expectEqual(@as(usize, 0), b.units.items.len);
                    _ = try b.unitStarts(t.allocator);
                    discarded_units = true;
                }
                try expectBufferState(&after, &b);
                if (!failing.has_induced_failure) break;
            }
            try t.expect(failures > 0);
            const units_grow = path != .backward and path != .forward and path != .midline;
            if (caches and units_grow) try t.expect(discarded_units);
        }
    }
}

test "joined edit after undo discards the abandoned redo branch" {
    var b = try atomicFixture(.typing, false);
    defer b.deinit(t.allocator);
    try t.expectEqual(@as(usize, 1), b.redos.items.len);
    try b.replace(t.allocator, 1, 1, "y", 1, true);
    try t.expectEqual(@as(usize, 0), b.redos.items.len);
    try t.expectEqual(@as(usize, 1), b.undos.items.len);
    try t.expect((try b.redo(t.allocator)) == null);
    _ = try b.undo(t.allocator);
    try expectText(&b, "one\ntwo\nthree");
    try t.expect(!b.dirty());
    _ = try b.redo(t.allocator);
    try expectText(&b, "xyone\ntwo\nthree");
    try t.expect(b.dirty());
}

test "joined typing can borrow replacement bytes from the buffer" {
    var b = try Buffer.init(t.allocator, "ab");
    defer b.deinit(t.allocator);
    try b.replace(t.allocator, 0, 0, "x", 0, true);
    try dropGap(&b);
    var relocating = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
    try b.replace(relocating.allocator(), 1, 1, b.flat(), 1, true);
    try expectText(&b, "xxabab");
    try expectStarts(&b);
    _ = try b.undo(t.allocator);
    try expectText(&b, "ab");
}

test "replacements can borrow the line the gap splits" {
    for ([_]bool{ true, false }) |join| {
        var b = try Buffer.init(t.allocator, "hello world\nnext");
        defer b.deinit(t.allocator);
        try b.replace(t.allocator, 5, 5, ",", 5, true);
        try t.expect(b.line(0).ptr == b.gap_line_buf.items.ptr);
        b.gap_line_buf = .fromOwnedSlice(try b.gap_line_buf.toOwnedSlice(t.allocator));
        var relocating = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0 });
        try b.replace(relocating.allocator(), 6, 6, b.line(0), 6, join);
        try expectText(&b, "hello,hello, world world\nnext");
        try expectStarts(&b);
        try t.expectEqual(@as(usize, if (join) 1 else 2), b.undos.items.len);
        // A borrowed line also works as a whole-text replacement.
        try b.replace(t.allocator, 0, b.len(), b.line(1), 0, false);
        try expectText(&b, "next");
        while (try b.undo(t.allocator) != null) {}
        try expectText(&b, "hello world\nnext");
    }
}

test "typing at the front of a large text leaves the text behind the gap in place" {
    const text = try t.allocator.alloc(u8, 1 << 20);
    defer t.allocator.free(text);
    for (text, 0..) |*c, i| c.* = if (i % 64 == 63) '\n' else 'a' + @as(u8, @intCast(i % 26));
    var b = try Buffer.init(t.allocator, text);
    defer b.deinit(t.allocator);
    try b.replace(t.allocator, 0, 0, "x", 0, true);
    const raw_len = b.raw.items.len;
    const raw_ptr = b.raw.items.ptr;
    const tail_starts = try t.allocator.dupe(u32, b.starts.items[1..]);
    defer t.allocator.free(tail_starts);
    const changes = b.changes;
    for (1..10_000) |i| {
        try b.replace(t.allocator, i, i, "y", i, true);
        try t.expectEqual(i + 1, b.gap_start);
        try t.expectEqual(@as(usize, 0), b.gap_line);
    }
    // No byte past the gap moved, and no stored start past its line shifted.
    try t.expectEqual(raw_len, b.raw.items.len);
    try t.expectEqual(raw_ptr, b.raw.items.ptr);
    try t.expectEqualSlices(u32, tail_starts, b.starts.items[1..]);
    try t.expectEqualStrings(text[text.len - 64 ..], b.raw.items[raw_len - 64 ..]);
    try t.expectEqual(changes + 9_999, b.changes);
    try t.expectEqual(@as(usize, 1), b.undos.items.len);
    try t.expectEqual(@as(usize, 64 + 10_000), b.lineStart(1));
    const first = b.line(0);
    try t.expectEqual(@as(usize, 63 + 10_000), first.len);
    try t.expectEqual(@as(u8, 'x'), first[0]);
    try t.expect(std.mem.allEqual(u8, first[1..10_000], 'y'));
    try t.expectEqualStrings(text[0..63], first[10_000..]);
    try t.expectEqualStrings(text[64..127], b.line(1));
    try t.expect(b.eqlRange(10_000 + text.len - 64, text[text.len - 64 ..]));
    _ = try b.undo(t.allocator);
    try t.expectEqualStrings(text, b.flat());
}

test "line reads exact bytes wherever the gap sits" {
    const text = "ab\r\ncd\n\r\n\nlast\r";
    for (0..text.len + 1) |at| {
        var b = try Buffer.init(t.allocator, text);
        defer b.deinit(t.allocator);
        // Insert and delete a byte at `at`, leaving an open gap there.
        try b.replace(t.allocator, at, at, "Q", at, false);
        try b.replace(t.allocator, at, at + 1, "", at, false);
        try t.expectEqual(at, b.gap_start);
        try t.expect(b.gapLen() > 0);
        try expectText(&b, text);
        try expectStarts(&b);
        try t.expectEqualStrings("ab", b.line(0));
        try t.expectEqualStrings("cd", b.line(1));
        try t.expectEqualStrings("", b.line(2));
        try t.expectEqualStrings("", b.line(3));
        try t.expectEqualStrings("last\r", b.line(4));
        try t.expectEqual(@as(usize, 4), b.lineStop(0));
    }
}

test "flat returns the exact text and keeps lines consistent" {
    var b = try Buffer.init(t.allocator, "one\ntwo\r\nthree");
    defer b.deinit(t.allocator);
    try b.replace(t.allocator, 5, 5, "X\nY", 5, false);
    try b.replace(t.allocator, 1, 2, "", 1, false);
    try t.expect(b.gap_start < b.len());
    const starts_before = try t.allocator.alloc(usize, b.lines());
    defer t.allocator.free(starts_before);
    for (starts_before, 0..) |*s, i| s.* = b.lineStart(i);
    const flat = b.flat();
    try t.expectEqualStrings("oe\ntX\nYwo\r\nthree", flat);
    try t.expectEqual(b.len(), b.gap_start);
    try t.expectEqual(b.lines() - 1, b.gap_line);
    try t.expectEqual(@as(usize, 0), b.gap_line_buf.items.len);
    for (starts_before, 0..) |s, i| try t.expectEqual(s, b.lineStart(i));
    try expectStarts(&b);
    try t.expectEqualStrings("tX", b.line(1));
    try t.expectEqualStrings(flat, b.flat());
    // Editing after flat moves the gap back.
    try b.replace(t.allocator, 0, 0, "Z", 0, false);
    try expectText(&b, "Zoe\ntX\nYwo\r\nthree");
    try expectStarts(&b);
}

/// Applies `pos`, `old` -> `new` to the reference text.
fn applyReference(ref: *std.ArrayList(u8), pos: usize, old: []const u8, new: []const u8) !void {
    try t.expectEqualStrings(old, ref.items[pos..][0..old.len]);
    try ref.replaceRange(t.allocator, pos, old.len, new);
}

test "random edits, undo, redo and flat match a reference text byte for byte" {
    var prng = std.Random.DefaultPrng.init(23);
    const r = prng.random();
    const initial = "fn main() {\r\n    let x = 1;\n\n\t\xc3\xa9t\xc3\xa9 \xf0\x9f\x98\x80 done\n}\n";
    var b = try Buffer.init(t.allocator, initial);
    defer b.deinit(t.allocator);
    var ref: std.ArrayList(u8) = .empty;
    defer ref.deinit(t.allocator);
    try ref.appendSlice(t.allocator, initial);
    _ = try b.unitStarts(t.allocator);
    _ = b.wordCount();
    try b.wraps.appendNTimes(t.allocator, 1, b.lines());
    const pieces = [_][]const u8{ "", "x", " ", "\n", "\r\n", "word ", "\xc3\xa9", "\xf0\x9f\x98\x80", "a\nb\r\nc", "\n\n\n" };
    for (0..1500) |_| {
        const n = b.len();
        const s = r.uintAtMost(usize, n);
        const e = s + r.uintAtMost(usize, @min(n - s, 8));
        switch (r.uintLessThan(u8, 10)) {
            0 => if (try b.undo(t.allocator)) |edit| try applyReference(&ref, edit.pos, edit.new, edit.old),
            1 => if (try b.redo(t.allocator)) |edit| try applyReference(&ref, edit.pos, edit.old, edit.new),
            2 => try t.expectEqualStrings(ref.items, b.flat()),
            3 => {
                // Type a run at one spot, joined like typing.
                var at = s;
                for (0..r.uintAtMost(usize, 5)) |_| {
                    const c = pieces[r.uintLessThan(usize, pieces.len)];
                    try b.replace(t.allocator, at, at, c, at, true);
                    try applyReference(&ref, at, "", c);
                    at += c.len;
                }
            },
            4 => {
                // Backspace a run, joined like deleting.
                var at = s;
                for (0..r.uintAtMost(usize, 5)) |_| {
                    if (at == 0) break;
                    const old = try t.allocator.dupe(u8, ref.items[at - 1 .. at]);
                    defer t.allocator.free(old);
                    try b.replace(t.allocator, at - 1, at, "", at, true);
                    try applyReference(&ref, at - 1, old, "");
                    at -= 1;
                }
            },
            else => {
                const piece = pieces[r.uintLessThan(usize, pieces.len)];
                const old = try t.allocator.dupe(u8, ref.items[s..e]);
                defer t.allocator.free(old);
                try b.replace(t.allocator, s, e, piece, s, r.boolean());
                try applyReference(&ref, s, old, piece);
            },
        }
        try expectText(&b, ref.items);
        try expectStarts(&b);
        try t.expectEqual(countWords(ref.items), b.wordCount());
        try t.expectEqual(b.lines(), b.wraps.items.len);
        var fresh = try Buffer.init(t.allocator, ref.items);
        defer fresh.deinit(t.allocator);
        try t.expectEqualSlices(u32, try fresh.unitStarts(t.allocator), try b.unitStarts(t.allocator));
    }
    const final = try t.allocator.dupe(u8, ref.items);
    defer t.allocator.free(final);
    while (try b.undo(t.allocator) != null) {}
    try expectText(&b, initial);
    try expectStarts(&b);
    while (try b.redo(t.allocator) != null) {}
    try t.expectEqualStrings(final, b.flat());
    try expectStarts(&b);
}

test "grouped edits share an id, never join across groups, and undo together" {
    var b = try Buffer.init(t.allocator, "a b c");
    defer b.deinit(t.allocator);
    const one = b.beginGroup();
    try t.expect(one != 0);
    // Type at three carets, last first so earlier offsets hold.
    try b.replace(t.allocator, 5, 5, "X", 5, true);
    try b.replace(t.allocator, 3, 3, "X", 3, true);
    try b.replace(t.allocator, 1, 1, "X", 1, true);
    b.endGroup();
    const two = b.beginGroup();
    try t.expect(two != one);
    // Next to the last edit of group one, but in group two: a new record.
    try b.replace(t.allocator, 2, 2, "Y", 2, true);
    b.endGroup();
    // Standalone typing next to group two's edit stays its own record.
    try b.replace(t.allocator, 3, 3, "Z", 3, true);
    try expectText(&b, "aXYZ bX cX");
    try t.expectEqual(@as(usize, 5), b.undos.items.len);
    for (b.undos.items, [_]u64{ one, one, one, two, 0 }) |e, g| try t.expectEqual(g, e.group);

    try t.expectEqual(@as(u64, 0), b.undoGroup());
    try t.expectEqual(@as(u64, 0), (try b.undo(t.allocator)).?.group);
    try expectText(&b, "aXY bX cX");
    for ([_]u64{ two, one }, [_][]const u8{ "aX bX cX", "a b c" }) |g, want| {
        try t.expectEqual(g, b.undoGroup());
        const e = (try b.undo(t.allocator)).?;
        while (e.group != 0 and b.undoGroup() == e.group) _ = try b.undo(t.allocator);
        try expectText(&b, want);
    }
    try t.expectEqual(one, b.redoGroup());
    const e = (try b.redo(t.allocator)).?;
    while (e.group != 0 and b.redoGroup() == e.group) _ = try b.redo(t.allocator);
    try expectText(&b, "aX bX cX");
    try t.expectEqual(two, b.redoGroup());
    try expectStarts(&b);
}

test "buffer prospective lengths fit u32 indexes without arithmetic overflow" {
    const max = Buffer.max_bytes;
    try t.expectEqual(@as(usize, 0), try Buffer.prospectiveLength(0, 0, 0));
    try t.expectEqual(max, try Buffer.prospectiveLength(0, 0, max));
    try t.expectEqual(max, try Buffer.prospectiveLength(max - 1, 0, 1));
    try t.expectEqual(max, try Buffer.prospectiveLength(max, 1, 1));
    try t.expectEqual(max, try Buffer.prospectiveLength(max, max, max));
    try t.expectEqual(max - 1, try Buffer.prospectiveLength(max, 1, 0));
    try t.expectError(error.BufferTooLarge, Buffer.prospectiveLength(0, 0, max + 1));
    try t.expectError(error.BufferTooLarge, Buffer.prospectiveLength(max, 0, 1));
    try t.expectError(error.BufferTooLarge, Buffer.prospectiveLength(1, 0, std.math.maxInt(usize)));
    try t.expectError(error.BufferTooLarge, Buffer.prospectiveLength(max, 1, std.math.maxInt(usize)));
}

test "buffer initialization rejects oversized bytes before allocation or access" {
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    // Only the length is read: no multi-gigabyte allocation or payload access.
    const oversized = @as([*]const u8, "x".ptr)[0 .. Buffer.max_bytes + 1];
    try t.expectError(error.BufferTooLarge, Buffer.init(failing.allocator(), oversized));
    try t.expect(!failing.has_induced_failure);
}

test "buffer oversized replacements preserve indexes history caches and dirty state" {
    for ([_]AtomicPath{ .record, .fallback, .typing }) |path| {
        for ([_]bool{ false, true }) |caches| {
            var before = try atomicFixture(path, caches);
            defer before.deinit(t.allocator);
            var b = try atomicFixture(path, caches);
            defer b.deinit(t.allocator);
            for ([_]usize{ Buffer.max_bytes, Buffer.max_bytes + 1, std.math.maxInt(usize) }) |len| {
                var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
                // Borrow the buffer pointer to cover rejection before alias handling.
                const oversized = b.raw.items.ptr[0..len];
                const end: usize = if (path == .typing) 1 else 2;
                try t.expectError(error.BufferTooLarge, b.replace(failing.allocator(), 1, end, oversized, 2, path != .record));
                try t.expect(!failing.has_induced_failure);
                try expectBufferState(&before, &b);
            }
            try atomicOperation(&b, t.allocator, path);
            _ = try b.undo(t.allocator);
            _ = try b.redo(t.allocator);
            try expectStarts(&b);
        }
    }
}

test "buffer oversized history restores reject before allocation or stack transfer" {
    for ([_]AtomicPath{ .undo, .redo }) |path| {
        var before = try atomicFixture(path, true);
        defer before.deinit(t.allocator);
        var b = try atomicFixture(path, true);
        defer b.deinit(t.allocator);
        var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
        // Valid history cannot exceed the limit. Inject only its payload length
        // to exercise the guard without allocating or reading oversized bytes.
        const payload = if (path == .undo)
            &b.undos.items[b.undos.items.len - 1].old
        else
            &b.redos.items[b.redos.items.len - 1].new;
        const original = payload.*;
        payload.len = Buffer.max_bytes + 1;
        const result = if (path == .undo) b.undo(failing.allocator()) else b.redo(failing.allocator());
        const rejected_len = payload.len;
        payload.* = original;
        try t.expectError(error.BufferTooLarge, result);
        try t.expectEqual(Buffer.max_bytes + 1, rejected_len);
        try t.expect(!failing.has_induced_failure);
        try expectBufferState(&before, &b);
        try atomicOperation(&b, t.allocator, path);
        try expectStarts(&b);
    }
}

test "shared buffers free on the last release and journal recent splices" {
    const b = try Buffer.create(t.allocator, "one\ntwo");
    try t.expectEqual(@as(u32, 1), b.refs);
    try t.expectEqual(b, b.retain());
    try b.replace(t.allocator, 4, 7, "2\nthree", 0, false);
    try t.expectEqual(Change{ .pos = 4, .old_len = 3, .new_len = 7, .line = 1 }, b.changeAt(0).?);
    try t.expect(b.changeAt(1) == null);
    for (0..journal_len) |_| try b.replace(t.allocator, 0, 0, "x", 0, false);
    try t.expect(b.changeAt(0) == null);
    try t.expectEqual(Change{ .pos = 0, .old_len = 0, .new_len = 1, .line = 0 }, b.changeAt(journal_len).?);
    b.release(t.allocator);
    try t.expectEqual(@as(u32, 1), b.refs);
    b.release(t.allocator);
}
