//! Compact `.editorconfig` resolver. Pure matching and parsing live in
//! `matchGlob` and `apply`; `resolve` walks ancestor directories with libc reads.

const std = @import("std");

pub const IndentStyle = enum { tab, space };
pub const EndOfLine = enum { lf, crlf };

pub const Props = struct {
    indent_style: ?IndentStyle = null,
    /// 1..16. `indent_size = tab` becomes `tab_width` when that is set.
    indent_size: ?u8 = null,
    /// 1..16.
    tab_width: ?u8 = null,
    end_of_line: ?EndOfLine = null,
    trim_trailing_whitespace: ?bool = null,
    insert_final_newline: ?bool = null,
};

const max_file_size = 256 * 1024;
const max_depth = 64;
const config_name = "/.editorconfig";

/// Properties accumulated so far. `decided` has one bit per `Props` field and
/// marks fields a closer file already settled (a value or an explicit `unset`),
/// so a parent file cannot refill them.
const State = struct {
    props: Props = .{},
    decided: u8 = 0,
    /// `indent_size = tab` seen and not yet replaced by `tab_width`.
    size_tab: bool = false,
};

fn bit(comptime name: []const u8) u8 {
    inline for (@typeInfo(Props).@"struct".field_names, 0..) |n, i| {
        if (comptime std.mem.eql(u8, n, name)) return @as(u8, 1) << i;
    }
    @compileError("no such property");
}

/// Resolves .editorconfig properties for `abs_file_path` by walking ancestor directories
/// up to root `/` or the first `.editorconfig` with `root = true` (closer directories win).
pub fn resolve(gpa: std.mem.Allocator, abs_file_path: []const u8) Props {
    var st: State = .{};
    var dir_end = std.mem.lastIndexOfScalar(u8, abs_file_path, '/') orelse return .{};
    if (dir_end + 1 >= abs_file_path.len) return .{};
    var depth: usize = 0;
    while (depth < max_depth) : (depth += 1) {
        const dir = abs_file_path[0..dir_end];
        const rel = abs_file_path[dir_end + 1 ..];
        if (readConfig(gpa, dir)) |content| {
            defer gpa.free(content);
            var loc: State = .{};
            const is_root = parseInto(content, rel, &loc);
            merge(&st, loc);
            if (is_root) break;
        }
        if (dir_end == 0) break;
        dir_end = std.mem.lastIndexOfScalar(u8, abs_file_path[0..dir_end], '/') orelse break;
    }
    finalize(&st);
    return st.props;
}

/// Reads `<dir>/.editorconfig`; null when absent, unreadable, or over 256 KB.
fn readConfig(gpa: std.mem.Allocator, dir: []const u8) ?[]u8 {
    var path: [1024]u8 = undefined;
    if (dir.len + config_name.len >= path.len) return null;
    @memcpy(path[0..dir.len], dir);
    @memcpy(path[dir.len..][0..config_name.len], config_name);
    path[dir.len + config_name.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&path);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const r = std.c.read(fd, &chunk, chunk.len);
        if (r < 0) {
            list.deinit(gpa);
            return null;
        }
        if (r == 0) break;
        const n: usize = @intCast(r);
        if (list.items.len + n > max_file_size) {
            list.deinit(gpa);
            return null;
        }
        list.appendSlice(gpa, chunk[0..n]) catch {
            list.deinit(gpa);
            return null;
        };
    }
    return list.toOwnedSlice(gpa) catch {
        list.deinit(gpa);
        return null;
    };
}

/// Applies one `.editorconfig` file's `content` (whose directory is `dir`) to
/// `rel_path` (path relative to `dir`, `/` separated). Later matching sections
/// override earlier ones; fields already non-null in `props` are kept (a closer
/// file's values). Returns whether `root = true` was seen.
pub fn apply(content: []const u8, rel_path: []const u8, props: *Props) bool {
    var st: State = .{ .props = props.* };
    inline for (@typeInfo(Props).@"struct".field_names, 0..) |fname, i| {
        if (@field(props.*, fname) != null) st.decided |= @as(u8, 1) << i;
    }
    var loc: State = .{};
    const is_root = parseInto(content, rel_path, &loc);
    merge(&st, loc);
    finalize(&st);
    props.* = st.props;
    return is_root;
}

fn merge(dst: *State, src: State) void {
    inline for (@typeInfo(Props).@"struct".field_names, 0..) |fname, i| {
        const b = @as(u8, 1) << i;
        if (dst.decided & b == 0 and src.decided & b != 0) {
            @field(dst.props, fname) = @field(src.props, fname);
            dst.decided |= b;
            if (comptime std.mem.eql(u8, fname, "indent_size")) dst.size_tab = src.size_tab;
        }
    }
}

fn finalize(st: *State) void {
    if (st.size_tab) {
        st.props.indent_size = st.props.tab_width;
        st.size_tab = false;
    }
}

fn parseInto(content_in: []const u8, rel_path: []const u8, loc: *State) bool {
    var content = content_in;
    if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) content = content[3..];
    var is_root = false;
    var in_section = false;
    var matched = false;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            const close = std.mem.lastIndexOfScalar(u8, line, ']') orelse continue;
            in_section = true;
            matched = matchGlob(line[1..close], rel_path);
            continue;
        }
        const sep = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..sep], " \t");
        const val = std.mem.trim(u8, line[sep + 1 ..], " \t");
        if (!in_section) {
            if (std.ascii.eqlIgnoreCase(key, "root")) is_root = std.ascii.eqlIgnoreCase(val, "true");
            continue;
        }
        if (matched) setKey(loc, key, val);
    }
    return is_root;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn setKey(st: *State, key: []const u8, val: []const u8) void {
    const unset = eq(val, "unset");
    if (eq(key, "indent_style")) {
        if (unset) st.props.indent_style = null else if (eq(val, "tab")) st.props.indent_style = .tab else if (eq(val, "space")) st.props.indent_style = .space else return;
        st.decided |= bit("indent_style");
    } else if (eq(key, "indent_size")) {
        if (unset) {
            st.props.indent_size = null;
            st.size_tab = false;
        } else if (eq(val, "tab")) {
            st.props.indent_size = null;
            st.size_tab = true;
        } else if (parseSize(val)) |n| {
            st.props.indent_size = n;
            st.size_tab = false;
        } else return;
        st.decided |= bit("indent_size");
    } else if (eq(key, "tab_width")) {
        if (unset) st.props.tab_width = null else if (parseSize(val)) |n| st.props.tab_width = n else return;
        st.decided |= bit("tab_width");
    } else if (eq(key, "end_of_line")) {
        if (unset) st.props.end_of_line = null else if (eq(val, "lf")) st.props.end_of_line = .lf else if (eq(val, "crlf")) st.props.end_of_line = .crlf else return;
        st.decided |= bit("end_of_line");
    } else if (eq(key, "trim_trailing_whitespace")) {
        st.props.trim_trailing_whitespace = parseBool(val, unset) catch return;
        st.decided |= bit("trim_trailing_whitespace");
    } else if (eq(key, "insert_final_newline")) {
        st.props.insert_final_newline = parseBool(val, unset) catch return;
        st.decided |= bit("insert_final_newline");
    }
}

/// `unset` gives null; anything but true or false is rejected.
fn parseBool(val: []const u8, unset: bool) error{Invalid}!?bool {
    if (unset) return null;
    if (eq(val, "true")) return true;
    if (eq(val, "false")) return false;
    return error.Invalid;
}

fn parseSize(val: []const u8) ?u8 {
    const n = std.fmt.parseInt(u32, val, 10) catch return null;
    if (n == 0) return null;
    return @intCast(@min(n, 16));
}

const Cont = struct { p: []const u8, next: ?*const Cont };

/// EditorConfig glob matcher. A pattern without `/` matches the basename at any
/// depth; a leading `/` or any inner `/` anchors it to the config's directory.
/// `**/` may also match nothing, so `src/**/*.py` matches `src/a.py`.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    if (pattern.len > 0 and pattern[0] == '/') return m(pattern[1..], null, path);
    if (std.mem.indexOfScalar(u8, pattern, '/') != null) return m(pattern, null, path);
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| path[i + 1 ..] else path;
    return m(pattern, null, base);
}

fn m(p: []const u8, cont: ?*const Cont, s: []const u8) bool {
    if (p.len == 0) {
        if (cont) |c| return m(c.p, c.next, s);
        return s.len == 0;
    }
    switch (p[0]) {
        '\\' => {
            if (p.len < 2) return s.len > 0 and s[0] == '\\' and m(p[1..], cont, s[1..]);
            return s.len > 0 and s[0] == p[1] and m(p[2..], cont, s[1..]);
        },
        '?' => return s.len > 0 and s[0] != '/' and m(p[1..], cont, s[1..]),
        '*' => {
            if (p.len > 1 and p[1] == '*') {
                var rest = p[2..];
                while (rest.len > 0 and rest[0] == '*') rest = rest[1..];
                if (rest.len > 0 and rest[0] == '/' and m(rest[1..], cont, s)) return true;
                var k: usize = 0;
                while (k <= s.len) : (k += 1) if (m(rest, cont, s[k..])) return true;
                return false;
            }
            var k: usize = 0;
            while (true) : (k += 1) {
                if (m(p[1..], cont, s[k..])) return true;
                if (k >= s.len or s[k] == '/') return false;
            }
        },
        '[' => {
            const close = std.mem.indexOfScalarPos(u8, p, 2, ']') orelse return literal(p, cont, s);
            if (s.len == 0 or s[0] == '/') return false;
            return classHas(p[1..close], s[0]) and m(p[close + 1 ..], cont, s[1..]);
        },
        '{' => {
            const close = braceEnd(p) orelse return literal(p, cont, s);
            const body = p[1..close];
            const rest = p[close + 1 ..];
            if (numRange(body)) |r| return matchRange(r[0], r[1], rest, cont, s);
            if (!hasTopComma(body)) return literal(p, cont, s);
            const next: Cont = .{ .p = rest, .next = cont };
            var i: usize = 0;
            var start: usize = 0;
            var depth: usize = 0;
            while (i <= body.len) : (i += 1) {
                if (i < body.len) switch (body[i]) {
                    '\\' => {
                        i += 1;
                        continue;
                    },
                    '{' => depth += 1,
                    '}' => depth -|= 1,
                    ',' => if (depth != 0) continue,
                    else => continue,
                };
                if (i == body.len or (body[i] == ',' and depth == 0)) {
                    if (m(body[start..i], &next, s)) return true;
                    start = i + 1;
                }
            }
            return false;
        },
        else => return s.len > 0 and s[0] == p[0] and m(p[1..], cont, s[1..]),
    }
}

/// Matches the first pattern byte literally.
fn literal(p: []const u8, cont: ?*const Cont, s: []const u8) bool {
    return s.len > 0 and s[0] == p[0] and m(p[1..], cont, s[1..]);
}

/// Index of the `}` closing the `{` at p[0], honoring nesting and escapes.
fn braceEnd(p: []const u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < p.len) : (i += 1) switch (p[i]) {
        '\\' => i += 1,
        '{' => depth += 1,
        '}' => {
            depth -= 1;
            if (depth == 0) return i;
        },
        else => {},
    };
    return null;
}

fn hasTopComma(body: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < body.len) : (i += 1) switch (body[i]) {
        '\\' => i += 1,
        '{' => depth += 1,
        '}' => depth -|= 1,
        ',' => if (depth == 0) return true,
        else => {},
    };
    return false;
}

fn numRange(body: []const u8) ?[2]i64 {
    const dots = std.mem.indexOf(u8, body, "..") orelse return null;
    const a = std.fmt.parseInt(i64, body[0..dots], 10) catch return null;
    const b = std.fmt.parseInt(i64, body[dots + 2 ..], 10) catch return null;
    return .{ @min(a, b), @max(a, b) };
}

fn matchRange(lo: i64, hi: i64, rest: []const u8, cont: ?*const Cont, s: []const u8) bool {
    var digits_at: usize = 0;
    if (s.len > 0 and s[0] == '-') digits_at = 1;
    var end = digits_at;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    var len = end;
    while (len > digits_at) : (len -= 1) {
        const v = std.fmt.parseInt(i64, s[0..len], 10) catch continue;
        if (v >= lo and v <= hi and m(rest, cont, s[len..])) return true;
    }
    return false;
}

/// `body` is the text between `[` and `]`; `!` negates; `a-z` is a range.
fn classHas(body_in: []const u8, c: u8) bool {
    var body = body_in;
    var negate = false;
    if (body.len > 0 and body[0] == '!') {
        negate = true;
        body = body[1..];
    }
    var hit = false;
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        var lo = body[i];
        if (lo == '\\' and i + 1 < body.len) {
            i += 1;
            lo = body[i];
        }
        if (i + 2 < body.len and body[i + 1] == '-') {
            const hi = body[i + 2];
            if (c >= lo and c <= hi) hit = true;
            i += 2;
        } else if (c == lo) hit = true;
    }
    return hit != negate;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "glob: star and basename" {
    try testing.expect(matchGlob("*.zig", "main.zig"));
    try testing.expect(matchGlob("*.zig", "src/deep/main.zig"));
    try testing.expect(!matchGlob("*.zig", "main.zig.bak"));
    try testing.expect(matchGlob("*", "a/b/c"));
    try testing.expect(matchGlob("Makefile", "Makefile"));
    try testing.expect(matchGlob("Makefile", "sub/Makefile"));
    try testing.expect(!matchGlob("Makefile", "Makefile2"));
    try testing.expect(!matchGlob("Makefile", "xMakefile"));
}

test "glob: slash anchors" {
    try testing.expect(matchGlob("/a.txt", "a.txt"));
    try testing.expect(!matchGlob("/a.txt", "d/a.txt"));
    try testing.expect(matchGlob("src/*.py", "src/a.py"));
    try testing.expect(!matchGlob("src/*.py", "src/x/a.py"));
    try testing.expect(!matchGlob("src/*.py", "top/src/a.py"));
}

test "glob: double star" {
    try testing.expect(matchGlob("src/**/*.py", "src/a.py"));
    try testing.expect(matchGlob("src/**/*.py", "src/x/a.py"));
    try testing.expect(matchGlob("src/**/*.py", "src/x/y/a.py"));
    try testing.expect(!matchGlob("src/**/*.py", "lib/x/a.py"));
    try testing.expect(matchGlob("**.js", "a/b/c.js"));
    try testing.expect(matchGlob("a/**", "a/b/c"));
    try testing.expect(!matchGlob("a/**", "b/c"));
}

test "glob: question mark and classes" {
    try testing.expect(matchGlob("[a-c]?.txt", "bx.txt"));
    try testing.expect(!matchGlob("[a-c]?.txt", "dx.txt"));
    try testing.expect(!matchGlob("[a-c]?.txt", "b.txt"));
    try testing.expect(matchGlob("[!a-c].txt", "d.txt"));
    try testing.expect(!matchGlob("[!a-c].txt", "a.txt"));
    try testing.expect(matchGlob("[abc].md", "c.md"));
    try testing.expect(matchGlob("a?c", "abc"));
    try testing.expect(!matchGlob("a?c", "a/c"));
    try testing.expect(matchGlob("[", "["));
    try testing.expect(matchGlob("a[b", "a[b"));
}

test "glob: braces" {
    try testing.expect(matchGlob("*.{js,ts}", "x.js"));
    try testing.expect(matchGlob("*.{js,ts}", "dir/x.ts"));
    try testing.expect(!matchGlob("*.{js,ts}", "x.rs"));
    try testing.expect(matchGlob("{a,b}{1,2}.txt", "b2.txt"));
    try testing.expect(!matchGlob("{a,b}{1,2}.txt", "c2.txt"));
    try testing.expect(matchGlob("{a,{b,c}d}.x", "cd.x"));
    try testing.expect(matchGlob("{a,{b,c}d}.x", "a.x"));
    try testing.expect(!matchGlob("{a,{b,c}d}.x", "b.x"));
    try testing.expect(matchGlob("src/{x,y/z}/f", "src/y/z/f"));
    try testing.expect(matchGlob("{single}", "{single}"));
    try testing.expect(matchGlob("{", "{"));
    try testing.expect(matchGlob("{a,}x", "x"));
}

test "glob: numeric ranges" {
    try testing.expect(matchGlob("{1..3}.txt", "2.txt"));
    try testing.expect(matchGlob("{1..3}.txt", "1.txt"));
    try testing.expect(matchGlob("{1..3}.txt", "3.txt"));
    try testing.expect(!matchGlob("{1..3}.txt", "4.txt"));
    try testing.expect(!matchGlob("{1..3}.txt", "0.txt"));
    try testing.expect(matchGlob("f{-2..2}", "f-1"));
    try testing.expect(matchGlob("f{10..12}", "f11"));
    try testing.expect(!matchGlob("f{10..12}", "f13"));
    try testing.expect(matchGlob("{3..1}", "2"));
}

test "glob: escapes" {
    try testing.expect(matchGlob("a\\*b", "a*b"));
    try testing.expect(!matchGlob("a\\*b", "axb"));
    try testing.expect(matchGlob("\\[x\\]", "[x]"));
    try testing.expect(matchGlob("{a\\,b,c}", "a,b"));
    try testing.expect(!matchGlob("{a\\,b,c}", "a"));
}

test "apply: basic properties" {
    const src =
        \\root = true
        \\
        \\[*]
        \\indent_style = space
        \\indent_size = 4
        \\end_of_line = lf
        \\trim_trailing_whitespace = true
        \\insert_final_newline = true
        \\tab_width = 8
    ;
    var p: Props = .{};
    try testing.expect(apply(src, "a.zig", &p));
    try testing.expectEqual(IndentStyle.space, p.indent_style.?);
    try testing.expectEqual(@as(u8, 4), p.indent_size.?);
    try testing.expectEqual(@as(u8, 8), p.tab_width.?);
    try testing.expectEqual(EndOfLine.lf, p.end_of_line.?);
    try testing.expectEqual(true, p.trim_trailing_whitespace.?);
    try testing.expectEqual(true, p.insert_final_newline.?);
}

test "apply: no root, no matching section" {
    var p: Props = .{};
    try testing.expect(!apply("[*.md]\nindent_size = 2\n", "a.zig", &p));
    try testing.expectEqual(@as(?u8, null), p.indent_size);
}

test "apply: later sections override earlier ones" {
    const src =
        \\[*]
        \\indent_size = 2
        \\indent_style = space
        \\[*.go]
        \\indent_style = tab
        \\[Makefile]
        \\indent_style = tab
    ;
    var p: Props = .{};
    _ = apply(src, "x/main.go", &p);
    try testing.expectEqual(IndentStyle.tab, p.indent_style.?);
    try testing.expectEqual(@as(u8, 2), p.indent_size.?);
    var q: Props = .{};
    _ = apply(src, "main.zig", &q);
    try testing.expectEqual(IndentStyle.space, q.indent_style.?);
}

test "apply: existing props from a closer file win" {
    var p: Props = .{ .indent_size = 8 };
    _ = apply("[*]\nindent_size = 2\nindent_style = tab\n", "a", &p);
    try testing.expectEqual(@as(u8, 8), p.indent_size.?);
    try testing.expectEqual(IndentStyle.tab, p.indent_style.?);
}

test "apply: indent_size = tab" {
    var p: Props = .{};
    _ = apply("[*]\nindent_size = tab\ntab_width = 4\n", "a", &p);
    try testing.expectEqual(@as(u8, 4), p.indent_size.?);
    // order independent
    var q: Props = .{};
    _ = apply("[*]\ntab_width = 3\nindent_size = TAB\n", "a", &q);
    try testing.expectEqual(@as(u8, 3), q.indent_size.?);
    // no tab_width: stays null
    var r: Props = .{};
    _ = apply("[*]\nindent_size = tab\n", "a", &r);
    try testing.expectEqual(@as(?u8, null), r.indent_size);
    // a later numeric size replaces tab
    var s: Props = .{};
    _ = apply("[*]\nindent_size = tab\n[*.zig]\nindent_size = 2\ntab_width = 6\n", "a.zig", &s);
    try testing.expectEqual(@as(u8, 2), s.indent_size.?);
}

test "apply: clamping and invalid values" {
    var p: Props = .{};
    _ = apply("[*]\nindent_size = 99\ntab_width = 0\nindent_style = bogus\nend_of_line = cr\ntrim_trailing_whitespace = maybe\n", "a", &p);
    try testing.expectEqual(@as(u8, 16), p.indent_size.?);
    try testing.expectEqual(@as(?u8, null), p.tab_width);
    try testing.expectEqual(@as(?IndentStyle, null), p.indent_style);
    try testing.expectEqual(@as(?EndOfLine, null), p.end_of_line);
    try testing.expectEqual(@as(?bool, null), p.trim_trailing_whitespace);
    var q: Props = .{};
    _ = apply("[*]\nindent_size = -3\ntab_width = abc\n", "a", &q);
    try testing.expectEqual(@as(?u8, null), q.indent_size);
    try testing.expectEqual(@as(?u8, null), q.tab_width);
}

test "apply: unset" {
    var p: Props = .{};
    _ = apply("[*]\nindent_size = 4\nindent_style = tab\n[*.md]\nindent_size = unset\nindent_style = UNSET\n", "a.md", &p);
    try testing.expectEqual(@as(?u8, null), p.indent_size);
    try testing.expectEqual(@as(?IndentStyle, null), p.indent_style);
    var q: Props = .{};
    _ = apply("[*]\nindent_size = 4\n[*.md]\nindent_size = unset\n", "a.zig", &q);
    try testing.expectEqual(@as(u8, 4), q.indent_size.?);
}

test "apply: unset blocks parent files in resolve state" {
    var st: State = .{};
    var child: State = .{};
    _ = parseInto("[*]\nindent_size = unset\n", "a", &child);
    merge(&st, child);
    var parent: State = .{};
    _ = parseInto("[*]\nindent_size = 4\ntab_width = 2\n", "a", &parent);
    merge(&st, parent);
    finalize(&st);
    try testing.expectEqual(@as(?u8, null), st.props.indent_size);
    try testing.expectEqual(@as(u8, 2), st.props.tab_width.?);
}

test "apply: comments, case, whitespace, CRLF" {
    const src = "# top\r\n; also\r\nRoot = TRUE\r\n\r\n[*.ZIG]\r\n  # inner\r\n  Indent_Style   =   Space  \r\n; x\r\nEND_OF_LINE=CRLF\r\n";
    var p: Props = .{};
    try testing.expect(apply(src, "a.ZIG", &p));
    try testing.expectEqual(IndentStyle.space, p.indent_style.?);
    try testing.expectEqual(EndOfLine.crlf, p.end_of_line.?);
    var q: Props = .{};
    _ = apply(src, "a.zig", &q); // globs are case sensitive
    try testing.expectEqual(@as(?IndentStyle, null), q.indent_style);
}

test "apply: BOM" {
    var p: Props = .{};
    try testing.expect(apply("\xEF\xBB\xBFroot = true\n[*]\nindent_size = 3\n", "a", &p));
    try testing.expectEqual(@as(u8, 3), p.indent_size.?);
    var q: Props = .{};
    _ = apply("\xEF\xBB\xBF[*]\nindent_size = 5\n", "a", &q);
    try testing.expectEqual(@as(u8, 5), q.indent_size.?);
}

test "apply: root only counts before the first section" {
    var p: Props = .{};
    try testing.expect(!apply("[*]\nroot = true\n", "a", &p));
    try testing.expect(!apply("root = false\n", "a", &p));
}

test "apply: section header edge cases" {
    var p: Props = .{};
    _ = apply("[*.{js,ts}]\nindent_size = 2\n[ broken\nindent_size = 9\n", "a.ts", &p);
    // "[ broken" is not a header, so its key line stays in the previous section
    try testing.expectEqual(@as(u8, 9), p.indent_size.?);
    var q: Props = .{};
    _ = apply("[/lib/*.c]\nindent_size = 8\n", "lib/x.c", &q);
    try testing.expectEqual(@as(u8, 8), q.indent_size.?);
}

test "apply: child overrides parent across files" {
    var p: Props = .{};
    const child_root = apply("[*.py]\nindent_size = 2\n", "x.py", &p);
    try testing.expect(!child_root);
    const parent_root = apply("root = true\n[*]\nindent_size = 8\nindent_style = space\n", "sub/x.py", &p);
    try testing.expect(parent_root);
    try testing.expectEqual(@as(u8, 2), p.indent_size.?);
    try testing.expectEqual(IndentStyle.space, p.indent_style.?);
}

fn mkdir(path: [:0]const u8) !void {
    if (std.c.mkdir(path, 0o755) != 0) return error.MkdirFailed;
}

fn writeFile(path: [:0]const u8, data: []const u8) !void {
    const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(std.c.mode_t, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    var n: usize = 0;
    while (n < data.len) {
        const r = std.c.write(fd, data[n..].ptr, data.len - n);
        if (r <= 0) return error.WriteFailed;
        n += @intCast(r);
    }
}

test "resolve: walks ancestors, closer wins, root stops" {
    const gpa = testing.allocator;
    var base_buf: [64]u8 = undefined;
    const tmpl = "/tmp/ze-ec-XXXXXX";
    @memcpy(base_buf[0..tmpl.len], tmpl);
    base_buf[tmpl.len] = 0;
    const base_z: [*:0]u8 = @ptrCast(&base_buf);
    if (mkdtemp(base_z) == null) return error.SkipZigTest;
    const base: []const u8 = base_buf[0..tmpl.len];

    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    var b4: [128]u8 = undefined;
    var b5: [128]u8 = undefined;
    const top_cfg = try std.fmt.bufPrintSentinel(&b1, "{s}/.editorconfig", .{base}, 0);
    const sub = try std.fmt.bufPrintSentinel(&b2, "{s}/sub", .{base}, 0);
    const sub_cfg = try std.fmt.bufPrintSentinel(&b3, "{s}/sub/.editorconfig", .{base}, 0);
    const file = try std.fmt.bufPrint(&b4, "{s}/sub/a.py", .{base});
    const top_only = try std.fmt.bufPrint(&b5, "{s}/b.py", .{base});
    defer {
        _ = std.c.unlink(sub_cfg);
        _ = std.c.unlink(top_cfg);
        _ = std.c.rmdir(sub);
        _ = std.c.rmdir(base_z);
    }

    try mkdir(sub);
    try writeFile(top_cfg, "root = true\n[*]\nindent_style = tab\ntab_width = 4\nindent_size = 8\n");
    try writeFile(sub_cfg, "[*.py]\nindent_size = tab\nindent_style = space\n");

    const p = resolve(gpa, file);
    try testing.expectEqual(IndentStyle.space, p.indent_style.?);
    try testing.expectEqual(@as(u8, 4), p.indent_size.?); // child `tab` -> parent tab_width
    try testing.expectEqual(@as(u8, 4), p.tab_width.?);

    const q = resolve(gpa, top_only);
    try testing.expectEqual(IndentStyle.tab, q.indent_style.?);
    try testing.expectEqual(@as(u8, 8), q.indent_size.?);

    // missing file or no directory part resolves to defaults
    const none = resolve(gpa, "/tmp/ze-ec-does-not-exist/x.py");
    try testing.expectEqual(@as(?u8, null), none.indent_size);
    try testing.expectEqual(Props{}, resolve(gpa, "relative"));
}

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
