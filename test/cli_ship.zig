//! `postilla ship [--staging] <folder>...` (docs/specification.md, `postilla ship`): per
//! folder, translate when a language is missing, narrate the targets whose narration is missing
//! or stale, then publish, skipping what is done. It runs in-process in a `harness.Desk`: the
//! real servers behind proxies, and one fake for R2, OpenCode and Speechify.

const std = @import("std");
const harness = @import("harness");
const Desk = harness.Desk;

const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const story_id = "d0159518-99cc-46f0-bef2-b5b6f6f9a76d";
const other_id = "6f1c2a10-3b4d-4e5f-8a9b-0c1d2e3f4a5b";
const feed_query = "/stories?lang=it,pt-BR";

const jev = "/systemone/v1/systemone";
const chat = "/go/v1/chat/completions";
const stream = "/v1/audio/stream/with-timestamps";

/// A story as written: the Italian alone, not moderated, translated or narrated.
const italian_only =
    \\{
    \\  "id": "STORY_ID",
    \\  "level": 1,
    \\  "genre": "quotidiano",
    \\  "tags": ["casa"],
    \\  "work": "",
    \\  "part": 0,
    \\  "author": "",
    \\  "adapted": 0,
    \\  "license": "LicenseRef-Postilla",
    \\  "translations": {
    \\    "it": {"title": "Il gatto", "subtitle": "Una storia di casa", "paragraphs": [["Il gatto entra in casa.", "Apre la porta."], ["Fuori tira aria di festa."]]}
    \\  }
    \\}
    \\
;

const Story = struct {
    moderation: ?struct { none: f64, forced: bool } = null,
    translations: std.json.ArrayHashMap(struct {
        title: []const u8,
        paragraphs: []const []const []const u8,
        audio: ?struct { audio_ms: u32, text_sha256: []const u8 } = null,
    }),
};

fn write(d: *Desk, name: []const u8, id: []const u8, json: []const u8) ![:0]const u8 {
    const a = d.arena.allocator();
    const folder = try std.fmt.allocPrintSentinel(a, "stories/{s}", .{name}, 0);
    try d.write(try std.fmt.allocPrint(a, "{s}/story.json", .{folder}), try std.mem.replaceOwned(u8, a, json, "STORY_ID", id));
    return folder;
}

fn read(d: *Desk, folder: []const u8) !Story {
    const a = d.arena.allocator();
    return std.json.parseFromSliceLeaky(Story, a, try d.read(try std.fmt.allocPrint(a, "{s}/story.json", .{folder})), .{ .ignore_unknown_fields = true });
}

fn expectSays(out: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, out, part) == null) {
        std.debug.print("expected the output to say '{s}', got:\n{s}\n", .{ part, out });
        return error.TestExpectedSays;
    }
}

/// How many requests the fake has seen on each outside path: Jev, DeepSeek, Speechify.
fn calls(d: *Desk) [3]usize {
    return .{ d.fake.requests(.POST, jev), d.fake.requests(.POST, chat), d.fake.requests(.POST, stream) };
}

test "AC-H1: ship --staging translates, narrates and publishes a story written in Italian alone, to staging only" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const folder = try write(&d, "a", story_id, italian_only);

    const run = try d.run(&.{ "ship", "--staging", folder });
    try expectEqual(0, run.code);
    try expectSays(run.out, "published " ++ story_id);
    // Moderation, then the title and both paragraphs, then one narration.
    try expectEqual([3]usize{ 1, 3, 1 }, calls(&d));
    const s = try read(&d, folder);
    try expect(s.moderation.?.none == 0.98 and !s.moderation.?.forced);
    const pt = s.translations.map.get("pt-BR") orelse return error.TestNoTranslation;
    try expectEqualStrings("pt: Il gatto", pt.title);
    try expect(pt.audio == null);
    const it = s.translations.map.get("it").?;
    try expectEqual(1300, it.audio.?.audio_ms);
    try expectEqualStrings(&harness.sha256Hex(harness.story_text), it.audio.?.text_sha256);
    _ = try d.read("stories/a/it.opus");
    _ = try d.read("stories/a/it.flac");
    try expectEqual(9 + 2 * 61, (try d.get(1, feed_query)).len);
    try expectEqual(9, (try d.get(0, feed_query)).len);
    try expectEqual(0, d.proxies[0].count);
}

test "AC-H2: ship skips the steps already done: nothing again, a changed Italian is narrated again, a missing translation is translated alone" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const a = d.arena.allocator();
    const folder = try write(&d, "a", story_id, italian_only);
    try expectEqual(0, (try d.run(&.{ "ship", folder })).code);
    try expectEqual([3]usize{ 1, 3, 1 }, calls(&d));
    const feed = try d.get(0, feed_query);

    // Everything done: no outside call, the same feed (no new cursor).
    const json = try d.read("stories/a/story.json");
    try expectEqual(0, (try d.run(&.{ "ship", folder })).code);
    try expectEqual([3]usize{ 1, 3, 1 }, calls(&d));
    try expectEqualStrings(feed, try d.get(0, feed_query));
    try expectEqualStrings(json, try d.read("stories/a/story.json"));

    // An Italian sentence changed (its pt-BR is still there): narrate and publish only.
    try d.write("stories/a/story.json", try std.mem.replaceOwned(u8, a, json, "\"Apre la porta.\"", "\"Apre la finestra.\""));
    try expectEqual(0, (try d.run(&.{ "ship", folder })).code);
    try expectEqual([3]usize{ 1, 3, 2 }, calls(&d));
    const changed = try d.get(0, feed_query);
    try expectEqual(9 + 2 * 61, changed.len);
    try expect(!std.mem.eql(u8, feed, changed));

    // A deleted .opus is narrated again too.
    try d.tmp.dir.deleteFile(io, "stories/a/it.opus");
    try expectEqual(0, (try d.run(&.{ "ship", folder })).code);
    try expectEqual([3]usize{ 1, 3, 3 }, calls(&d));

    // The pt-BR dropped: translate (moderation and three paragraphs) and publish, no narration.
    const now = try d.read("stories/a/story.json");
    const pt_at = std.mem.find(u8, now, ",\n    \"pt-BR\"").?;
    try d.write("stories/a/story.json", try std.mem.concat(a, u8, &.{ now[0..pt_at], "\n  }\n}\n" }));
    try expect(!(try read(&d, folder)).translations.map.contains("pt-BR"));
    try expectEqual(0, (try d.run(&.{ "ship", folder })).code);
    try expectEqual([3]usize{ 2, 6, 3 }, calls(&d));
    try expect((try read(&d, folder)).translations.map.contains("pt-BR"));
}

test "AC-H3: a folder that fails stops at its step with its line, ship goes on with the next and exits 1" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const broken = try write(&d, "a", story_id, try std.mem.replaceOwned(u8, d.arena.allocator(), italian_only, "\"level\": 1", "\"level\": 9"));
    const unknown = try write(&d, "b", other_id, try std.mem.replaceOwned(u8, d.arena.allocator(), italian_only, "\"quotidiano\"", "\"giallo\""));
    const good = try write(&d, "c", "11111111-2222-4333-8444-555555555555", italian_only);

    const run = try d.run(&.{ "ship", broken, unknown, good });
    try expectEqual(1, run.code);
    try expectSays(run.out, "ship stories/a\nstory.json: level: not 1 to 6\n");
    // b is translated and narrated, then publish stops on its genre.
    try expectSays(run.out, "genre: 'giallo'");
    try expectSays(run.out, "published 11111111-2222-4333-8444-555555555555");
    try expectEqual(9 + 2 * 61, (try d.get(0, feed_query)).len);
    try expectEqual(2, calls(&d)[2]);
    try expectEqual(2, (try d.run(&.{"ship"})).code);
}

test "chaos: under seeded faults on the server, OpenCode, Speechify and R2, ship exits 0 or 1, story.json never half-written, never half-published, and a clean rerun converges" {
    for (0..3) |i| {
        const seed: u64 = (@as(u64, std.testing.random_seed) << 8) | i;
        errdefer std.debug.print("chaos: failed with seed {d} (runner --seed=0x{x})\n", .{ seed, std.testing.random_seed });
        var d: Desk = undefined;
        try d.start();
        defer d.stop();
        const folder = try write(&d, "a", story_id, italian_only);
        d.proxies[1].set(seed, false);
        d.fake.setChaos(seed +% 1);

        const run = try d.run(&.{ "ship", "--staging", folder });
        std.debug.print("chaos: seed {d}: {d} + {d} faults, exit {d}\n", .{ seed, d.proxies[1].faults, d.fake.faults, run.code });
        try expect(run.code == 0 or run.code == 1);
        _ = try read(&d, folder);
        const during = try d.get(1, feed_query);
        try expect(during.len == 9 or during.len == 9 + 2 * 61);
        if (run.code == 0) try expectEqual(9 + 2 * 61, during.len);

        d.proxies[1].set(null, false);
        d.fake.setChaos(null);
        try expectEqual(0, (try d.run(&.{ "ship", "--staging", folder })).code);
        try expectEqual(9 + 2 * 61, (try d.get(1, feed_query)).len);
        const s = try read(&d, folder);
        try expect(s.translations.map.contains("pt-BR"));
        try expectEqualStrings(&harness.sha256Hex(harness.story_text), s.translations.map.get("it").?.audio.?.text_sha256);
        // Converged: one more ship calls nothing outside.
        const before = calls(&d);
        try expectEqual(0, (try d.run(&.{ "ship", "--staging", folder })).code);
        try expectEqual(before, calls(&d));
    }
}
