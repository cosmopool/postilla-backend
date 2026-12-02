//! The catalogue (`stories/lists.json`, docs/specification.md, Catalogue): `postilla publish`
//! creating or correcting the story's genre, tags and author on the server before any upload,
//! and `postilla lists push` uploading every entry the server lacks or names otherwise. Both
//! run in-process in a `harness.Desk`: the real servers behind proxies, and a fake R2.

const std = @import("std");
const harness = @import("harness");
const Desk = harness.Desk;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const story_id = "d0159518-99cc-46f0-bef2-b5b6f6f9a76d";

/// The seed rows a fresh server has that the tests touch, then three it lacks: a genre, a tag
/// and an author. `casa`'s English name differs from the seed's (`Home`).
const catalogue =
    \\{
    \\  "genres": {
    \\    "classici": {"it": "Classici", "pt_br": "Clássicos", "en": "Classics"},
    \\    "fiaba": {"it": "Fiaba", "pt_br": "Fábula", "en": "Fairy tale"}
    \\  },
    \\  "tags": {
    \\    "casa": {"it": "Casa", "pt_br": "Casa", "en": "House"},
    \\    "mare": {"it": "Mare", "pt_br": "Mar", "en": "Sea"}
    \\  },
    \\  "authors": {
    \\    "collodi": "Carlo Collodi",
    \\    "verga": "Giovanni Verga"
    \\  }
    \\}
    \\
;

/// A `str` on the wire: u32 big-endian length, then the bytes.
inline fn str(comptime s: []const u8) []const u8 {
    return comptime &(std.mem.toBytes(std.mem.nativeToBig(u32, s.len)) ++ s[0..s.len].*);
}

fn expectSays(out: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, out, part) == null) {
        std.debug.print("expected the output to say '{s}', got:\n{s}\n", .{ part, out });
        return error.TestExpectedSays;
    }
}

/// Server `i` lists `part` (one record's bytes) at `path`.
fn expectListed(d: *Desk, i: usize, path: []const u8, part: []const u8) !void {
    try expect(std.mem.find(u8, try d.get(i, path), part) != null);
}

test "AC-L1: publish creates the genre, tags and author the server lacks from lists.json and corrects a name that differs, before any upload; a republish lists nothing" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    try d.write("stories/lists.json", catalogue);
    const folder = try d.story("la-lupa", story_id, &.{
        .{ "\"genre\": \"classici\"", "\"genre\": \"fiaba\"" },
        .{ "\"tags\": [\"casa\"]", "\"tags\": [\"mare\", \"casa\"]" },
        .{ "\"author\": \"collodi\"", "\"author\": \"verga\"" },
    });

    const run = try d.run(&.{ "publish", folder });
    try expectEqual(0, run.code);
    for ([_][]const u8{ "listed genres/fiaba\n", "listed tags/mare\n", "listed tags/casa\n", "listed authors/verga\n", "published " ++ story_id }) |line| try expectSays(run.out, line);
    // Every PUT before the first upload.
    try expect(std.mem.lastIndexOf(u8, run.out, "listed ").? < std.mem.find(u8, run.out, "uploaded ").?);
    try expectListed(&d, 0, "/genres", str("fiaba") ++ str("Fiaba") ++ str("Fábula") ++ str("Fairy tale"));
    try expectListed(&d, 0, "/tags", str("mare") ++ str("Mare") ++ str("Mar") ++ str("Sea"));
    try expectListed(&d, 0, "/tags", str("casa") ++ str("Casa") ++ str("Casa") ++ str("House"));
    try expectListed(&d, 0, "/authors", str("verga") ++ str("Giovanni Verga"));
    try expectEqual(9 + 2 * 61, (try d.get(0, "/stories?lang=it,pt-BR")).len);
    // Only the story's entries: classici and collodi were already right, and staging is untouched.
    try expectEqual(4, std.mem.count(u8, run.out, "listed "));
    try expect(std.mem.find(u8, try d.get(1, "/authors"), str("verga")) == null);

    const again = try d.run(&.{ "publish", folder });
    try expectEqual(0, again.code);
    try expect(std.mem.find(u8, again.out, "listed ") == null);
}

test "AC-L2: an id in neither the server's list nor lists.json, or a broken lists.json, stops publish naming it, with nothing listed, uploaded or published" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const authors = try d.get(0, "/authors");

    // No lists.json at all: the server's lists alone, as before the catalogue.
    const lone = try d.run(&.{ "publish", try d.story("a", story_id, &.{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }}) });
    try expectEqual(1, lone.code);
    try expectSays(lone.out, "author: 'verga'");

    try d.write("stories/lists.json", catalogue);
    for ([_][2][]const u8{
        .{ "\"genre\": \"classici\"", "\"genre\": \"giallo\"" },
        .{ "\"tags\": [\"casa\"]", "\"tags\": [\"mare\", \"lago\"]" },
        .{ "\"author\": \"collodi\"", "\"author\": \"calvino\"" },
    }, [_][]const u8{ "giallo", "lago", "calvino" }) |edit, id| {
        const run = try d.run(&.{ "publish", try d.story("a", story_id, &.{edit}) });
        try expectEqual(1, run.code);
        try expectSays(run.out, id);
    }
    // Not even the entries lists.json has: the check stops publish before any PUT.
    try expect(std.mem.find(u8, try d.get(0, "/tags"), str("mare")) == null);

    for ([_][]const u8{
        "{\"genres\": {}, \"tags\": {}}",
        "{\"genres\": {}, \"tags\": {}, \"authors\": {\"Verga\": \"Giovanni Verga\"}}",
        "{\"genres\": {}, \"tags\": {\"mare\": {\"it\": \"Mare\", \"pt_br\": \"\", \"en\": \"Sea\"}}, \"authors\": {}}",
        "{\"genres\": {}, \"tags\": {}, \"authors\": {\"verga\": \"\"}}",
        "not JSON",
    }) |broken| {
        try d.write("stories/lists.json", broken);
        const run = try d.run(&.{ "publish", try d.story("a", story_id, &.{}) });
        try expectEqual(1, run.code);
        try expectSays(run.out, "lists.json");
    }
    try expectEqual(0, d.fake.requests(.PUT, "/stories/"));
    try expectEqualStrings(authors, try d.get(0, "/authors"));
    try expectEqual(9, (try d.get(0, "/stories?lang=it,pt-BR")).len);
}

test "AC-L3: lists push uploads every lists.json entry missing or different on the server, and a second run uploads nothing" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();

    const none = try d.run(&.{ "lists", "push" });
    try expectEqual(1, none.code);
    try expectSays(none.out, "stories/lists.json");

    try d.write("stories/lists.json", catalogue);
    const run = try d.run(&.{ "lists", "push" });
    try expectEqual(0, run.code);
    for ([_][]const u8{ "listed genres/fiaba\n", "listed tags/mare\n", "listed tags/casa\n", "listed authors/verga\n" }) |line| try expectSays(run.out, line);
    try expectEqual(4, std.mem.count(u8, run.out, "listed "));
    try expectListed(&d, 0, "/genres", str("fiaba") ++ str("Fiaba") ++ str("Fábula") ++ str("Fairy tale"));
    try expectListed(&d, 0, "/tags", str("casa") ++ str("Casa") ++ str("Casa") ++ str("House"));
    try expectListed(&d, 0, "/authors", str("verga") ++ str("Giovanni Verga"));

    const again = try d.run(&.{ "lists", "push" });
    try expectEqual(0, again.code);
    try expect(std.mem.find(u8, again.out, "listed ") == null);

    for ([_][]const [:0]const u8{ &.{"lists"}, &.{ "lists", "pull" }, &.{ "lists", "push", "stories" }, &.{ "lists", "push", "--force" } }) |args| {
        try expectEqual(2, (try d.run(args)).code);
    }
}

test "chaos: under seeded faults on the server and R2, lists push and a publish that lists its author exit 0 or 1, never half-published, and a clean rerun converges" {
    for (0..3) |i| {
        const seed: u64 = (@as(u64, std.testing.random_seed) << 8) | i;
        errdefer std.debug.print("chaos: failed with seed {d} (runner --seed=0x{x})\n", .{ seed, std.testing.random_seed });
        var d: Desk = undefined;
        try d.start();
        defer d.stop();
        try d.write("stories/lists.json", catalogue);
        const folder = try d.story("la-lupa", story_id, &.{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }});
        d.proxies[0].set(seed, false);
        d.fake.setChaos(seed +% 1);

        const push = try d.run(&.{ "lists", "push" });
        const publish = try d.run(&.{ "publish", folder });
        std.debug.print("chaos: seed {d}: {d} + {d} faults, exit {d} {d}\n", .{ seed, d.proxies[0].faults, d.fake.faults, push.code, publish.code });
        try expect(push.code == 0 or push.code == 1);
        try expect(publish.code == 0 or publish.code == 1);
        const during = try d.get(0, "/stories?lang=it,pt-BR");
        try expect(during.len == 9 or during.len == 9 + 2 * 61);
        if (publish.code == 0) try expectEqual(9 + 2 * 61, during.len);

        d.proxies[0].set(null, false);
        d.fake.setChaos(null);
        try expectEqual(0, (try d.run(&.{ "lists", "push" })).code);
        try expectEqual(0, (try d.run(&.{ "publish", folder })).code);
        try expectEqual(9 + 2 * 61, (try d.get(0, "/stories?lang=it,pt-BR")).len);
        try expectListed(&d, 0, "/authors", str("verga") ++ str("Giovanni Verga"));
        try expectListed(&d, 0, "/tags", str("casa") ++ str("Casa") ++ str("Casa") ++ str("House"));
        try expect(std.mem.find(u8, (try d.run(&.{ "lists", "push" })).out, "listed ") == null);
    }
}
