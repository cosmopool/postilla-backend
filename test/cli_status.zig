//! `postilla status [folder...]` (docs/specification.md, `postilla status`): one line per story,
//! from its folder, a local build with the cached `dict.db`, and both servers' languages and
//! feeds; it writes nothing. It runs in-process in a `harness.Desk`: the real servers behind
//! proxies, and a fake R2.

const std = @import("std");
const harness = @import("harness");
const Desk = harness.Desk;

const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const italian_only =
    \\{"id": "6f1c2a10-3b4d-4e5f-8a9b-0c1d2e3f4a5b", "level": 1, "genre": "quotidiano", "tags": [], "work": "", "part": 0, "author": "", "adapted": 0, "license": "LicenseRef-Postilla",
    \\ "translations": {"it": {"title": "Il gatto", "subtitle": "Una storia", "paragraphs": [["Il gatto entra in casa."]]}}}
;

fn expectSays(out: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, out, part) == null) {
        std.debug.print("expected the output to say '{s}', got:\n{s}\n", .{ part, out });
        return error.TestExpectedSays;
    }
}

test "AC-T1: status prints one line per story under ./stories, by name: translations, narration, and each server's copy against the local build" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const a = try d.story("a", "d0159518-99cc-46f0-bef2-b5b6f6f9a76d", &.{});
    const c = try d.story("c", "11111111-2222-4333-8444-555555555555", &.{});
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", a })).code);
    try expectEqual(0, (try d.run(&.{ "promote", a })).code);
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", c })).code);
    // c's pt-BR changed here since; e is c with another id and a changed Italian, so its narration is stale.
    _ = try d.story("c", "11111111-2222-4333-8444-555555555555", &.{.{ "Abre a porta.", "Abre a janela." }});
    try d.write("stories/b/story.json", italian_only);
    try d.write("stories/d/story.json", try std.mem.replaceOwned(u8, d.arena.allocator(), italian_only, "\"level\": 1", "\"level\": 9"));
    _ = try d.story("e", "22222222-2222-4333-8444-555555555555", &.{.{ "\"Apre la porta.\"", "\"Apre la finestra.\"" }});
    try d.write("stories/notes.txt", "not a story");
    const before = d.fake.seen.items.len;
    const story_c = try d.read("stories/c/story.json");

    const run = try d.run(&.{"status"});
    try expectEqual(0, run.code);
    try expectEqualStrings(
        \\stories/a: translated it pt-BR; narrated it yes; staging published, matches local; production published, matches local
        \\stories/b: translated it, pt-BR missing; narrated it no; staging not published; production not published
        \\stories/c: translated it pt-BR; narrated it yes; staging published, differs from local; production not published
        \\stories/d: story.json: level: not 1 to 6
        \\stories/e: translated it pt-BR; narrated it stale; staging not published; production not published
        \\
    , run.out);

    // Read-only: no R2 request (no dict download), nothing in the folder changed.
    try expectEqual(before, d.fake.seen.items.len);
    try expectEqualStrings(story_c, try d.read("stories/c/story.json"));

    // Given folders only, in the order given.
    const given = try d.run(&.{ "status", c, a });
    try expectEqual(0, given.code);
    try expect(std.mem.startsWith(u8, given.out, "stories/c: "));
    try expectEqual(2, std.mem.count(u8, given.out, "\n"));
    try expectEqual(2, (try d.run(&.{ "status", "--staging" })).code);
}

test "AC-T2: an unreachable or unconfigured server, or no cached dict.db, says so in its column and status still prints the rest" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    const a = try d.story("a", "d0159518-99cc-46f0-bef2-b5b6f6f9a76d", &.{});
    try expectEqual(0, (try d.run(&.{ "publish", a })).code);

    d.proxies[1].set(null, true);
    const down = try d.run(&.{ "status", a });
    try expectEqual(0, down.code);
    try expectSays(down.out, "; staging unreachable (");
    try expectSays(down.out, "; production published, matches local\n");

    try d.tmp.dir.deleteFile(io, "cli.staging.env");
    try d.tmp.dir.deleteTree(io, "dict");
    const bare = try d.run(&.{ "status", a });
    try expectEqual(0, bare.code);
    try expectSays(bare.out, "; staging not configured; production published, not compared (no single dict.db in ");
}
