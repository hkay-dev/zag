//! Quick open: every file under the root folder, and a fuzzy match over them.
const std = @import("std");
const c = std.c;
const Allocator = std.mem.Allocator;
extern "c" fn dirfd(dir: *c.DIR) c_int;

pub const max_files = 100_000;

const walk_batch = 64;
const live_cursors = 16;
const Pending = struct {
    rel: [:0]u8,
    dir: ?*c.DIR = null,
    /// Number of raw readdir entries consumed; null marks a completed folder.
    consumed: ?usize = 0,
};

/// Folders that are never worth opening from quick open.
const skip = [_][]const u8{ "node_modules", "zig-out", "target", "build", "dist", "DerivedData", "Pods", "__pycache__", "vendor" };

pub const Files = struct {
    gpa: Allocator,
    /// The path strings live in the arena; the list of them grows on `gpa`,
    /// so an outgrown buffer is freed instead of left behind in the arena.
    arena: std.heap.ArenaAllocator,
    paths: std.ArrayList([]const u8) = .empty,

    pub fn deinit(f: *Files) void {
        f.paths.deinit(f.gpa);
        f.arena.deinit();
    }
};

/// Lists files under `root`, relative to it. `include_hidden` lists dotfiles
/// and dot folders such as `.gitignore` and `.github/`, but never `.git`.
/// Root open/setup failures return OpenDirectoryFailed; root enumeration failures
/// return ReadDirectoryFailed. Unreadable descendants are skipped. Errno is not
/// preserved across cleanup; callers consume the error value, not thread errno.
pub fn scan(gpa: Allocator, root: []const u8, include_hidden: bool) !Files {
    var f: Files = .{ .gpa = gpa, .arena = .init(gpa) };
    errdefer f.deinit();
    const root_z = try gpa.dupeSentinel(u8, root, 0);
    defer gpa.free(root_z);
    const root_fd = c.open(root_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (root_fd < 0) return error.OpenDirectoryFailed;
    defer _ = c.close(root_fd);
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |p| {
            if (p.dir) |dir| _ = c.closedir(dir);
            gpa.free(p.rel);
        }
        pending.deinit(gpa);
    }
    {
        const rel = try gpa.dupeSentinel(u8, "", 0);
        errdefer gpa.free(rel);
        try pending.append(gpa, .{ .rel = rel });
    }
    const home = isHome(root);
    var live: usize = 0;
    scan_loop: while (pending.items.len > 0 and f.paths.items.len < max_files) {
        const index = pending.items.len - 1;
        const p = pending.items[index];
        const consumed = p.consumed orelse {
            gpa.free(pending.pop().?.rel);
            continue;
        };
        var dir = p.dir;
        if (dir == null) {
            // Ordinary wide folders resume their open cursor directly. Only
            // deep traversal spills the oldest live ancestor.
            if (live == live_cursors) {
                for (pending.items) |*ancestor| {
                    if (ancestor.dir) |old| {
                        _ = c.closedir(old);
                        ancestor.dir = null;
                        live -= 1;
                        break;
                    }
                }
            }
            const fd = openRelative(root_fd, p.rel);
            if (fd < 0) {
                if (p.rel.len == 0) return error.OpenDirectoryFailed;
                gpa.free(pending.pop().?.rel);
                continue;
            }
            const opened = c.fdopendir(fd) orelse {
                _ = c.close(fd);
                if (p.rel.len == 0) return error.OpenDirectoryFailed;
                gpa.free(pending.pop().?.rel);
                continue;
            };
            dir = opened;
            pending.items[index].dir = opened;
            live += 1;
            // A spilled frame replays its prefix instead of reusing opaque
            // telldir cookies from a closed DIR stream.
            var skipped: usize = 0;
            while (skipped < consumed) : (skipped += 1) {
                c._errno().* = 0;
                if (c.readdir(opened) == null) {
                    if (c._errno().* != 0 and p.rel.len == 0) return error.ReadDirectoryFailed;
                    _ = c.closedir(opened);
                    pending.items[index].dir = null;
                    pending.items[index].consumed = null;
                    live -= 1;
                    continue :scan_loop;
                }
            }
        }
        // walk may grow pending, so reacquire the parent by index afterward.
        const next = walk(&f, gpa, dir.?, p.rel, consumed, &pending, home and p.rel.len == 0, include_hidden) catch |err|
            if (err == error.ReadDirectoryFailed and p.rel.len != 0) null else return err;
        pending.items[index].consumed = next;
        if (next == null) {
            _ = c.closedir(dir.?);
            pending.items[index].dir = null;
            live -= 1;
        }
    }
    return f;
}

/// True when `root` is the user's home folder, whose Library is all caches
/// and app data, and walking it trips macOS privacy prompts.
fn isHome(root: []const u8) bool {
    const home = std.mem.span(c.getenv("HOME") orelse return false);
    return home.len > 1 and std.mem.eql(u8, std.mem.trimEnd(u8, root, "/"), std.mem.trimEnd(u8, home, "/"));
}

// Reopen one component at a time: NOFOLLOW also protects queued ancestors
// replaced by symlinks. Reopening uses at most two transient descriptors in
// addition to root and the bounded live cursor set.
fn openRelative(root_fd: c.fd_t, rel: [:0]u8) c.fd_t {
    const flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true };
    if (rel.len == 0) return c.openat(root_fd, ".", flags);
    var fd = root_fd;
    var start: usize = 0;
    while (start < rel.len) {
        const end = std.mem.indexOfScalarPos(u8, rel, start, '/') orelse rel.len;
        const saved = rel[end];
        rel[end] = 0;
        const next = c.openat(fd, @ptrCast(rel.ptr + start), flags);
        rel[end] = saved;
        if (fd != root_fd) _ = c.close(fd);
        if (next < 0) return -1;
        fd = next;
        start = end + 1;
    }
    return fd;
}

// Queue one bounded batch and retain the caller-owned cursor for its next
// batch. Only depth-spilled cursors reread prefixes; concurrent directory
// edits can shift those prefixes because discovery is not a snapshot.
fn walk(f: *Files, gpa: Allocator, dir: *c.DIR, rel: []const u8, consumed: usize, pending: *std.ArrayList(Pending), home: bool, include_hidden: bool) !?usize {
    const dir_fd = dirfd(dir);
    var read = consumed;
    var queued: usize = 0;
    // Batch size bounds storage, not traversal: no directory-only branch is
    // dropped to satisfy the file cap or the pending-path budget.
    while (f.paths.items.len < max_files) {
        // readdir leaves errno unchanged at EOF, including errors from stat.
        c._errno().* = 0;
        const ent = c.readdir(dir) orelse {
            if (c._errno().* != 0) return error.ReadDirectoryFailed;
            return null;
        };
        read += 1;
        const name = ent.name[0..ent.namlen];
        if (name.len == 0 or isAlwaysSkipped(name) or (name[0] == '.' and !include_hidden)) continue;
        const name_z: [*:0]const u8 = @ptrCast(&ent.name);
        const kind = if (ent.type == c.DT.UNKNOWN) typeOf(dir_fd, name_z, false) else ent.type;
        switch (kind) {
            c.DT.DIR => if (!isSkipped(name) and !(home and std.mem.eql(u8, name, "Library"))) {
                const sub = try dupeRel(gpa, rel, name);
                errdefer gpa.free(sub);
                try pending.append(gpa, .{ .rel = sub });
                queued += 1;
                if (queued == walk_batch) return read;
            },
            c.DT.REG => try f.paths.append(gpa, try dupeRel(f.arena.allocator(), rel, name)),
            // A link to a folder isn't walked, so a link cycle can't fill the list.
            c.DT.LNK => if (typeOf(dir_fd, name_z, true) == c.DT.REG) try f.paths.append(gpa, try dupeRel(f.arena.allocator(), rel, name)),
            else => {},
        }
    }
    return null;
}

fn dupeRel(arena: Allocator, prefix: []const u8, name: []const u8) ![:0]u8 {
    if (prefix.len == 0) return arena.dupeSentinel(u8, name, 0);
    const len = prefix.len + 1 + name.len;
    const buf = try arena.alloc(u8, len + 1);
    @memcpy(buf[0..prefix.len], prefix);
    buf[prefix.len] = '/';
    @memcpy(buf[prefix.len + 1 .. len], name);
    buf[len] = 0;
    return buf[0..len :0];
}

/// The `DT` type of `name_z` under `dir_fd`, following a link only when `follow` is set.
fn typeOf(dir_fd: c.fd_t, name_z: [*:0]const u8, follow: bool) u8 {
    var st: c.Stat = undefined;
    if (c.fstatat(dir_fd, name_z, &st, if (follow) 0 else c.AT.SYMLINK_NOFOLLOW) != 0) return c.DT.UNKNOWN;
    return switch (st.mode & c.S.IFMT) {
        c.S.IFDIR => c.DT.DIR,
        c.S.IFREG => c.DT.REG,
        c.S.IFLNK => c.DT.LNK,
        else => c.DT.UNKNOWN,
    };
}

/// `.` and `..` would loop, and `.git` is all objects nobody opens by hand.
fn isAlwaysSkipped(name: []const u8) bool {
    return std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".git");
}

fn isSkipped(name: []const u8) bool {
    for (skip) |s| if (std.mem.eql(u8, s, name)) return true;
    return false;
}

/// Scores `path` against `q`: null when a space-separated word of `q` isn't
/// a subsequence of it. Every word has to match.
/// Rewards runs, starts of words, camelCase humps, matches in the file name,
/// a file name that equals or starts with a word, and exact case when the
/// word has a capital in it.
pub fn score(path: []const u8, q: []const u8) ?i32 {
    var s: i64 = 0;
    var words = std.mem.tokenizeScalar(u8, q, ' ');
    var any = false;
    while (words.next()) |w| {
        s +|= wordScore(path, w) orelse return null;
        any = true;
    }
    if (!any) return 0;
    return @intCast(@min(std.math.maxInt(i32), s *| 64 - @as(i64, @intCast(@min(path.len, 63)))));
}

fn wordScore(path: []const u8, q: []const u8) ?i32 {
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
    var has_upper = false;
    for (q) |ch| {
        if (std.ascii.isUpper(ch)) has_upper = true;
    }
    var s: i32 = 0;
    var qi: usize = 0;
    var prev: ?usize = null;
    for (path, 0..) |ch, i| {
        if (qi == q.len) break;
        if (std.ascii.toLower(ch) != std.ascii.toLower(q[qi])) continue;
        s +|= 1;
        if (prev != null and prev.? + 1 == i) s +|= 6;
        if (i == 0 or std.mem.indexOfScalar(u8, "/_-. ", path[i - 1]) != null) {
            s +|= 8;
        } else if (std.ascii.isUpper(ch) and std.ascii.isLower(path[i - 1])) {
            s +|= 7;
        }
        if (i >= base) s +|= 2;
        if (has_upper and ch == q[qi]) s +|= 1;
        prev = i;
        qi += 1;
    }
    if (qi < q.len) return null;
    const name = path[base..];
    const stem = if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| (if (i > 0) name[0..i] else name) else name;
    if (std.ascii.eqlIgnoreCase(name, q) or std.ascii.eqlIgnoreCase(stem, q)) {
        s +|= 40;
    } else if (std.ascii.startsWithIgnoreCase(name, q)) {
        s +|= 20;
    }
    return s;
}

/// An extra score for one path in `best`, such as an open tab or a
/// recent file. `path` is compared with the scanned paths byte for byte.
pub const Boost = struct {
    path: []const u8,
    /// Added to the path's score; `score` counts 64 per matched-letter point.
    amount: i32,
};

/// Fills `out` (at most 32 long) with the indexes of the best matches in
/// `paths`, best first, adding each matching `Boost` to a path's score (a
/// boosted path still has to match `q`). When `matched` is non-null, sets
/// `matched.*` to the total number of matching paths in the same pass.
pub fn best(paths: []const []const u8, q: []const u8, boosts: []const Boost, out: []usize, matched: ?*usize) usize {
    var max_boost: i32 = 0;
    for (boosts, 0..) |b, bi| {
        if (b.amount <= 0) continue;
        var sum: i32 = b.amount;
        for (boosts[bi + 1 ..]) |b2| {
            if (b2.amount > 0 and std.mem.eql(u8, b.path, b2.path)) sum +|= b2.amount;
        }
        max_boost = @max(max_boost, sum);
    }
    var scores: [32]i32 = undefined;
    const cap = @min(out.len, scores.len);
    var n: usize = 0;
    var total: usize = 0;
    for (paths, 0..) |p, i| {
        var s = score(p, q) orelse continue;
        total += 1;
        if (cap == 0) continue;
        if (n == cap and s +| max_boost <= scores[cap - 1]) continue;
        for (boosts) |b| {
            if (std.mem.eql(u8, b.path, p)) s +|= b.amount;
        }
        if (n == cap and s <= scores[cap - 1]) continue;
        var at = n;
        while (at > 0 and scores[at - 1] < s) at -= 1;
        if (n < cap) n += 1;
        var j = n - 1;
        while (j > at) : (j -= 1) {
            out[j] = out[j - 1];
            scores[j] = scores[j - 1];
        }
        out[at] = i;
        scores[at] = s;
    }
    if (matched) |m| m.* = total;
    return n;
}

pub const SearchOpts = struct {
    /// Smart-case applies when this is false: matching is case-sensitive only if the query has an ASCII capital.
    case_sensitive: bool = false,
    /// Always ignores case, even when the query has a capital.
    force_insensitive: bool = false,
    whole_word: bool = false,
};

pub const Match = struct {
    /// Index into `files.paths.items`.
    file_index: u32,
    /// 0-based line number in the file.
    line: u32,
    /// Byte offset of match start within the file.
    offset: u32,
    /// Byte length of the match.
    len: u32,
    /// Byte offset of match start within `preview`.
    preview_match_start: u16,
    /// Trimmed single-line preview slice (owned by `SearchResult.arena`).
    preview: []const u8,
};

pub const SearchResult = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    matches: std.ArrayList(Match) = .empty,
    files_searched: usize = 0,
    files_matched: usize = 0,
    capped: bool = false,
    cancelled: bool = false,

    pub fn deinit(r: *SearchResult) void {
        r.matches.deinit(r.gpa);
        r.arena.deinit();
    }
};

pub const max_search_matches: usize = 2000;
pub const max_search_file_bytes: usize = 4 * 1024 * 1024;
const binary_probe = 8192;
const preview_max = 160;

fn isWordByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// First match of `q` in `data` at or after `from`, or null.
fn findFrom(data: []const u8, from: usize, q: []const u8, sensitive: bool, whole_word: bool) ?usize {
    var pos = from;
    while (pos + q.len <= data.len) {
        const at = if (sensitive)
            std.mem.indexOfPos(u8, data, pos, q) orelse return null
        else blk: {
            const first = std.ascii.toLower(q[0]);
            var i = pos;
            while (i + q.len <= data.len) : (i += 1) {
                if (std.ascii.toLower(data[i]) == first and std.ascii.eqlIgnoreCase(data[i .. i + q.len], q)) break :blk i;
            }
            return null;
        };
        if (!whole_word or ((at == 0 or !isWordByte(data[at - 1])) and (at + q.len == data.len or !isWordByte(data[at + q.len])))) return at;
        pos = at + 1;
    }
    return null;
}

fn readFull(fd: c.fd_t, buf: []u8) bool {
    var got: usize = 0;
    while (got < buf.len) {
        const n = c.read(fd, buf.ptr + got, buf.len - got);
        if (n <= 0) return false;
        got += @intCast(n);
    }
    return true;
}

/// Builds the single-line preview for a match at `off`/`len` in `data`.
fn makePreview(arena: Allocator, data: []const u8, off: usize, len: usize) !struct { text: []const u8, start: u16 } {
    const ls = if (std.mem.lastIndexOfScalar(u8, data[0..off], '\n')) |i| i + 1 else 0;
    var le = std.mem.indexOfScalarPos(u8, data, off + len, '\n') orelse data.len;
    if (le > off + len and data[le - 1] == '\r') le -= 1;
    // Never trim into the match itself.
    var start = ls;
    while (start < off and (data[start] == ' ' or data[start] == '\t')) start += 1;
    var end = le;
    if (end - start > preview_max) {
        const before = (preview_max -| @min(len, preview_max)) / 2;
        start = @max(start, off -| before);
        while (start < off and (data[start] & 0xC0) == 0x80) start += 1;
        end = @min(le, start + preview_max);
        while (end > off + len and end < le and (data[end] & 0xC0) == 0x80) end -= 1;
    }
    const text = try arena.dupe(u8, data[start..end]);
    return .{ .text = text, .start = @intCast(@min(off - start, std.math.maxInt(u16))) };
}

/// Searches `paths` (relative to `root`) for `query`. Skips non-regular,
/// oversize and binary files. `cancel_gen` is checked before each file: when
/// it no longer equals `expected_gen` the partial result is returned with
/// `cancelled` set. One read buffer is reused for every file.
pub fn searchFiles(
    gpa: Allocator,
    root: []const u8,
    paths: []const []const u8,
    query: []const u8,
    opts: SearchOpts,
    cancel_gen: ?*const std.atomic.Value(u64),
    expected_gen: u64,
) !SearchResult {
    var res: SearchResult = .{ .gpa = gpa, .arena = .init(gpa) };
    errdefer res.deinit();
    if (query.len == 0) return res;
    const root_z = try gpa.dupeSentinel(u8, root, 0);
    defer gpa.free(root_z);
    const root_fd = c.open(root_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (root_fd < 0) return error.OpenDirectoryFailed;
    defer _ = c.close(root_fd);

    var sensitive = opts.case_sensitive;
    if (opts.force_insensitive) {
        sensitive = false;
    } else if (!sensitive) {
        for (query) |ch| {
            if (std.ascii.isUpper(ch)) sensitive = true;
        }
    }

    var buf: []u8 = &.{};
    defer gpa.free(buf);
    var name_buf: [1024]u8 = undefined;
    const arena = res.arena.allocator();

    files: for (paths, 0..) |path, fi| {
        if (cancel_gen) |g| if (g.load(.acquire) != expected_gen) {
            res.cancelled = true;
            break;
        };
        if (path.len >= name_buf.len or fi > std.math.maxInt(u32)) continue;
        @memcpy(name_buf[0..path.len], path);
        name_buf[path.len] = 0;
        const fd = c.openat(root_fd, @ptrCast(&name_buf), .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true });
        if (fd < 0) continue;
        defer _ = c.close(fd);
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0 or (st.mode & c.S.IFMT) != c.S.IFREG) continue;
        if (st.size <= 0 or st.size > max_search_file_bytes) continue;
        const size: usize = @intCast(st.size);
        if (size < query.len) continue;
        if (buf.len < size) {
            gpa.free(buf);
            buf = &.{};
            buf = try gpa.alloc(u8, @max(size, 64 * 1024));
        }
        const probe = @min(size, binary_probe);
        if (!readFull(fd, buf[0..probe])) continue;
        if (std.mem.indexOfScalar(u8, buf[0..probe], 0) != null) continue;
        if (!readFull(fd, buf[probe..size])) continue;
        const data = buf[0..size];
        res.files_searched += 1;

        var matched_here = false;
        var pos: usize = 0;
        var line: u32 = 0;
        var counted: usize = 0;
        while (findFrom(data, pos, query, sensitive, opts.whole_word)) |at| {
            if (res.matches.items.len >= max_search_matches) {
                res.capped = true;
                if (matched_here) res.files_matched += 1;
                break :files;
            }
            for (data[counted..at]) |ch| line += @intFromBool(ch == '\n');
            counted = at;
            const pv = try makePreview(arena, data, at, query.len);
            try res.matches.append(gpa, .{
                .file_index = @intCast(fi),
                .line = line,
                .offset = @intCast(at),
                .len = @intCast(query.len),
                .preview_match_start = pv.start,
                .preview = pv.text,
            });
            matched_here = true;
            pos = at + query.len;
        }
        if (matched_here) res.files_matched += 1;
    }
    return res;
}

const t = std.testing;

test "missing and non-directory roots fail instead of publishing empty scans" {
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/ze-finder-missing-{d}", .{c.getpid()}, 0);
    try t.expect(c.mkdir(root, 0o700) == 0);
    defer _ = c.rmdir(root);
    const missing = try dupeRel(t.allocator, root, "missing");
    defer t.allocator.free(missing);
    try t.expectError(error.OpenDirectoryFailed, scan(t.allocator, missing, false));
    const fd = c.open(missing, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    try t.expect(fd >= 0);
    _ = c.close(fd);
    defer _ = c.unlink(missing);
    try t.expectError(error.OpenDirectoryFailed, scan(t.allocator, missing, false));
}

test "directory reading clears stale errno at EOF and reports read failure" {
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/ze-finder-reader-{d}", .{c.getpid()}, 0);
    try t.expect(c.mkdir(root, 0o700) == 0);
    defer _ = c.rmdir(root);
    // Populate enough entries to exceed one Darwin fdopendir directory buffer
    // so closing fd before walk forces a real getdirentries syscall (EBADF).
    const dir_fd = c.open(root, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    try t.expect(dir_fd >= 0);
    defer _ = c.close(dir_fd);
    for (0..64) |i| {
        var nb: [32]u8 = undefined;
        const nm = try std.fmt.bufPrintSentinel(&nb, "entry-{d:0>3}", .{i}, 0);
        const efd = c.openat(dir_fd, nm, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try t.expect(efd >= 0);
        _ = c.close(efd);
    }
    defer for (0..64) |i| {
        var nb: [32]u8 = undefined;
        const nm = std.fmt.bufPrintSentinel(&nb, "entry-{d:0>3}", .{i}, 0) catch continue;
        _ = c.unlinkat(dir_fd, nm, 0);
    };
    var partial: Files = .{ .gpa = t.allocator, .arena = .init(t.allocator) };
    defer partial.deinit();
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(t.allocator);
    for ([_]bool{ false, true }) |fail| {
        const fd = c.open(root, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        try t.expect(fd >= 0);
        const dir = c.fdopendir(fd) orelse {
            _ = c.close(fd);
            return error.OpenDirectoryFailed;
        };
        defer _ = c.closedir(dir);
        if (fail) {
            // No descriptor is opened between this close and closedir.
            try t.expect(c.close(fd) == 0);
            try t.expectError(error.ReadDirectoryFailed, walk(&partial, t.allocator, dir, "", 0, &pending, false, false));
        } else {
            c._errno().* = @intFromEnum(c.E.NOENT);
            try t.expect((try walk(&partial, t.allocator, dir, "", 0, &pending, false, false)) == null);
        }
    }
}

test "queued paths reopen components without following symlink ancestors" {
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/ze-finder-test-{d}", .{c.getpid()}, 0);
    try t.expect(c.mkdir(root, 0o700) == 0);
    defer _ = c.rmdir(root);
    const flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const root_fd = c.open(root, flags);
    try t.expect(root_fd >= 0);
    defer _ = c.close(root_fd);
    try t.expect(c.mkdirat(root_fd, "real", 0o700) == 0);
    defer _ = c.unlinkat(root_fd, "real", c.AT.REMOVEDIR);
    const real_fd = c.openat(root_fd, "real", flags);
    try t.expect(real_fd >= 0);
    defer _ = c.close(real_fd);
    try t.expect(c.mkdirat(real_fd, "child", 0o700) == 0);
    defer _ = c.unlinkat(real_fd, "child", c.AT.REMOVEDIR);
    try t.expect(c.symlinkat("real", root_fd, "alias") == 0);
    defer _ = c.unlinkat(root_fd, "alias", 0);
    const marker_fd = c.openat(real_fd, "marker", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    try t.expect(marker_fd >= 0);
    _ = c.close(marker_fd);
    defer _ = c.unlinkat(real_fd, "marker", 0);
    try t.expect(c.symlinkat("real/marker", root_fd, "file-link") == 0);
    defer _ = c.unlinkat(root_fd, "file-link", 0);
    try t.expect(c.symlinkat("missing", root_fd, "dangling") == 0);
    defer _ = c.unlinkat(root_fd, "dangling", 0);
    try t.expect(c.symlinkat(".", real_fd, "cycle") == 0);
    defer _ = c.unlinkat(real_fd, "cycle", 0);

    const rel = try dupeRel(t.allocator, "real", "child");
    defer t.allocator.free(rel);
    const fd = openRelative(root_fd, rel);
    try t.expect(fd >= 0);
    defer _ = c.close(fd);
    try t.expectEqualStrings("real/child", rel);
    const alias = try dupeRel(t.allocator, "alias", "child");
    defer t.allocator.free(alias);
    try t.expect(openRelative(root_fd, alias) < 0);
    try t.expectEqualStrings("alias/child", alias);

    var found = try scan(t.allocator, root, false);
    defer found.deinit();
    try t.expectEqual(@as(usize, 2), found.paths.items.len);
    for ([_][]const u8{ "real/marker", "file-link" }) |want| {
        var count: usize = 0;
        for (found.paths.items) |path| {
            if (std.mem.eql(u8, want, path)) count += 1;
        }
        try t.expectEqual(@as(usize, 1), count);
    }
}

test "wide directory-only parents resume bounded batches and visit every child" {
    const count = walk_batch + 3;
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/ze-finder-wide-{d}", .{c.getpid()}, 0);
    try t.expect(c.mkdir(root, 0o700) == 0);
    defer _ = c.rmdir(root);
    const flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const root_fd = c.open(root, flags);
    try t.expect(root_fd >= 0);
    defer _ = c.close(root_fd);
    var name_buf: [64]u8 = undefined;
    defer for (0..count) |i| {
        const file = std.fmt.bufPrintSentinel(&name_buf, "d{d}/marker", .{i}, 0) catch continue;
        _ = c.unlinkat(root_fd, file, 0);
        const name = std.fmt.bufPrintSentinel(&name_buf, "d{d}", .{i}, 0) catch continue;
        _ = c.unlinkat(root_fd, name, c.AT.REMOVEDIR);
    };
    for (0..count) |i| {
        const name = try std.fmt.bufPrintSentinel(&name_buf, "d{d}", .{i}, 0);
        try t.expect(c.mkdirat(root_fd, name, 0o700) == 0);
        const file = try std.fmt.bufPrintSentinel(&name_buf, "d{d}/marker", .{i}, 0);
        const fd = c.openat(root_fd, file, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try t.expect(fd >= 0);
        _ = c.close(fd);
    }

    const reader_fd = c.openat(root_fd, ".", flags);
    try t.expect(reader_fd >= 0);
    const dir = c.fdopendir(reader_fd) orelse {
        _ = c.close(reader_fd);
        return error.OpenDirectoryFailed;
    };
    defer _ = c.closedir(dir);
    var partial: Files = .{ .gpa = t.allocator, .arena = .init(t.allocator) };
    defer partial.deinit();
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |p| t.allocator.free(p.rel);
        pending.deinit(t.allocator);
    }
    const next = (try walk(&partial, t.allocator, dir, "", 0, &pending, false, false)).?;
    try t.expectEqual(@as(usize, walk_batch), pending.items.len);
    for (pending.items) |p| t.allocator.free(p.rel);
    pending.clearRetainingCapacity();
    try t.expect((try walk(&partial, t.allocator, dir, "", next, &pending, false, false)) == null);
    try t.expectEqual(@as(usize, 3), pending.items.len);

    var found = try scan(t.allocator, root, false);
    defer found.deinit();
    try t.expectEqual(@as(usize, count), found.paths.items.len);
    for (0..count) |i| {
        const want = try std.fmt.bufPrint(&name_buf, "d{d}/marker", .{i});
        var matched = false;
        for (found.paths.items) |path| {
            if (std.mem.eql(u8, want, path)) {
                matched = true;
                break;
            }
        }
        try t.expect(matched);
    }
}

test "deep batched directories spill and replay cursors without losing or duplicating files" {
    const depth = live_cursors + 2;
    var buf: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/ze-finder-deep-{d}", .{c.getpid()}, 0);
    try t.expect(c.mkdir(root, 0o700) == 0);
    defer _ = c.rmdir(root);
    const flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    var dirs: [depth + 1]c.fd_t = undefined;
    dirs[0] = c.open(root, flags);
    try t.expect(dirs[0] >= 0);
    var opened: usize = 1;
    var name_buf: [64]u8 = undefined;
    defer {
        while (opened > 0) {
            opened -= 1;
            const fd = dirs[opened];
            _ = c.unlinkat(fd, "a-before", 0);
            _ = c.unlinkat(fd, "z-after", 0);
            for (0..walk_batch) |i| {
                const name = std.fmt.bufPrintSentinel(&name_buf, "d{d:0>2}", .{i}, 0) catch unreachable;
                _ = c.unlinkat(fd, name, c.AT.REMOVEDIR);
            }
            _ = c.close(fd);
        }
    }
    for (0..depth + 1) |level| {
        const before = c.openat(dirs[level], "a-before", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try t.expect(before >= 0);
        _ = c.close(before);
        if (level < depth) {
            // Every ancestor suspends at a full batch, irrespective of readdir
            // order. A single-child chain would close cursors before descending.
            for (0..walk_batch) |i| {
                const name = try std.fmt.bufPrintSentinel(&name_buf, "d{d:0>2}", .{i}, 0);
                try t.expect(c.mkdirat(dirs[level], name, 0o700) == 0);
            }
            dirs[level + 1] = c.openat(dirs[level], "d00", flags);
            try t.expect(dirs[level + 1] >= 0);
            opened += 1;
        }
        const after = c.openat(dirs[level], "z-after", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try t.expect(after >= 0);
        _ = c.close(after);
    }
    var found = try scan(t.allocator, root, false);
    defer found.deinit();
    try t.expectEqual(@as(usize, 2 * (depth + 1)), found.paths.items.len);
    var path_buf: [depth * 4 + 16]u8 = undefined;
    for (0..depth + 1) |level| {
        for (0..level) |i| @memcpy(path_buf[i * 4 ..][0..4], "d00/");
        for ([_][]const u8{ "a-before", "z-after" }) |name| {
            @memcpy(path_buf[level * 4 ..][0..name.len], name);
            const want = path_buf[0 .. level * 4 + name.len];
            var count: usize = 0;
            for (found.paths.items) |path| {
                if (std.mem.eql(u8, want, path)) count += 1;
            }
            try t.expectEqual(@as(usize, 1), count);
        }
    }
}

test "file name matches beat deep path matches" {
    const paths = [_][]const u8{ "src/editor/view_main.zig", "docs/main-notes.md", "src/main.zig", "README.md" };
    var out: [3]usize = undefined;
    const n = best(&paths, "main", &.{}, &out, null);
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqualStrings("src/main.zig", paths[out[0]]);
    try t.expect(score("README.md", "main") == null);
}

test "every word of a multi-word query has to match" {
    try t.expect(score("src/view.zig", "view zig") != null);
    try t.expect(score("src/view.zig", "view rs") == null);
    try t.expect(score("src/view.zig", "  ") == 0);
}

test "pasted repeated tokens saturate without changing normal scores or accepting a later mismatch" {
    try t.expectEqual(@as(i32, 3263), score("a", "a").?);
    try t.expectEqual(@as(i32, 6527), score("a", "a a").?);
    const query = try t.allocator.alloc(u8, 700_000 * 2);
    defer t.allocator.free(query);
    for (query, 0..) |*ch, i| ch.* = if (i % 2 == 0) 'a' else ' ';
    try t.expectEqual(std.math.maxInt(i32), score("a", query).?);
    const paths = [_][]const u8{ "aa", "a" };
    var out: [2]usize = undefined;
    try t.expectEqual(@as(usize, 2), best(&paths, query, &.{.{ .path = "a", .amount = 1000 }}, &out, null));
    try t.expectEqual(@as(usize, 1), out[0]);
    query[query.len - 2] = 'b';
    try t.expect(score("a", query) == null);
}

test "camelCase humps and exact file names score higher" {
    try t.expect(score("src/FileTree.swift", "ft").? > score("src/after.swift", "ft").?);
    try t.expect(score("src/main.zig", "main").? > score("src/mainframe.zig", "main").?);
    try t.expect(score("src/Main.zig", "Main").? > score("src/main.zig", "Main").?);
}

test "boosts lift open files to the top" {
    const paths = [_][]const u8{ "a.zig", "b.zig", "c.zig" };
    var out: [3]usize = undefined;
    const n = best(&paths, "", &.{.{ .path = "c.zig", .amount = 1000 }}, &out, null);
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqualStrings("c.zig", paths[out[0]]);
}

test "best counts all matches even beyond output capacity and skips below boost bound" {
    const paths = [_][]const u8{ "a.zig", "b.zig", "c.zig", "d.zig", "README.md" };
    var out: [2]usize = undefined;
    var matched: usize = 0;
    const n = best(&paths, "zig", &.{.{ .path = "d.zig", .amount = 1000 }}, &out, &matched);
    try t.expectEqual(@as(usize, 2), n);
    try t.expectEqual(@as(usize, 4), matched);
    try t.expectEqualStrings("d.zig", paths[out[0]]);
    try t.expectEqualStrings("a.zig", paths[out[1]]);

    var zero_out: [0]usize = undefined;
    try t.expectEqual(@as(usize, 0), best(&paths, "zig", &.{}, &zero_out, &matched));
    try t.expectEqual(@as(usize, 4), matched);
}

const SearchDir = struct {
    path: [:0]const u8,
    names: std.ArrayList([]const u8) = .empty,

    fn init(comptime tag: []const u8) !SearchDir {
        const path = try std.fmt.allocPrintSentinel(t.allocator, "/tmp/ze-finder-search-{s}-{d}", .{ tag, c.getpid() }, 0);
        errdefer t.allocator.free(path);
        _ = c.mkdir(path, 0o700);
        return .{ .path = path };
    }

    fn put(d: *SearchDir, name: []const u8, content: []const u8) !void {
        const full = try std.fmt.allocPrintSentinel(t.allocator, "{s}/{s}", .{ d.path, name }, 0);
        defer t.allocator.free(full);
        const fd = c.open(full, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        try t.expect(fd >= 0);
        defer _ = c.close(fd);
        var off: usize = 0;
        while (off < content.len) {
            const n = c.write(fd, content.ptr + off, content.len - off);
            try t.expect(n > 0);
            off += @intCast(n);
        }
        try d.names.append(t.allocator, try t.allocator.dupe(u8, name));
    }

    fn deinit(d: *SearchDir) void {
        for (d.names.items) |n| {
            var buf: [256]u8 = undefined;
            const full = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ d.path, n }, 0) catch continue;
            _ = c.unlink(full);
            t.allocator.free(n);
        }
        d.names.deinit(t.allocator);
        _ = c.rmdir(d.path);
        t.allocator.free(d.path);
    }
};

test "searchFiles finds literal matches with line and offset" {
    var d = try SearchDir.init("literal");
    defer d.deinit();
    try d.put("a.txt", "one\ntwo needle\nthree\nneedle again needle\n");
    try d.put("b.txt", "nothing here\n");
    var r = try searchFiles(t.allocator, d.path, d.names.items, "needle", .{}, null, 0);
    defer r.deinit();
    try t.expectEqual(@as(usize, 3), r.matches.items.len);
    try t.expectEqual(@as(usize, 2), r.files_searched);
    try t.expectEqual(@as(usize, 1), r.files_matched);
    try t.expect(!r.capped and !r.cancelled);
    const m = r.matches.items;
    try t.expectEqual(@as(u32, 1), m[0].line);
    try t.expectEqual(@as(u32, 8), m[0].offset);
    try t.expectEqual(@as(u32, 6), m[0].len);
    try t.expectEqual(@as(u32, 3), m[1].line);
    try t.expectEqual(@as(u32, 3), m[2].line);
    try t.expectEqualStrings("two needle", m[0].preview);
    try t.expectEqual(@as(u16, 4), m[0].preview_match_start);

    var none = try searchFiles(t.allocator, d.path, d.names.items, "absent", .{}, null, 0);
    defer none.deinit();
    try t.expectEqual(@as(usize, 0), none.matches.items.len);
    var empty = try searchFiles(t.allocator, d.path, d.names.items, "", .{}, null, 0);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.files_searched);
}

test "searchFiles case modes: smart-case, sensitive, forced insensitive" {
    var d = try SearchDir.init("case");
    defer d.deinit();
    try d.put("a.txt", "Foo foo FOO\n");
    var smart_lower = try searchFiles(t.allocator, d.path, d.names.items, "foo", .{}, null, 0);
    defer smart_lower.deinit();
    try t.expectEqual(@as(usize, 3), smart_lower.matches.items.len);
    var smart_upper = try searchFiles(t.allocator, d.path, d.names.items, "Foo", .{}, null, 0);
    defer smart_upper.deinit();
    try t.expectEqual(@as(usize, 1), smart_upper.matches.items.len);
    try t.expectEqual(@as(u32, 0), smart_upper.matches.items[0].offset);
    var sensitive = try searchFiles(t.allocator, d.path, d.names.items, "foo", .{ .case_sensitive = true }, null, 0);
    defer sensitive.deinit();
    try t.expectEqual(@as(usize, 1), sensitive.matches.items.len);
    try t.expectEqual(@as(u32, 4), sensitive.matches.items[0].offset);
    var forced = try searchFiles(t.allocator, d.path, d.names.items, "Foo", .{ .force_insensitive = true }, null, 0);
    defer forced.deinit();
    try t.expectEqual(@as(usize, 3), forced.matches.items.len);
}

test "searchFiles whole word boundaries" {
    var d = try SearchDir.init("word");
    defer d.deinit();
    try d.put("a.txt", "cat concat cat_x cat. (cat) catalog\ncat");
    var any = try searchFiles(t.allocator, d.path, d.names.items, "cat", .{}, null, 0);
    defer any.deinit();
    try t.expectEqual(@as(usize, 7), any.matches.items.len);
    var word = try searchFiles(t.allocator, d.path, d.names.items, "cat", .{ .whole_word = true }, null, 0);
    defer word.deinit();
    try t.expectEqual(@as(usize, 4), word.matches.items.len);
    try t.expectEqual(@as(u32, 0), word.matches.items[0].offset);
    try t.expectEqual(@as(u32, 17), word.matches.items[1].offset);
    try t.expectEqual(@as(u32, 23), word.matches.items[2].offset);
    try t.expectEqual(@as(u32, 1), word.matches.items[3].line);
}

test "searchFiles skips binary, oversize, missing and non-regular entries" {
    var d = try SearchDir.init("skip");
    defer d.deinit();
    try d.put("bin.dat", "needle\x00needle");
    try d.put("text.txt", "needle");
    const big = try t.allocator.alloc(u8, max_search_file_bytes + 1);
    defer t.allocator.free(big);
    @memset(big, 'x');
    @memcpy(big[0..6], "needle");
    try d.put("big.txt", big);
    const sub = try std.fmt.allocPrintSentinel(t.allocator, "{s}/sub", .{d.path}, 0);
    defer t.allocator.free(sub);
    try t.expect(c.mkdir(sub, 0o700) == 0);
    defer _ = c.rmdir(sub);
    const paths = [_][]const u8{ "bin.dat", "text.txt", "big.txt", "sub", "missing.txt" };
    var r = try searchFiles(t.allocator, d.path, &paths, "needle", .{}, null, 0);
    defer r.deinit();
    try t.expectEqual(@as(usize, 1), r.matches.items.len);
    try t.expectEqual(@as(u32, 1), r.matches.items[0].file_index);
    try t.expectEqual(@as(usize, 1), r.files_searched);

    try t.expectError(error.OpenDirectoryFailed, searchFiles(t.allocator, "/tmp/ze-finder-search-nope-dir", &paths, "x", .{}, null, 0));
}

test "searchFiles previews trim indentation and long lines" {
    var d = try SearchDir.init("preview");
    defer d.deinit();
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(t.allocator);
    try long.appendNTimes(t.allocator, 'a', 400);
    try long.appendSlice(t.allocator, "NEEDLE");
    try long.appendNTimes(t.allocator, 'b', 400);
    try long.append(t.allocator, '\n');
    try d.put("a.txt", "\t  indented needle here\r\nnext\n");
    try d.put("long.txt", long.items);
    var r = try searchFiles(t.allocator, d.path, d.names.items, "needle", .{}, null, 0);
    defer r.deinit();
    try t.expectEqual(@as(usize, 2), r.matches.items.len);
    const a = r.matches.items[0];
    try t.expectEqualStrings("indented needle here", a.preview);
    try t.expectEqual(@as(u16, 9), a.preview_match_start);
    try t.expectEqualStrings("needle", a.preview[a.preview_match_start..][0..a.len]);
    const l = r.matches.items[1];
    try t.expect(l.preview.len <= preview_max);
    try t.expectEqualStrings("NEEDLE", l.preview[l.preview_match_start..][0..l.len]);
    try t.expectEqual(@as(u32, 400), l.offset);
    try t.expectEqual(@as(u32, 0), l.line);
}

test "searchFiles caps matches" {
    var d = try SearchDir.init("cap");
    defer d.deinit();
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(t.allocator);
    for (0..max_search_matches + 50) |_| try body.appendSlice(t.allocator, "x\n");
    try d.put("many.txt", body.items);
    var r = try searchFiles(t.allocator, d.path, d.names.items, "x", .{}, null, 0);
    defer r.deinit();
    try t.expectEqual(max_search_matches, r.matches.items.len);
    try t.expect(r.capped);
    try t.expectEqual(@as(usize, 1), r.files_matched);
    try t.expectEqual(@as(u32, max_search_matches - 1), r.matches.items[max_search_matches - 1].line);
}

test "searchFiles stops when the generation changes" {
    var d = try SearchDir.init("cancel");
    defer d.deinit();
    try d.put("a.txt", "needle");
    try d.put("b.txt", "needle");
    var gen = std.atomic.Value(u64).init(2);
    var stale = try searchFiles(t.allocator, d.path, d.names.items, "needle", .{}, &gen, 1);
    defer stale.deinit();
    try t.expect(stale.cancelled);
    try t.expectEqual(@as(usize, 0), stale.files_searched);
    var live = try searchFiles(t.allocator, d.path, d.names.items, "needle", .{}, &gen, 2);
    defer live.deinit();
    try t.expect(!live.cancelled);
    try t.expectEqual(@as(usize, 2), live.matches.items.len);
}
