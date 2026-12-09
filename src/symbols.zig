//! In-file symbol and heading outline for Jump to Symbol. One pass over the
//! text, line by line, with just enough lexing (comments, strings, fences)
//! to keep commented-out and quoted code out of the list. Names are slices
//! of the source text, so nothing is copied.
const std = @import("std");
const syntax = @import("syntax.zig");

pub const Kind = enum(u8) {
    function,
    type,
    /// Markdown heading, TOML/INI `[section]`, CSS selector or at-rule.
    section,
    /// Top-level JSON/YAML key.
    key,
};

pub const Symbol = struct {
    /// A slice of the scanned text.
    name: []const u8,
    kind: Kind,
    /// 0-based line index.
    line: u32,
    /// Byte offset of `name` in the text.
    offset: u32,
    /// 0 for H1 and top-level symbols; one more per nesting level.
    depth: u8,
};

/// No file lists more than this many symbols, so a minified bundle stays cheap.
pub const max_symbols = 4096;

const Family = enum { markdown, zig, python, rust, go, js, clike, ruby, lua, shell, toml, ini, json, yaml, css };

fn familyOf(lang_name: []const u8) ?Family {
    const table = [_]struct { []const u8, Family }{
        .{ "Markdown", .markdown },    .{ "Zig", .zig },         .{ "Python", .python },     .{ "Rust", .rust },
        .{ "Go", .go },                .{ "JavaScript", .js },   .{ "TypeScript", .js },     .{ "Swift", .clike },
        .{ "Dart", .clike },           .{ "Kotlin", .clike },    .{ "Java", .clike },        .{ "C#", .clike },
        .{ "C", .clike },              .{ "C++", .clike },       .{ "Objective-C", .clike }, .{ "PHP", .clike },
        .{ "Ruby", .ruby },            .{ "Lua", .lua },         .{ "Shell", .shell },       .{ "Fish", .shell },
        .{ "TOML", .toml },            .{ "INI", .ini },         .{ "JSON", .json },         .{ "YAML", .yaml },
        .{ "CSS", .css },
    };
    for (table) |e| if (std.ascii.eqlIgnoreCase(e[0], lang_name)) return e[1];
    return null;
}

/// Appends the symbols of `text` to `out`, at most `max_symbols` of them.
/// `lang_name` is a name from `syntax.languages`; any other language yields
/// nothing. The names point into `text`, which must outlive `out`'s use.
pub fn scan(gpa: std.mem.Allocator, text: []const u8, lang: *const syntax.Lang, lang_name: []const u8, out: *std.ArrayList(Symbol)) !void {
    const fam = familyOf(lang_name) orelse return;
    var sink: Sink = .{
        .gpa = gpa,
        .out = out,
        .text = text[0..@min(text.len, std.math.maxInt(u32))],
        .start_len = out.items.len,
    };
    switch (fam) {
        .markdown => try scanMarkdown(&sink),
        .json => try scanJson(&sink),
        .css => try scanCss(&sink),
        .yaml => try scanYaml(&sink),
        .toml, .ini => try scanSections(&sink, fam == .toml),
        else => try scanCode(&sink, lang, fam),
    }
}

const Hit = struct { name: []const u8, kind: Kind };

const Sink = struct {
    gpa: std.mem.Allocator,
    out: *std.ArrayList(Symbol),
    text: []const u8,
    start_len: usize,

    fn full(self: *const Sink) bool {
        return self.out.items.len - self.start_len >= max_symbols;
    }

    fn add(self: *Sink, name: []const u8, kind: Kind, line: usize, depth: usize) !void {
        if (name.len == 0 or self.full()) return;
        try self.out.append(self.gpa, .{
            .name = name,
            .kind = kind,
            .line = @intCast(line),
            .offset = @intCast(@intFromPtr(name.ptr) - @intFromPtr(self.text.ptr)),
            .depth = @intCast(@min(depth, 255)),
        });
    }
};

// ---------------------------------------------------------------- helpers

fn isIdentByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c >= 0x80;
}

fn skipWs(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return s[i..];
}

fn trimEndWs(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r");
}

fn startsWith(s: []const u8, p: []const u8) bool {
    return std.mem.startsWith(u8, s, p);
}

fn nameLen(t: []const u8, extra: []const u8) usize {
    var i: usize = 0;
    while (i < t.len and (isIdentByte(t[i]) or std.mem.indexOfScalar(u8, extra, t[i]) != null)) i += 1;
    return i;
}

fn ident(t: []const u8) []const u8 {
    return t[0..nameLen(t, "")];
}

/// Eats the word `w` and the blanks after it; the word must end there.
fn eatWord(s: *[]const u8, w: []const u8) bool {
    if (!startsWith(s.*, w)) return false;
    const rest = s.*[w.len..];
    if (rest.len > 0 and isIdentByte(rest[0])) return false;
    s.* = skipWs(rest);
    return true;
}

/// Eats a modifier that is followed by a blank and a name, so `get(` stays a name.
fn eatMod(s: *[]const u8, w: []const u8) bool {
    if (!startsWith(s.*, w)) return false;
    const r = s.*[w.len..];
    if (r.len == 0 or (r[0] != ' ' and r[0] != '\t')) return false;
    const n = skipWs(r);
    if (n.len == 0 or !(isIdentByte(n[0]) or n[0] == '*')) return false;
    s.* = n;
    return true;
}

/// The index just past the quote that closes the one at `i`, or the end.
fn skipQuoted(s: []const u8, i: usize) usize {
    const q = s[i];
    var j = i + 1;
    while (j < s.len) {
        if (s[j] == '\\') {
            j += 2;
        } else if (s[j] == q) {
            return j + 1;
        } else j += 1;
    }
    return s.len;
}

/// The index of the bracket that closes `s[0]`, which is `open`.
fn matchClose(s: []const u8, open: u8, close: u8) ?usize {
    var d: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (open == '(' and (c == '"' or c == '\'')) {
            i = skipQuoted(s, i) - 1;
            continue;
        }
        if (c == open) {
            d += 1;
        } else if (c == close and !(close == '>' and i > 0 and (s[i - 1] == '-' or s[i - 1] == '='))) {
            d -= 1;
            if (d == 0) return i;
        }
    }
    return null;
}

fn isControl(w: []const u8) bool {
    const words = [_][]const u8{
        "if",    "else",  "for",    "while",  "switch", "return", "case",  "catch",        "new",     "throw",
        "using", "sizeof", "do",    "goto",   "typeof", "await",  "yield", "break",        "continue", "lock",
        "synchronized", "foreach", "elif", "unless", "super", "with", "try", "finally", "function",
    };
    for (words) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}

// ---------------------------------------------------------- line lexer state

/// What is open across lines (block comment, triple-quoted or backtick
/// string) and how deep the braces are.
const Ctx = struct {
    block: bool = false,
    triple: u8 = 0,
    tick: bool = false,
    braces: u32 = 0,

    fn open(c: *const Ctx) bool {
        return c.block or c.triple != 0 or c.tick;
    }

    fn scan(c: *Ctx, lang: *const syntax.Lang, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) {
            const ch = line[i];
            if (c.block) {
                if (ch == '*' and i + 1 < line.len and line[i + 1] == '/') {
                    c.block = false;
                    i += 2;
                } else i += 1;
                continue;
            }
            if (c.triple != 0) {
                if (ch == '\\') {
                    i += 2;
                } else if (ch == c.triple and i + 2 < line.len and line[i + 1] == ch and line[i + 2] == ch) {
                    c.triple = 0;
                    i += 3;
                } else i += 1;
                continue;
            }
            if (c.tick) {
                if (ch == '\\' and !lang.raw_backtick) {
                    i += 2;
                    continue;
                }
                if (ch == '`') c.tick = false;
                i += 1;
                continue;
            }
            if (lang.triple and (ch == '"' or ch == '\'') and i + 2 < line.len and line[i + 1] == ch and line[i + 2] == ch) {
                c.triple = ch;
                i += 3;
                continue;
            }
            if (lang.block_comment and ch == '/' and i + 1 < line.len and line[i + 1] == '*') {
                c.block = true;
                i += 2;
                continue;
            }
            if (lang.line_comment.len > 0 and startsWith(line[i..], lang.line_comment) and boundaryOk(lang, line, i)) return;
            switch (ch) {
                '"', '\'' => {
                    if (ch == '\'' and lang.lifetimes) {
                        if (i + 1 < line.len and line[i + 1] == '\\') {
                            i = if (std.mem.indexOfScalarPos(u8, line, i + 2, '\'')) |e| e + 1 else line.len;
                        } else if (i + 2 < line.len and line[i + 2] == '\'') {
                            i += 3;
                        } else i += 1;
                    } else i = skipQuoted(line, i);
                },
                '`' => {
                    if (lang.backtick) c.tick = true;
                    i += 1;
                },
                '{' => {
                    c.braces += 1;
                    i += 1;
                },
                '}' => {
                    if (c.braces > 0) c.braces -= 1;
                    i += 1;
                },
                else => i += 1,
            }
        }
    }
};

fn boundaryOk(lang: *const syntax.Lang, line: []const u8, i: usize) bool {
    if (lang.hash_boundary == .anywhere or i == 0) return true;
    const p = line[i - 1];
    return p == ' ' or p == '\t' or (lang.hash_boundary == .shell and p == ';');
}

/// Nesting by indentation: how many enclosing symbols are indented less.
const IndentStack = struct {
    items: [32]u32 = undefined,
    len: u8 = 0,

    fn depthFor(self: *IndentStack, indent: u32) u8 {
        while (self.len > 0 and self.items[self.len - 1] >= indent) self.len -= 1;
        const d = self.len;
        if (self.len < self.items.len) {
            self.items[self.len] = indent;
            self.len += 1;
        }
        return d;
    }
};

fn indentOf(line: []const u8) u32 {
    var w: u32 = 0;
    for (line) |c| {
        if (c == ' ') {
            w += 1;
        } else if (c == '\t') {
            w += 4;
        } else break;
    }
    return w;
}

// ------------------------------------------------------------ code families

fn scanCode(sink: *Sink, lang: *const syntax.Lang, fam: Family) !void {
    var ctx: Ctx = .{};
    var stack: IndentStack = .{};
    const by_indent = switch (fam) {
        .python, .ruby, .lua, .shell => true,
        else => false,
    };
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, sink.text, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (sink.full()) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        const s = skipWs(line);
        if (lang.line_string.len > 0 and startsWith(s, lang.line_string)) continue;
        const commented = s.len > 0 and ((lang.line_comment.len > 0 and startsWith(s, lang.line_comment)) or
            (lang.block_comment and startsWith(s, "/*")));
        if (s.len > 0 and !commented and !ctx.open()) {
            const hit: ?Hit = switch (fam) {
                .zig => zigLine(s),
                .python => pythonLine(s),
                .rust => rustLine(s),
                .go => if (line.len == s.len) goLine(s) else null,
                .js => jsLine(s, ctx.braces),
                .clike => clikeLine(s, ctx.braces),
                .ruby => rubyLine(s),
                .lua => luaLine(s),
                .shell => shellLine(s),
                else => unreachable,
            };
            if (hit) |h| {
                const d: usize = if (by_indent) stack.depthFor(indentOf(line)) else ctx.braces;
                try sink.add(h.name, h.kind, line_no, d);
            }
        }
        ctx.scan(lang, line);
    }
}

fn zigLine(s: []const u8) ?Hit {
    var t = s;
    while (eatWord(&t, "pub") or eatWord(&t, "export") or eatWord(&t, "inline") or eatWord(&t, "noinline")) {}
    if (eatWord(&t, "extern") and t.len > 0 and t[0] == '"') {
        const e = std.mem.indexOfScalar(u8, t[1..], '"') orelse return null;
        t = skipWs(t[e + 2 ..]);
    }
    if (eatWord(&t, "fn")) {
        const n = ident(t);
        if (n.len == 0 or !startsWith(skipWs(t[n.len..]), "(")) return null;
        return .{ .name = n, .kind = .function };
    }
    if (eatWord(&t, "const")) {
        const n = ident(t);
        if (n.len == 0) return null;
        var r = skipWs(t[n.len..]);
        if (!startsWith(r, "=")) return null;
        r = skipWs(r[1..]);
        _ = eatWord(&r, "packed") or eatWord(&r, "extern");
        for ([_][]const u8{ "struct", "enum", "union", "opaque" }) |k| {
            if (eatWord(&r, k)) return .{ .name = n, .kind = .type };
        }
        return null;
    }
    if (eatWord(&t, "test")) {
        if (t.len > 0 and t[0] == '"') {
            const e = std.mem.indexOfScalar(u8, t[1..], '"') orelse return null;
            return .{ .name = t[1..][0..e], .kind = .function };
        }
        const n = ident(t);
        if (n.len > 0) return .{ .name = n, .kind = .function };
    }
    return null;
}

fn pythonLine(s: []const u8) ?Hit {
    var t = s;
    _ = eatWord(&t, "async");
    if (eatWord(&t, "def")) {
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .function } else null;
    }
    if (eatWord(&t, "class")) {
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .type } else null;
    }
    return null;
}

fn rustLine(s: []const u8) ?Hit {
    var t = s;
    while (true) {
        if (eatWord(&t, "pub")) {
            if (t.len > 0 and t[0] == '(') {
                const e = std.mem.indexOfScalar(u8, t, ')') orelse return null;
                t = skipWs(t[e + 1 ..]);
            }
            continue;
        }
        if (eatWord(&t, "async") or eatWord(&t, "unsafe") or eatWord(&t, "const") or eatWord(&t, "default")) continue;
        if (eatWord(&t, "extern")) {
            if (t.len > 0 and t[0] == '"') {
                const e = std.mem.indexOfScalar(u8, t[1..], '"') orelse return null;
                t = skipWs(t[e + 2 ..]);
            }
            continue;
        }
        break;
    }
    if (eatWord(&t, "fn")) {
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .function } else null;
    }
    for ([_][]const u8{ "struct", "enum", "union", "trait", "mod" }) |k| {
        var u = t;
        if (eatWord(&u, k)) {
            const n = ident(u);
            return if (n.len > 0) .{ .name = n, .kind = .type } else null;
        }
    }
    if (eatWord(&t, "impl")) {
        var r = t;
        if (r.len > 0 and r[0] == '<') {
            const e = matchClose(r, '<', '>') orelse return null;
            r = skipWs(r[e + 1 ..]);
        }
        var end = r.len;
        if (std.mem.indexOf(u8, r, " where")) |w| end = @min(end, w);
        if (std.mem.indexOfScalar(u8, r, '{')) |b| end = @min(end, b);
        const name = trimEndWs(r[0..end]);
        return if (name.len > 0) .{ .name = name, .kind = .type } else null;
    }
    return null;
}

fn goLine(s: []const u8) ?Hit {
    var t = s;
    if (eatWord(&t, "func")) {
        if (t.len > 0 and t[0] == '(') {
            const e = matchClose(t, '(', ')') orelse return null;
            t = skipWs(t[e + 1 ..]);
        }
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .function } else null;
    }
    if (eatWord(&t, "type")) {
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .type } else null;
    }
    return null;
}

fn jsLine(s: []const u8, depth: usize) ?Hit {
    var t = s;
    while (eatWord(&t, "export") or eatWord(&t, "default") or eatWord(&t, "declare") or eatWord(&t, "abstract")) {}
    const base = t;
    _ = eatWord(&t, "async");
    if (eatWord(&t, "function")) {
        if (t.len > 0 and t[0] == '*') t = skipWs(t[1..]);
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .function } else null;
    }
    t = base;
    if (eatWord(&t, "class") or eatWord(&t, "interface")) {
        const n = ident(t);
        return if (n.len > 0) .{ .name = n, .kind = .type } else null;
    }
    var u = base;
    _ = eatWord(&u, "const");
    if (eatWord(&u, "enum")) {
        const n = ident(u);
        if (n.len > 0) return .{ .name = n, .kind = .type };
    }
    u = base;
    if (eatWord(&u, "type")) {
        const n = ident(u);
        const r = skipWs(u[n.len..]);
        if (n.len > 0 and r.len > 0 and (r[0] == '=' or r[0] == '<')) return .{ .name = n, .kind = .type };
    }
    u = base;
    if (depth == 0 and (eatWord(&u, "const") or eatWord(&u, "let") or eatWord(&u, "var"))) {
        if (jsAssigned(u)) |h| return h;
    }
    if (depth >= 1) return jsMethod(base);
    return null;
}

/// `name = function`, `name = (...) =>`, `name = x =>` after a declaration keyword.
fn jsAssigned(u: []const u8) ?Hit {
    const n = ident(u);
    if (n.len == 0) return null;
    var r = skipWs(u[n.len..]);
    if (r.len > 0 and r[0] == ':') r = r[std.mem.indexOfScalar(u8, r, '=') orelse return null ..];
    if (r.len == 0 or r[0] != '=' or startsWith(r, "==")) return null;
    r = skipWs(r[1..]);
    _ = eatWord(&r, "async");
    if (eatWord(&r, "function")) return .{ .name = n, .kind = .function };
    if (r.len > 0 and r[0] == '(') {
        const e = matchClose(r, '(', ')') orelse return null;
        if (std.mem.indexOf(u8, r[e + 1 ..], "=>") != null) return .{ .name = n, .kind = .function };
        return null;
    }
    const id = ident(r);
    if (id.len > 0 and startsWith(skipWs(r[id.len..]), "=>")) return .{ .name = n, .kind = .function };
    return null;
}

/// A class method head: `[modifiers] name(...) {`.
fn jsMethod(base: []const u8) ?Hit {
    var u = base;
    const mods = [_][]const u8{ "static", "async", "get", "set", "public", "private", "protected", "readonly", "override", "abstract" };
    outer: while (true) {
        for (mods) |m| if (eatMod(&u, m)) continue :outer;
        if (u.len > 1 and u[0] == '*') {
            u = skipWs(u[1..]);
            continue;
        }
        break;
    }
    const n = ident(u);
    if (n.len == 0 or isControl(n)) return null;
    var r = u[n.len..];
    if (r.len > 0 and r[0] == '?') r = r[1..];
    if (r.len > 0 and r[0] == '<') r = r[(matchClose(r, '<', '>') orelse return null) + 1 ..];
    if (r.len == 0 or r[0] != '(') return null;
    const e = matchClose(r, '(', ')') orelse return null;
    const tail = trimEndWs(skipWs(r[e + 1 ..]));
    if (tail.len == 0 or tail[tail.len - 1] != '{' or !(tail[0] == '{' or tail[0] == ':')) return null;
    return .{ .name = n, .kind = .function };
}

fn objcMethod(s: []const u8) ?Hit {
    if (s.len < 2 or (s[1] != ' ' and s[1] != '(') or s[s.len - 1] != '{') return null;
    const r = skipWs(s[1..]);
    if (r.len == 0 or r[0] != '(') return null;
    const e = matchClose(r, '(', ')') orelse return null;
    const n = ident(skipWs(r[e + 1 ..]));
    return if (n.len > 0) .{ .name = n, .kind = .function } else null;
}

fn typeFollows(r: []const u8, whole: []const u8) bool {
    if (whole[whole.len - 1] == ';') return false;
    if (r.len == 0) return true;
    const c = r[0];
    if (c == '*' or c == '&') return false;
    if (isIdentByte(c)) {
        for ([_][]const u8{ "extends", "implements", "where", "permits", "with", "on" }) |w| {
            if (startsWith(r, w) and (r.len == w.len or !isIdentByte(r[w.len]))) return true;
        }
        return false;
    }
    return true;
}

/// Swift, Dart, Kotlin, Java, C#, C, C++, Objective-C and PHP declarations.
fn clikeLine(s: []const u8, depth: usize) ?Hit {
    var t = s;
    if (t[0] == '#') return null;
    if (t[0] == '-' or t[0] == '+') return objcMethod(t);
    while (t.len > 0 and t[0] == '@') {
        for ([_][]const u8{ "@interface", "@implementation", "@protocol" }) |k| {
            if (startsWith(t, k) and (t.len == k.len or !isIdentByte(t[k.len]))) {
                const n = ident(skipWs(t[k.len..]));
                return if (n.len > 0) .{ .name = n, .kind = .type } else null;
            }
        }
        var n = 1 + nameLen(t[1..], ".");
        if (n < t.len and t[n] == '(') n += (matchClose(t[n..], '(', ')') orelse return null) + 1;
        t = skipWs(t[n..]);
    }
    if (t.len == 0 or t[0] == '}') return null;
    const base = t;
    const mods = [_][]const u8{
        "public",   "private",     "protected",  "internal",  "fileprivate", "open",     "static",   "final",     "abstract",
        "override", "sealed",      "data",       "inline",    "suspend",     "async",    "partial",  "virtual",   "extern",
        "export",   "readonly",    "required",   "convenience", "mutating",  "nonmutating", "lazy",  "indirect",  "companion",
        "inner",    "annotation",  "external",   "tailrec",   "operator",    "infix",    "unsafe",
    };
    outer: while (true) {
        for (mods) |m| if (eatWord(&t, m)) continue :outer;
        break;
    }
    const kinds = [_][]const u8{ "class", "struct", "enum", "protocol", "extension", "interface", "trait", "object", "namespace", "mixin", "record", "union", "actor" };
    for (kinds) |k| {
        var u = t;
        if (!eatWord(&u, k)) continue;
        _ = eatWord(&u, "class") or eatWord(&u, "struct") or eatWord(&u, "interface");
        const n = ident(u);
        if (n.len == 0) break;
        if (typeFollows(skipWs(u[n.len..]), s)) return .{ .name = n, .kind = .type };
        break;
    }
    for ([_][]const u8{ "func", "fun", "function", "def" }) |k| {
        var u = t;
        if (!eatWord(&u, k)) continue;
        const n = nameLen(u, ".");
        if (n > 0 and u[0] != '.') return .{ .name = u[0..n], .kind = .function };
        break;
    }
    const last = s[s.len - 1];
    if (last == '{') {
        if (startsWith(t, "init(") or startsWith(t, "init?(") or startsWith(t, "init<")) return .{ .name = t[0..4], .kind = .function };
        if (startsWith(t, "deinit")) return .{ .name = t[0..6], .kind = .function };
    }
    if (last != '{' and !(last == ')' and depth == 0)) return null;
    const paren = std.mem.indexOfScalar(u8, base, '(') orelse return null;
    const head = trimEndWs(base[0..paren]);
    if (std.mem.indexOfAny(u8, head, "=;\"'.") != null or std.mem.indexOf(u8, head, "->") != null) return null;
    var st = head.len;
    while (st > 0 and (isIdentByte(head[st - 1]) or head[st - 1] == ':' or head[st - 1] == '~')) st -= 1;
    const name = head[st..];
    if (name.len == 0 or name[0] == ':') return null;
    const prefix = trimEndWs(head[0..st]);
    if (prefix.len == 0) return null;
    const pc = prefix[prefix.len - 1];
    if (!(isIdentByte(pc) or pc == '*' or pc == '&' or pc == '>' or pc == ']' or pc == '?')) return null;
    if (isControl(ident(base)) or isControl(name)) return null;
    return .{ .name = name, .kind = .function };
}

fn rubyLine(s: []const u8) ?Hit {
    var t = s;
    if (eatWord(&t, "def")) {
        var n = nameLen(t, ".");
        if (n > 0 and n < t.len and (t[n] == '?' or t[n] == '!')) n += 1;
        return if (n > 0) .{ .name = t[0..n], .kind = .function } else null;
    }
    if (eatWord(&t, "class") or eatWord(&t, "module")) {
        const n = nameLen(t, ":");
        return if (n > 0 and t[0] != ':') .{ .name = t[0..n], .kind = .type } else null;
    }
    return null;
}

fn luaLine(s: []const u8) ?Hit {
    var t = s;
    _ = eatWord(&t, "local");
    if (eatWord(&t, "function")) {
        const n = nameLen(t, ".:");
        return if (n > 0) .{ .name = t[0..n], .kind = .function } else null;
    }
    const n = nameLen(t, ".:");
    if (n == 0) return null;
    var r = skipWs(t[n..]);
    if (r.len == 0 or r[0] != '=' or startsWith(r, "==")) return null;
    r = skipWs(r[1..]);
    if (eatWord(&r, "function")) return .{ .name = t[0..n], .kind = .function };
    return null;
}

fn shellLine(s: []const u8) ?Hit {
    var t = s;
    if (eatWord(&t, "function")) {
        const n = nameLen(t, "-.:");
        return if (n > 0) .{ .name = t[0..n], .kind = .function } else null;
    }
    const n = nameLen(s, "-.:");
    if (n == 0 or s[0] == '$') return null;
    const r = skipWs(s[n..]);
    if (r.len > 0 and r[0] == '(' and startsWith(skipWs(r[1..]), ")")) return .{ .name = s[0..n], .kind = .function };
    return null;
}

// --------------------------------------------------------------- Markdown

fn scanMarkdown(sink: *Sink) !void {
    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, sink.text, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (sink.full()) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        var lead: usize = 0;
        while (lead < line.len and line[lead] == ' ') lead += 1;
        if (lead > 3 or lead == line.len) continue;
        const rest = line[lead..];
        if (fence_char != 0) {
            var run: usize = 0;
            while (run < rest.len and rest[run] == fence_char) run += 1;
            if (run >= fence_len and trimEndWs(rest[run..]).len == 0) fence_char = 0;
            continue;
        }
        const c = rest[0];
        if (c == '`' or c == '~') {
            var run: usize = 0;
            while (run < rest.len and rest[run] == c) run += 1;
            if (run >= 3 and !(c == '`' and std.mem.indexOfScalar(u8, rest[run..], '`') != null)) {
                fence_char = c;
                fence_len = run;
            }
            continue;
        }
        if (c != '#') continue;
        var n: usize = 0;
        while (n < rest.len and rest[n] == '#') n += 1;
        if (n > 6 or (n < rest.len and rest[n] != ' ' and rest[n] != '\t')) continue;
        var content = std.mem.trim(u8, rest[n..], " \t");
        var e = content.len;
        while (e > 0 and content[e - 1] == '#') e -= 1;
        if (e == 0) continue;
        if (e < content.len and (content[e - 1] == ' ' or content[e - 1] == '\t')) content = trimEndWs(content[0..e]);
        try sink.add(content, .section, line_no, n - 1);
    }
}

// ------------------------------------------------------- TOML / INI / YAML

fn scanSections(sink: *Sink, toml: bool) !void {
    var ml: u8 = 0;
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, sink.text, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (sink.full()) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (ml != 0) {
            const delim: []const u8 = if (ml == '"') "\"\"\"" else "'''";
            if (std.mem.count(u8, line, delim) % 2 == 1) ml = 0;
            continue;
        }
        const s = skipWs(line);
        if (s.len > 0 and s[0] == '[') {
            if (sectionHit(s, toml)) |h| try sink.add(h.name, .section, line_no, h.depth);
            continue;
        }
        if (toml) {
            if (std.mem.count(u8, line, "\"\"\"") % 2 == 1) {
                ml = '"';
            } else if (std.mem.count(u8, line, "'''") % 2 == 1) ml = '\'';
        }
    }
}

fn sectionHit(s: []const u8, toml: bool) ?struct { name: []const u8, depth: usize } {
    const dbl = startsWith(s, "[[");
    const open: usize = if (dbl) 2 else 1;
    const close = std.mem.indexOfScalar(u8, s[open..], ']') orelse return null;
    const name = std.mem.trim(u8, s[open..][0..close], " \t");
    var after = open + close + 1;
    if (dbl) {
        if (after >= s.len or s[after] != ']') return null;
        after += 1;
    }
    const tail = skipWs(s[after..]);
    if (tail.len > 0 and tail[0] != '#' and tail[0] != ';') return null;
    if (name.len == 0 or std.mem.indexOfAny(u8, name, ",[=") != null) return null;
    var depth: usize = 0;
    if (toml and std.mem.indexOfAny(u8, name, "\"'") == null) depth = std.mem.count(u8, name, ".");
    return .{ .name = name, .depth = depth };
}

fn scanYaml(sink: *Sink) !void {
    var line_no: usize = 0;
    var it = std.mem.splitScalar(u8, sink.text, '\n');
    while (it.next()) |raw| : (line_no += 1) {
        if (sink.full()) return;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or std.mem.indexOfScalar(u8, " \t#-%{[?&*!|>", line[0]) != null) continue;
        var name: []const u8 = undefined;
        var rest: []const u8 = undefined;
        if (line[0] == '"' or line[0] == '\'') {
            const e = skipQuoted(line, 0);
            if (e < 2 or line[e - 1] != line[0]) continue;
            name = line[1 .. e - 1];
            rest = line[e..];
        } else {
            var idx: ?usize = null;
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                if (line[i] == '#' and i > 0 and (line[i - 1] == ' ' or line[i - 1] == '\t')) break;
                if (line[i] == ':' and (i + 1 == line.len or line[i + 1] == ' ' or line[i + 1] == '\t')) {
                    idx = i;
                    break;
                }
            }
            const k = idx orelse continue;
            name = trimEndWs(line[0..k]);
            rest = line[k..];
        }
        if (!startsWith(skipWs(rest), ":")) continue;
        try sink.add(name, .key, line_no, 0);
    }
}

// ------------------------------------------------------------------- JSON

fn scanJson(sink: *Sink) !void {
    const text = sink.text;
    var depth: usize = 0;
    var line: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (sink.full()) return;
        const c = text[i];
        switch (c) {
            '\n' => {
                line += 1;
                i += 1;
            },
            '{', '[' => {
                depth += 1;
                i += 1;
            },
            '}', ']' => {
                if (depth > 0) depth -= 1;
                i += 1;
            },
            '/' => {
                if (i + 1 < text.len and text[i + 1] == '/') {
                    i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
                } else if (i + 1 < text.len and text[i + 1] == '*') {
                    const e = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |x| x + 2 else text.len;
                    line += std.mem.count(u8, text[i..e], "\n");
                    i = e;
                } else i += 1;
            },
            '"' => {
                const start = i + 1;
                var j = start;
                while (j < text.len and text[j] != '"' and text[j] != '\n') j += if (text[j] == '\\') 2 else 1;
                if (j >= text.len) return;
                if (text[j] != '"') {
                    i = j;
                    continue;
                }
                var k = j + 1;
                while (k < text.len and (text[k] == ' ' or text[k] == '\t')) k += 1;
                if (depth == 1 and k < text.len and text[k] == ':') try sink.add(text[start..j], .key, line, 0);
                i = j + 1;
            },
            else => i += 1,
        }
    }
}

// -------------------------------------------------------------------- CSS

fn scanCss(sink: *Sink) !void {
    const text = sink.text;
    var depth: usize = 0;
    var group = false;
    var start: usize = 0;
    var i: usize = 0;
    var counted: usize = 0;
    var line: usize = 0;
    while (i < text.len) {
        if (sink.full()) return;
        switch (text[i]) {
            '/' => {
                if (i + 1 < text.len and text[i + 1] == '*') {
                    const e = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |x| x + 2 else text.len;
                    if (std.mem.trim(u8, text[start..i], " \t\r\n").len == 0) start = e;
                    i = e;
                } else i += 1;
            },
            '"', '\'' => {
                const q = text[i];
                var j = i + 1;
                while (j < text.len and text[j] != q and text[j] != '\n') j += if (text[j] == '\\') 2 else 1;
                i = @min(j + 1, text.len);
            },
            '{' => {
                if (depth == 0 or (depth == 1 and group)) {
                    const prelude = std.mem.trim(u8, text[start..i], " \t\r\n");
                    if (prelude.len > 0) {
                        const off = @intFromPtr(prelude.ptr) - @intFromPtr(text.ptr);
                        while (counted < off) : (counted += 1) {
                            if (text[counted] == '\n') line += 1;
                        }
                        try sink.add(prelude, .section, line, depth);
                        if (depth == 0) {
                            group = false;
                            for ([_][]const u8{ "@media", "@supports", "@layer", "@container", "@document" }) |g| {
                                if (startsWith(prelude, g)) group = true;
                            }
                        }
                    }
                }
                depth += 1;
                i += 1;
                start = i;
            },
            '}' => {
                if (depth > 0) depth -= 1;
                if (depth == 0) group = false;
                i += 1;
                start = i;
            },
            ';' => {
                i += 1;
                start = i;
            },
            else => i += 1,
        }
    }
}

// ------------------------------------------------------------------ tests

const Want = struct { name: []const u8, kind: Kind, line: u32, depth: u8 };

fn sym(name: []const u8, kind: Kind, line: u32, depth: u8) Want {
    return .{ .name = name, .kind = kind, .line = line, .depth = depth };
}

fn langNamed(name: []const u8) *const syntax.Lang {
    for (syntax.languages) |l| if (std.mem.eql(u8, l.name, name)) return l.lang;
    unreachable;
}

fn expectSymbols(lang_name: []const u8, src: []const u8, want: []const Want) !void {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(Symbol) = .empty;
    defer out.deinit(gpa);
    try scan(gpa, src, langNamed(lang_name), lang_name, &out);
    errdefer for (out.items) |g| std.debug.print("got {s} {s} line {d} depth {d}\n", .{ g.name, @tagName(g.kind), g.line, g.depth });
    try std.testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |x, g| {
        try std.testing.expectEqualStrings(x.name, g.name);
        try std.testing.expectEqual(x.kind, g.kind);
        try std.testing.expectEqual(x.line, g.line);
        try std.testing.expectEqual(x.depth, g.depth);
        try std.testing.expectEqual(@intFromPtr(src.ptr) + g.offset, @intFromPtr(g.name.ptr));
    }
}

test "markdown headings skip fenced code" {
    try expectSymbols("Markdown",
        \\# Title
        \\intro
        \\## Sub ##
        \\```zig
        \\# not heading
        \\```
        \\~~~
        \\## also not
        \\~~~
        \\### Deep   
        \\    # indented code
        \\#nospace
        \\####### seven
        \\#
        \\## Real #hash
        \\````
        \\```
        \\# still code
        \\````
        \\# After
    , &.{
        sym("Title", .section, 0, 0),
        sym("Sub", .section, 2, 1),
        sym("Deep", .section, 9, 2),
        sym("Real #hash", .section, 14, 1),
        sym("After", .section, 19, 0),
    });
}

test "markdown crlf and unclosed fence" {
    try expectSymbols("Markdown", "# One\r\n## Two\r\n```\r\n# hidden\r\n", &.{
        sym("One", .section, 0, 0),
        sym("Two", .section, 1, 1),
    });
}

test "zig declarations" {
    try expectSymbols("Zig",
        \\const std = @import("std");
        \\pub fn main() void {}
        \\const Point = struct {
        \\    x: i32,
        \\    fn len(self: Point) i32 { return self.x; }
        \\};
        \\pub const Color = enum(u8) { red };
        \\const Un = union(enum) { a: u8 };
        \\// fn commented() void {}
        \\const msg =
        \\    \\fn fake() void {}
        \\;
        \\test "adds numbers" {}
        \\const Alias = @import("x.zig");
        \\export fn cabi() void {}
        \\const Packed = packed struct(u8) {};
    , &.{
        sym("main", .function, 1, 0),
        sym("Point", .type, 2, 0),
        sym("len", .function, 4, 1),
        sym("Color", .type, 6, 0),
        sym("Un", .type, 7, 0),
        sym("adds numbers", .function, 12, 0),
        sym("cabi", .function, 14, 0),
        sym("Packed", .type, 15, 0),
    });
}

test "python declarations skip docstrings and comments" {
    try expectSymbols("Python",
        \\import os
        \\class Foo(Base):
        \\    """Doc
        \\    def hidden(self):
        \\    """
        \\    def method(self):
        \\        pass
        \\
        \\    async def run(self):
        \\        # def nope():
        \\        return 1
        \\
        \\def top():
        \\    class Inner: pass
        \\x = '''
        \\def inside():
        \\'''
    , &.{
        sym("Foo", .type, 1, 0),
        sym("method", .function, 5, 1),
        sym("run", .function, 8, 1),
        sym("top", .function, 12, 0),
        sym("Inner", .type, 13, 1),
    });
}

test "javascript and typescript" {
    try expectSymbols("TypeScript",
        \\import x from "y";
        \\export default class App extends Base {
        \\  constructor(a) {
        \\    super(a);
        \\  }
        \\  static async load(url) {
        \\    if (url) {
        \\      for (const k of ks) {
        \\        while (go) {}
        \\      }
        \\    }
        \\  }
        \\  get size() {
        \\    return 1;
        \\  }
        \\}
        \\export async function fetchAll(a, b) {}
        \\function* gen() {}
        \\const add = (a, b) => a + b;
        \\const inc = x => x + 1;
        \\let fn2 = async function () {};
        \\var notFn = (1 + 2);
        \\interface Shape { area(): number }
        \\export type Id<T> = string;
        \\enum Color { Red }
        \\const enum Dir { Up }
        \\/* function commented() {}
        \\   class Hidden {} */
        \\const s = `
        \\function inTemplate() {}
        \\`;
        \\describe("x", () => {
        \\  it("y", () => {});
        \\});
    , &.{
        sym("App", .type, 1, 0),
        sym("constructor", .function, 2, 1),
        sym("load", .function, 5, 1),
        sym("size", .function, 12, 1),
        sym("fetchAll", .function, 16, 0),
        sym("gen", .function, 17, 0),
        sym("add", .function, 18, 0),
        sym("inc", .function, 19, 0),
        sym("fn2", .function, 20, 0),
        sym("Shape", .type, 22, 0),
        sym("Id", .type, 23, 0),
        sym("Color", .type, 24, 0),
        sym("Dir", .type, 25, 0),
    });
}

test "rust items" {
    try expectSymbols("Rust",
        \\use std::fmt;
        \\pub struct Point<T> { x: T }
        \\pub(crate) enum Kind { A }
        \\impl<T: Clone> Point<T> where T: Copy {
        \\    pub fn new(x: T) -> Self { Self { x } }
        \\    pub async unsafe fn go(&self) {}
        \\}
        \\trait Shape { fn area(&self) -> f64; }
        \\mod util;
        \\pub const fn square(x: u32) -> u32 { x * x }
        \\const MAX: u32 = 5;
        \\// fn commented() {}
        \\/* fn blocked() {} */
        \\let c = '"';
        \\fn after_char() {}
        \\unsafe impl Send for Point<u8> {}
    , &.{
        sym("Point", .type, 1, 0),
        sym("Kind", .type, 2, 0),
        sym("Point<T>", .type, 3, 0),
        sym("new", .function, 4, 1),
        sym("go", .function, 5, 1),
        sym("Shape", .type, 7, 0),
        sym("util", .type, 8, 0),
        sym("square", .function, 9, 0),
        sym("after_char", .function, 14, 0),
        sym("Send for Point<u8>", .type, 15, 0),
    });
}

test "go declarations" {
    try expectSymbols("Go",
        \\package main
        \\type Server struct {
        \\    addr string
        \\}
        \\type Handler interface{ Serve() }
        \\func (s *Server) Start() error {
        \\    f := func() {}
        \\    return nil
        \\}
        \\func main() {}
        \\func Map[T any](xs []T) []T { return xs }
        \\/* func hidden() {} */
        \\var raw = `
        \\func inRaw() {}
        \\`
        \\type (
        \\    A int
        \\)
    , &.{
        sym("Server", .type, 1, 0),
        sym("Handler", .type, 4, 0),
        sym("Start", .function, 5, 0),
        sym("main", .function, 9, 0),
        sym("Map", .function, 10, 0),
    });
}

test "toml sections" {
    try expectSymbols("TOML",
        \\title = "x"
        \\[package]
        \\name = "zag"
        \\[dependencies.serde]
        \\[[bin]]
        \\list = [
        \\  [1, 2],
        \\  ["a", "b"],
        \\]
        \\text = """
        \\[fake]
        \\"""
        \\[ spaced ]  # note
    , &.{
        sym("package", .section, 1, 0),
        sym("dependencies.serde", .section, 3, 1),
        sym("bin", .section, 4, 0),
        sym("spaced", .section, 12, 0),
    });
}

test "ini sections" {
    try expectSymbols("INI", "; c\n[core]\nname = x\n[remote \"origin\"]\n", &.{
        sym("core", .section, 1, 0),
        sym("remote \"origin\"", .section, 3, 0),
    });
}

test "json top-level keys" {
    try expectSymbols("JSON",
        \\{
        \\  "name": "zag",
        \\  "nested": { "inner": 1, "arr": [ { "deep": 2 } ] },
        \\  "str": "has \"quote\": colon",
        \\  // "commented": 1,
        \\  "last": true
        \\}
    , &.{
        sym("name", .key, 1, 0),
        sym("nested", .key, 2, 0),
        sym("str", .key, 3, 0),
        sym("last", .key, 5, 0),
    });
    try expectSymbols("JSON", "{\"a\":1,\"b\":{\"c\":2},\"d\":[1]}", &.{
        sym("a", .key, 0, 0),
        sym("b", .key, 0, 0),
        sym("d", .key, 0, 0),
    });
    try expectSymbols("JSON", "[ {\"a\": 1} ]", &.{});
}

test "yaml top-level keys" {
    try expectSymbols("YAML",
        \\# comment
        \\name: zag
        \\version: 1.0
        \\"quoted key": 1
        \\items:
        \\  - a: 1
        \\  - b: 2
        \\nested:
        \\  child: x
        \\---
        \\url: http://x.y:80
        \\- bad: 1
    , &.{
        sym("name", .key, 1, 0),
        sym("version", .key, 2, 0),
        sym("quoted key", .key, 3, 0),
        sym("items", .key, 4, 0),
        sym("nested", .key, 7, 0),
        sym("url", .key, 10, 0),
    });
}

test "css selectors and at-rules" {
    try expectSymbols("CSS",
        \\/* a { } */
        \\body, h1 { color: red; }
        \\.a > .b:hover {
        \\  color: blue;
        \\}
        \\@media (min-width: 600px) {
        \\  .c { margin: 0 }
        \\}
        \\@keyframes spin { from { x: 1 } }
        \\@import url("x{y}.css");
        \\a::after { content: "}"; }
    , &.{
        sym("body, h1", .section, 1, 0),
        sym(".a > .b:hover", .section, 2, 0),
        sym("@media (min-width: 600px)", .section, 5, 0),
        sym(".c", .section, 6, 1),
        sym("@keyframes spin", .section, 8, 0),
        sym("a::after", .section, 10, 0),
    });
}

test "c and c++ definitions" {
    try expectSymbols("C++",
        \\#include <stdio.h>
        \\static int helper(int x);
        \\typedef struct Node { int v; } Node;
        \\struct Node *make(void) {
        \\    if (x) {
        \\        foo(1);
        \\    }
        \\    return NULL;
        \\}
        \\int main(int argc, char **argv)
        \\{
        \\    while (1) { }
        \\}
        \\class Widget : public Base {
        \\public:
        \\    void draw() const {
        \\    }
        \\};
    , &.{
        sym("make", .function, 3, 0),
        sym("main", .function, 9, 0),
        sym("Widget", .type, 13, 0),
        sym("draw", .function, 15, 1),
    });
}

test "swift declarations" {
    try expectSymbols("Swift",
        \\import Foundation
        \\public protocol Drawable { func draw() }
        \\final class View: Base {
        \\    init(frame: Int) {
        \\    }
        \\    override func layout() {}
        \\    private static func make<T>(_ x: T) -> T { x }
        \\}
        \\extension View: Drawable {}
        \\enum Mode { case a }
        \\struct P { var x = 0 }
    , &.{
        sym("Drawable", .type, 1, 0),
        sym("View", .type, 2, 0),
        sym("init", .function, 3, 1),
        sym("layout", .function, 5, 1),
        sym("make", .function, 6, 1),
        sym("View", .type, 8, 0),
        sym("Mode", .type, 9, 0),
        sym("P", .type, 10, 0),
    });
}

test "java methods" {
    try expectSymbols("Java",
        \\public class Main {
        \\    @Override public void run() {
        \\        Thread t = new Thread() {
        \\        };
        \\        list.forEach(x -> {
        \\        });
        \\    }
        \\    static int count(String s) throws Exception {
        \\        return foo(s);
        \\    }
        \\}
    , &.{
        sym("Main", .type, 0, 0),
        sym("run", .function, 1, 1),
        sym("count", .function, 7, 1),
    });
}

test "ruby declarations" {
    try expectSymbols("Ruby",
        \\module Foo
        \\  class Bar < Base
        \\    def self.build(x)
        \\    end
        \\    def valid?
        \\    end
        \\    # def commented
        \\  end
        \\end
    , &.{
        sym("Foo", .type, 0, 0),
        sym("Bar", .type, 1, 1),
        sym("self.build", .function, 2, 2),
        sym("valid?", .function, 4, 2),
    });
}

test "lua functions" {
    try expectSymbols("Lua", "local function a()\nend\nfunction M.b()\nend\nM.c = function() end\n-- function d()\n", &.{
        sym("a", .function, 0, 0),
        sym("M.b", .function, 2, 0),
        sym("M.c", .function, 4, 0),
    });
}

test "shell functions" {
    try expectSymbols("Shell",
        \\#!/bin/sh
        \\# function nope() {
        \\build() {
        \\  echo "x"
        \\}
        \\function deploy {
        \\}
        \\function run_all() {
        \\}
        \\foo=$(bar)
    , &.{
        sym("build", .function, 2, 0),
        sym("deploy", .function, 5, 0),
        sym("run_all", .function, 7, 0),
    });
}

test "unknown language yields nothing" {
    try expectSymbols("Plain Text", "# Title\nfn x() {}\n", &.{});
}

test "symbol cap" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (0..max_symbols + 500) |_| try src.appendSlice(gpa, "# h\n");
    var out: std.ArrayList(Symbol) = .empty;
    defer out.deinit(gpa);
    try scan(gpa, src.items, langNamed("Markdown"), "Markdown", &out);
    try std.testing.expectEqual(@as(usize, max_symbols), out.items.len);
}
