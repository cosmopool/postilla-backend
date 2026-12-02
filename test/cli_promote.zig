//! `--staging` and `postilla promote <folder>...` (docs/specification.md, Staging and
//! production): a command with `--staging` reads `cli.staging.env` instead of `cli.env`, and
//! promote publishes to production exactly what staging has, refusing anything else. Both run
//! in-process in a `harness.Desk`: the real servers behind proxies, and a fake R2.

const std = @import("std");
const harness = @import("harness");
const Desk = harness.Desk;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectEqualSlices = std.testing.expectEqualSlices;

const story_id = "d0159518-99cc-46f0-bef2-b5b6f6f9a76d";
const other_id = "6f1c2a10-3b4d-4e5f-8a9b-0c1d2e3f4a5b";
const feed_query = "/stories?lang=it,pt-BR";

fn expectSays(out: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, out, part) == null) {
        std.debug.print("expected the output to say '{s}', got:\n{s}\n", .{ part, out });
        return error.TestExpectedSays;
    }
}

/// A feed's records without their cursors, which differ between servers: id, lang, change
/// and sha256 of each, in feed order.
fn records(a: std.mem.Allocator, feed: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 9;
    while (at + 61 <= feed.len) : (at += 61) try out.appendSlice(a, feed[at..][0..57]);
    return out.items;
}

/// Production's feed has the same translations, with the same sha256s, as staging's.
fn expectPromoted(d: *Desk) !void {
    const a = d.arena.allocator();
    const staging = try d.get(1, feed_query);
    try expect(staging.len > 9);
    try expectEqualSlices(u8, try records(a, staging), try records(a, try d.get(0, feed_query)));
}

test "AC-S1: --staging reads cli.staging.env: publish, lists push and vocab reach staging's server and bucket, never production's" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    try d.write("stories/lists.json", "{\"genres\": {}, \"tags\": {}, \"authors\": {\"verga\": \"Giovanni Verga\"}}");
    const folder = try d.story("a", story_id, &.{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }});

    try expectEqual(0, (try d.run(&.{ "lists", "push", "--staging" })).code);
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", folder })).code);
    try expectEqual(0, (try d.run(&.{ "vocab", folder, "--staging" })).code);
    try expectEqual(0, (try d.run(&.{ "translate", folder, "--staging" })).code);
    try expectEqual(9 + 2 * 61, (try d.get(1, feed_query)).len);
    try expect(std.mem.find(u8, try d.get(1, "/authors"), "Giovanni Verga") != null);
    try expect(d.fake.stored("/postilla-staging/stories/" ++ story_id ++ "/") == 4);
    try d.tmp.dir.access(std.testing.io, "dict-staging", .{});

    // Production saw nothing: no request reached its server, its bucket or its dict cache.
    try expectEqual(0, d.proxies[0].count);
    try expectEqual(0, d.fake.stored("/postilla/stories/"));
    try expectEqual(0, d.fake.requests(.GET, "/postilla/dict/"));
    try expectEqual(9, (try d.get(0, feed_query)).len);

    // A bad line names cli.staging.env; --staging twice, or on promote, is a usage error.
    try d.write("cli.staging.env", "POSTILLA_SERVER_URL\n");
    const bad = try d.run(&.{ "publish", "--staging", folder });
    try expectEqual(1, bad.code);
    try expectSays(bad.out, "cli.staging.env: line 1");
    try expectEqual(2, (try d.run(&.{ "publish", "--staging", "--staging", folder })).code);
    try expectEqual(2, (try d.run(&.{ "promote", "--staging", folder })).code);
    try expectEqual(2, (try d.run(&.{"promote"})).code);
}

test "AC-S2: promote publishes to production exactly what staging has, creating its catalogue entries there too" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    try d.write("stories/lists.json", "{\"genres\": {}, \"tags\": {}, \"authors\": {\"verga\": \"Giovanni Verga\"}}");
    const first = try d.story("a", story_id, &.{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }});
    const second = try d.story("b", other_id, &.{});
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", first })).code);
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", second })).code);

    const run = try d.run(&.{ "promote", first, second });
    try expectEqual(0, run.code);
    try expectSays(run.out, "listed authors/verga");
    try expectSays(run.out, "published " ++ story_id);
    try expectSays(run.out, "published " ++ other_id);
    try expectPromoted(&d);
    try expectEqual(4, d.fake.stored("/postilla/stories/" ++ story_id ++ "/"));
    try expect(std.mem.find(u8, try d.get(0, "/authors"), "Giovanni Verga") != null);
}

test "AC-S3: promote refuses a translation not on staging, removed there or differing from it, before any PUT or upload, and goes on with the next folder" {
    var d: Desk = undefined;
    try d.start();
    defer d.stop();
    try d.write("stories/lists.json", "{\"genres\": {}, \"tags\": {}, \"authors\": {\"verga\": \"Giovanni Verga\"}}");
    const verga = [_][2][]const u8{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }};
    const folder = try d.story("a", story_id, &verga);
    const good = try d.story("b", other_id, &.{});
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", good })).code);

    // Never published to staging; the next folder is promoted all the same.
    const missing = try d.run(&.{ "promote", folder, good });
    try expectEqual(1, missing.code);
    try expectSays(missing.out, "it: not on staging");
    try expectSays(missing.out, "published " ++ other_id);

    // On staging, then the pt-BR changed here.
    try expectEqual(0, (try d.run(&.{ "publish", "--staging", folder })).code);
    _ = try d.story("a", story_id, &.{ verga[0], .{ "Abre a porta.", "Abre a janela." } });
    const differs = try d.run(&.{ "promote", folder });
    try expectEqual(1, differs.code);
    try expectSays(differs.out, "pt-BR: differs from staging");

    // Removed from staging.
    _ = try d.story("a", story_id, &verga);
    var buf: [1024]u8 = undefined;
    try expectEqual(200, (try d.servers[1].send("DELETE /stories/" ++ story_id ++ " HTTP/1.1\r\nauthorization: Bearer " ++ harness.token, "", &buf)).status);
    const removed = try d.run(&.{ "promote", folder });
    try expectEqual(1, removed.code);
    try expectSays(removed.out, ": not on staging");

    // Staging down: its feed fails after the retries.
    d.proxies[1].set(null, true);
    const down = try d.run(&.{ "promote", folder });
    try expectEqual(1, down.code);
    try expectSays(down.out, "staging: GET /stories: 503");
    d.proxies[1].set(null, false);

    // No staging server configured, or staging's URL as production's.
    const staging_env = try d.read("cli.staging.env");
    try d.write("cli.staging.env", "# nothing\n");
    const unset = try d.run(&.{ "promote", folder });
    try expectEqual(1, unset.code);
    try expectSays(unset.out, "cli.staging.env: POSTILLA_SERVER_URL: required");
    try d.write("cli.staging.env", staging_env);
    try d.write("cli.env", try d.read("cli.staging.env"));
    const same = try d.run(&.{ "promote", folder });
    try expectEqual(1, same.code);
    try expectSays(same.out, "staging's");

    // Production got only the good story: not the refused one's author, nor its files.
    try expectEqual(0, d.fake.stored("/postilla/stories/" ++ story_id ++ "/"));
    try expect(std.mem.find(u8, try d.get(0, "/authors"), "Giovanni Verga") == null);
    try expectEqual(9 + 2 * 61, (try d.get(0, feed_query)).len);
}

test "chaos: under seeded faults on both servers and R2, promote exits 0 or 1, never half-published, and a clean rerun converges on staging's feed" {
    for (0..3) |i| {
        const seed: u64 = (@as(u64, std.testing.random_seed) << 8) | i;
        errdefer std.debug.print("chaos: failed with seed {d} (runner --seed=0x{x})\n", .{ seed, std.testing.random_seed });
        var d: Desk = undefined;
        try d.start();
        defer d.stop();
        try d.write("stories/lists.json", "{\"genres\": {}, \"tags\": {}, \"authors\": {\"verga\": \"Giovanni Verga\"}}");
        const folder = try d.story("a", story_id, &.{.{ "\"author\": \"collodi\"", "\"author\": \"verga\"" }});
        try expectEqual(0, (try d.run(&.{ "publish", "--staging", folder })).code);
        for (&d.proxies, 0..) |*p, k| p.set(seed +% k, false);
        d.fake.setChaos(seed +% 2);

        const run = try d.run(&.{ "promote", folder });
        std.debug.print("chaos: seed {d}: {d} + {d} + {d} faults, exit {d}\n", .{ seed, d.proxies[0].faults, d.proxies[1].faults, d.fake.faults, run.code });
        try expect(run.code == 0 or run.code == 1);
        const during = try d.get(0, feed_query);
        try expect(during.len == 9 or during.len == 9 + 2 * 61);
        if (run.code == 0) try expectPromoted(&d);

        for (&d.proxies) |*p| p.set(null, false);
        d.fake.setChaos(null);
        try expectEqual(0, (try d.run(&.{ "promote", folder })).code);
        try expectPromoted(&d);
    }
}
