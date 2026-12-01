//! `postilla vocab <folder>` (docs/specification.md, The CLI): `cli.run` runs in-process
//! with a temp directory as its current directory, a story folder at `story/` and a cached
//! `dict.db` build at `dict/`. No server and no R2: with one cached build the command needs
//! neither, so the environment holds only `POSTILLA_DICT_DIR`. stdout and stderr are each
//! read back by pointing them at a file while it runs.

const std = @import("std");
const cli = @import("cli");
const server = @import("server");

const io = std.testing.io;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// CONTRACT.md's `dict.db` schema: *casa* and *porta* (via *portare* 1, *porgere* 2) are
/// band 1, *gatto* band 2, *aria* band 3; every other word has no lemma, band 0.
const dict_sql =
    \\CREATE TABLE meta  (key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\CREATE TABLE entry (id INTEGER PRIMARY KEY, word TEXT NOT NULL, word_norm TEXT NOT NULL,
    \\                    pos TEXT NOT NULL, band INTEGER NOT NULL, data TEXT NOT NULL);
    \\CREATE TABLE form  (form TEXT NOT NULL, form_norm TEXT NOT NULL, entry_id INTEGER NOT NULL);
    \\INSERT INTO entry (id, word, word_norm, pos, band, data) VALUES
    \\  (1, 'portare', 'portare', 'verbo', 1, '{}'),
    \\  (2, 'porgere', 'porgere', 'verbo', 2, '{}'),
    \\  (3, 'casa', 'casa', 'sostantivo', 1, '{}'),
    \\  (4, 'gatto', 'gatto', 'sostantivo', 2, '{}'),
    \\  (5, 'aria', 'aria', 'sostantivo', 3, '{}');
    \\INSERT INTO form (form, form_norm, entry_id) VALUES
    \\  ('porta', 'porta', 1), ('porta', 'porta', 2), ('casa', 'casa', 3), ('gatto', 'gatto', 4), ('aria', 'aria', 5);
    \\PRAGMA journal_mode = DELETE;
;

const story_json =
    \\{
    \\  "id": "d0159518-99cc-46f0-bef2-b5b6f6f9a76d",
    \\  "level": 1,
    \\  "genre": "classici",
    \\  "tags": [],
    \\  "work": "",
    \\  "part": 0,
    \\  "author": "",
    \\  "adapted": 0,
    \\  "license": "public-domain",
    \\  "translations": {
    \\    "it": {"title": "Il gatto", "subtitle": "Una storia", "paragraphs": [["Il Gatto entra in casa.", "Il gatto apre la porta."], ["Fuori tira aria di festa."]]},
    \\    "pt-BR": {"title": "O gato", "subtitle": "Uma história", "paragraphs": [["O gato entra em casa.", "O gato abre a porta."], ["Lá fora há ar de festa."]]}
    \\  }
    \\}
    \\
;

/// The 15 Italian words: 2 in band 1, 2 in band 2, 1 in band 3, 10 with no lemma. "Gatto"
/// and "gatto" are one word, normalized; ties go by word.
const report =
    \\words 15
    \\band 1 fondamentale              2  13.3%
    \\band 2 alto uso                  2  13.3%
    \\band 3 alta disponibilità        1   6.7%
    \\band 0 outside or not found     10  66.7%
    \\not in band 1                   13  86.7%
    \\
    \\not in band 1, most frequent first (count, band, word):
    \\     2  2  gatto
    \\     2  0  il
    \\     1  0  apre
    \\     1  3  aria
    \\     1  0  di
    \\     1  0  entra
    \\     1  0  festa
    \\     1  0  fuori
    \\     1  0  in
    \\     1  0  la
    \\     1  0  tira
    \\
;

/// The cached build's name: the sha256 of its `.gz`, as `dict/latest` names it.
const build = "dfae4ada0ce83474d802e5a55af4d178c3900e488fb28f519c3217483e67cada";

const Run = struct { code: u8, out: []const u8, err: []const u8 };

/// A temp directory as the command's current directory, holding `story/story.json` and,
/// unless `cached` is false, the fixture build at `dict/<sha256>.db`.
const World = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn start(w: *World, json: []const u8, cached: bool) !void {
        w.tmp = std.testing.tmpDir(.{});
        w.arena = .init(std.testing.allocator);
        const a = w.arena.allocator();
        const root = try w.tmp.dir.realPathFileAlloc(io, ".", a);
        try w.tmp.dir.createDirPath(io, "story");
        try w.tmp.dir.writeFile(io, .{ .sub_path = "story/story.json", .data = json });
        try w.tmp.dir.createDirPath(io, "dict");
        if (cached) {
            var d = try server.db.open(try std.fmt.allocPrintSentinel(a, "{s}/dict/{s}.db", .{ root, build }, 0));
            defer d.close();
            try d.exec(dict_sql);
        }
        w.env = .init(a);
        try w.env.put("POSTILLA_DICT_DIR", try std.fmt.allocPrint(a, "{s}/dict", .{root}));
    }

    fn stop(w: *World) void {
        w.arena.deinit();
        w.tmp.cleanup();
    }

    /// Runs `postilla <args>` with `w.env`, stdout and stderr captured outside the folder.
    fn run(w: *World, args: []const [:0]const u8) !Run {
        const a = w.arena.allocator();
        const files = [2]std.Io.File{ try w.tmp.dir.createFile(io, "out.txt", .{ .read = true }), try w.tmp.dir.createFile(io, "err.txt", .{ .read = true }) };
        defer for (files) |f| f.close(io);
        const saved = [2]c_int{ std.c.dup(1), std.c.dup(2) };
        _ = std.c.dup2(files[0].handle, 1);
        _ = std.c.dup2(files[1].handle, 2);
        const code = cli.run(io, a, &w.env, w.tmp.dir, args);
        _ = std.c.dup2(saved[0], 1);
        _ = std.c.dup2(saved[1], 2);
        for (saved) |fd| _ = std.c.close(fd);
        return .{
            .code = code,
            .out = try w.tmp.dir.readFileAlloc(io, "out.txt", a, .limited(1 << 20)),
            .err = try w.tmp.dir.readFileAlloc(io, "err.txt", a, .limited(1 << 20)),
        };
    }

    /// The names in `sub`, sorted and joined by spaces.
    fn names(w: *World, sub: []const u8) ![]const u8 {
        const a = w.arena.allocator();
        var dir = try w.tmp.dir.openDir(io, sub, .{ .iterate = true });
        defer dir.close(io);
        var list: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |e| try list.append(a, try a.dupe(u8, e.name));
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
        return std.mem.join(a, " ", list.items);
    }
};

test "vocab counts the Italian's words by band from the cached dict.db with no other configuration, and writes nothing" {
    var w: World = undefined;
    try w.start(story_json, true);
    defer w.stop();
    const r = try w.run(&.{ "postilla", "vocab", "story" });
    try expectEqualStrings("", r.err);
    try expectEqual(0, r.code);
    try expectEqualStrings(report, r.out);
    try expectEqualStrings(story_json, try w.tmp.dir.readFileAlloc(io, "story/story.json", w.arena.allocator(), .limited(1 << 20)));
    try expectEqualStrings("story.json", try w.names("story"));
    try expectEqualStrings(build ++ ".db", try w.names("dict"));
}

test "vocab checks story.json by the same rules as the other commands, exiting 1 with one line" {
    const json = try std.mem.replaceOwned(u8, std.testing.allocator, story_json, "\"level\": 1", "\"level\": 7");
    defer std.testing.allocator.free(json);
    var w: World = undefined;
    try w.start(json, true);
    defer w.stop();
    const r = try w.run(&.{ "postilla", "vocab", "story" });
    try expectEqual(1, r.code);
    try expectEqualStrings("", r.out);
    try expectEqualStrings("story.json: level: not 1 to 6\n", r.err);
}

test "vocab with no cached dict.db and no R2 configuration exits 1 naming the first missing variable" {
    var w: World = undefined;
    try w.start(story_json, false);
    defer w.stop();
    const r = try w.run(&.{ "postilla", "vocab", "story" });
    try expectEqual(1, r.code);
    try expectEqualStrings("", r.out);
    try std.testing.expect(std.mem.startsWith(u8, r.err, "POSTILLA_R2_ACCOUNT_ID: required"));
    try expectEqual(1, std.mem.count(u8, r.err, "\n"));
}

test "vocab without a folder, or with an extra argument, is a usage error: exit 2" {
    var w: World = undefined;
    try w.start(story_json, true);
    defer w.stop();
    for ([_][]const [:0]const u8{ &.{ "postilla", "vocab" }, &.{ "postilla", "vocab", "story", "--force" } }) |args| {
        const r = try w.run(args);
        try expectEqual(2, r.code);
        try expectEqualStrings("", r.out);
        try std.testing.expect(std.mem.startsWith(u8, r.err, "usage: postilla"));
    }
}
