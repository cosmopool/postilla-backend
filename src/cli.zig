//! postilla: the authoring CLI (specification.md, The CLI). `translate`, `narrate`, `publish`
//! and `vocab` work on one story folder, `ship`, `promote` and `status` on several, and
//! `lists push` on the catalogue.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const assert = std.debug.assert;
const server = @import("server");
const wire = server.wire;
const tilla = @import("tilla");
const r2 = @import("r2");
const outbound = @import("outbound.zig");
const words = @import("words");

const usage =
    \\usage: postilla <command> <folder> [--staging]
    \\
    \\  translate <folder> [--force] [--redo <lang>]   moderate the Italian, translate the missing languages
    \\  narrate   <folder>                             narrate every language with target 1
    \\  publish   <folder>                             build the .tilla files, upload to R2, POST /stories
    \\  vocab     <folder>                             count the Italian's words by NVdB band, as the app shows
    \\  lists push                                     upload stories/lists.json's missing or changed entries
    \\  promote   <folder>...                          publish to production exactly what staging has
    \\  ship      <folder>...                          translate, narrate and publish what each folder lacks
    \\  status    [folder...]                          where each story stands, locally and on both servers
    \\
    \\Run `postilla --help` for what each command does, the story folder and the configuration.
    \\
;

/// `postilla --help` (specification.md, The CLI).
const help =
    \\postilla: moderate, translate, narrate, publish and check one Postilla story.
    \\
    \\Usage:
    \\  postilla <command> <folder> [options] [--staging]
    \\  postilla --help
    \\  postilla --version   the latest git tag and full commit hash it was built from
    \\
    \\Every story command works on story folders. It reads <folder>/story.json,
    \\checks it (the story.json rules in the spec), and writes its results back
    \\there, so any step can be rerun on its own and you can read and edit the files
    \\between steps. Keep the story folders in git. vocab never writes the folder.
    \\
    \\Commands:
    \\  translate <folder> [--force] [--redo <lang>]
    \\      Moderates the Italian (title, subtitle, sentences) with Jev, then
    \\      translates it with DeepSeek into every language the server marks with
    \\      translate 1 that story.json lacks, paragraph by paragraph. Translations
    \\      already there are kept, so hand edits survive a rerun. Writes the scores
    \\      to `moderation` and each finished language to `translations`. Does
    \\      nothing when no language is missing.
    \\        --force        translate even when moderation rejects the text; the
    \\                       scores are written with forced: true
    \\        --redo <lang>  drop <lang> (one with translate 1) and translate it again
    \\
    \\  narrate <folder>
    \\      Narrates every translation in a language the server marks with target 1
    \\      (today the Italian) with Speechify. Writes <lang>.opus (the app's audio),
    \\      <lang>.flac (the lossless master) and, in story.json, `audio`: its length,
    \\      the sha256 of the text it read and one [start_ms, end_ms] per sentence.
    \\      Rerun it after changing a translation's sentences. Listen to the .opus
    \\      before publishing.
    \\
    \\  publish <folder>
    \\      Checks the story against the server's genres, tags, authors and
    \\      languages, that every language with translate 1 is translated and every
    \\      target is narrated from its current text, then builds one .tilla per
    \\      translation, uploads the .tilla.gz, .opus and .flac files to R2 and
    \\      publishes the story with POST /stories. A genre, tag or author the
    \\      server lacks, or names otherwise, is taken from <folder>/../lists.json
    \\      (the catalogue) and sent with PUT before any upload.
    \\
    \\  vocab <folder>
    \\      Counts the Italian's words by NVdB band with dict.db, the same count
    \\      publish writes as band_words: the total, each band (1 fondamentale,
    \\      2 alto uso, 3 alta disponibilità, 0 outside or not found) with its
    \\      share, the share outside band 1, then every word outside band 1,
    \\      normalized, with its band and count, most frequent first. Prints to
    \\      stdout; writes nothing but the dict cache. Uses the build in POSTILLA_DICT_DIR
    \\      when there is exactly one, with no network and no other variable;
    \\      otherwise downloads the current one as publish does, which needs the
    \\      POSTILLA_R2_* variables. Run publish (or empty the cache) to update it.
    \\
    \\  lists push
    \\      Sends every genre, tag and author in stories/lists.json that the server
    \\      lacks, or names otherwise, with PUT. Needs only POSTILLA_SERVER_URL and
    \\      POSTILLA_AUTHOR_TOKEN.
    \\
    \\  promote <folder>...
    \\      For each folder, builds the .tilla files as publish does and checks that
    \\      staging's feed has every translation published with the same sha256
    \\      ("not on staging", "differs from staging"), then publishes it to
    \\      production. Production's configuration comes from ./cli.env (and the
    \\      environment), staging's server from POSTILLA_SERVER_URL in
    \\      ./cli.staging.env. A refused folder doesn't stop the next one; the exit
    \\      code is 1 if any failed.
    \\
    \\  ship <folder>...
    \\      For each folder, runs only what is missing, in order: translate when a
    \\      language with translate 1 is missing; narrate each target whose audio is
    \\      missing, no longer matches its text, or lacks its .opus or .flac; then
    \\      publish. It doesn't stop for listening: review on staging (ship --staging,
    \\      then promote). A folder that fails stops at that step with its line, and
    \\      ship goes on with the next; the exit code is 1 if any failed.
    \\
    \\  status [folder...]
    \\      One line per story (default: every folder under ./stories with a
    \\      story.json): its translations, whether each target is narrated from its
    \\      current text, and on staging and on production whether it is published
    \\      and matches the local build (made with the cached dict.db, never
    \\      downloaded). Needs only the two POSTILLA_SERVER_URLs; a server that
    \\      doesn't answer is shown as unreachable. Writes nothing.
    \\
    \\  --staging
    \\      On every command but promote and status: read ./cli.staging.env instead of
    \\      ./cli.env, so the command talks to staging's server, bucket and dict
    \\      cache. The intended flow is publish --staging, check the app against
    \\      staging, then promote.
    \\
    \\Story folder:
    \\  story.json             the story: header fields, every translation,
    \\                         moderation scores, narration times
    \\  <lang>.opus, .flac     written by narrate
    \\  ../lists.json          the catalogue: every genre, tag and author with its names
    \\
    \\Configuration:
    \\  Read from the environment, then from ./cli.env, or ./cli.staging.env with
    \\  --staging (KEY=value lines, # comments); a variable set in the environment
    \\  wins. See cli.env.example.
    \\  Required (vocab needs none of them with a cached dict.db, else only R2's):
    \\    POSTILLA_SERVER_URL            base URL of postilla-server
    \\    POSTILLA_AUTHOR_TOKEN          the server's token, for POST /stories and the list PUTs
    \\    POSTILLA_OPENCODE_KEY          OpenCode key (Jev, DeepSeek)
    \\    POSTILLA_SPEECHIFY_KEY         Speechify key
    \\    POSTILLA_R2_ACCOUNT_ID         Cloudflare account id
    \\    POSTILLA_R2_ACCESS_KEY_ID      R2 S3 access key id
    \\    POSTILLA_R2_SECRET_ACCESS_KEY  R2 S3 secret key
    \\    POSTILLA_R2_BUCKET             the public bucket (stories, dictionary)
    \\  Optional:
    \\    POSTILLA_R2_ENDPOINT           R2's S3 URL; default https://<account>.r2.cloudflarestorage.com
    \\    POSTILLA_OPENCODE_URL          default https://opencode.ai/inference
    \\    POSTILLA_SPEECHIFY_URL         default https://api.speechify.ai
    \\    POSTILLA_DICT_DIR              where dict.db is cached; default ./dict
    \\    POSTILLA_MODERATION_THRESHOLD  minimum P(none) to pass, 0 to 1; default 0.9
    \\
    \\Outside calls get 4 tries (waits of 5 s, 30 s, 2 min) on a network error, a
    \\timeout, a 429 or a 5xx.
    \\
    \\Exit codes:
    \\  0  done (and for --help and --version)
    \\  1  a step failed: one line on stderr names it; story.json is left as it
    \\     was before that step
    \\  2  usage error
    \\
;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    std.process.exit(run(init.io, a, init.environ_map, .cwd(), try init.minimal.args.toSlice(a)));
}

/// Runs the command in `args` (program name first) with `env` and `cwd` as the process's
/// environment and current directory, printing to stderr. Returns the exit code: 0 done,
/// 1 failed, 2 usage error.
pub fn run(io: Io, arena: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, args: []const [:0]const u8) u8 {
    var buf: [4096]u8 = undefined;
    var out = Io.File.stderr().writerStreaming(io, &buf);
    defer out.interface.flush() catch {};
    if (args.len == 2 and (std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "help"))) {
        var stdout = Io.File.stdout().writerStreaming(io, &.{});
        stdout.interface.writeAll(help) catch {};
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        var stdout = Io.File.stdout().writerStreaming(io, &.{});
        stdout.interface.writeAll("postilla " ++ server.version ++ "\n") catch {};
        return 0;
    }
    const cmd = std.meta.stringToEnum(Command, if (args.len >= 2) args[1] else "") orelse .none;
    var o: Options = .{};
    var folders: std.ArrayList([]const u8) = .empty;
    var ok = cmd != .none;
    var i: usize = 2;
    if (cmd == .lists) {
        ok = args.len > 2 and std.mem.eql(u8, args[2], "push");
        i = 3;
    }
    while (ok and i < args.len) : (i += 1) {
        const arg = args[i];
        if (cmd != .promote and cmd != .status and !o.staging and std.mem.eql(u8, arg, "--staging")) {
            o.staging = true;
        } else if (cmd == .translate and !o.force and std.mem.eql(u8, arg, "--force")) {
            o.force = true;
        } else if (cmd == .translate and o.redo.len == 0 and std.mem.eql(u8, arg, "--redo") and i + 1 < args.len) {
            i += 1;
            o.redo = args[i];
        } else if (std.mem.startsWith(u8, arg, "--")) {
            ok = false;
        } else folders.append(arena, arg) catch {
            ok = false;
        };
    }
    const n = folders.items.len;
    ok = ok and switch (cmd) {
        .lists => n == 0,
        .promote, .ship => n >= 1,
        .status => true,
        else => n == 1,
    };
    if (!ok) {
        out.interface.writeAll(usage) catch {};
        return 2;
    }
    const done = switch (cmd) {
        .lists => listsPush(io, arena, env, cwd, &out.interface, o.staging),
        .promote => promote(io, arena, env, cwd, folders.items, &out.interface),
        .ship => ship(io, arena, env, cwd, folders.items, &out.interface, o.staging),
        .status => statusReport(io, arena, env, cwd, folders.items, &out.interface),
        else => command(io, arena, env, cwd, folders.items[0], &out.interface, cmd, o),
    };
    return done catch |err| switch (err) {
        error.Reported => 1,
        else => fail(&out.interface, "{s}: {t}", .{ args[1], err }),
    };
}

const Command = enum { none, translate, narrate, publish, vocab, lists, promote, ship, status };

/// What a command's flags ask for.
const Options = struct {
    /// `--staging`: `./cli.staging.env` instead of `./cli.env`.
    staging: bool = false,
    /// translate: `--force`, `--redo <lang>`.
    force: bool = false,
    redo: []const u8 = "",
    /// narrate, for ship: skip a language whose narration matches its text and has its files.
    stale_only: bool = false,
    /// publish, for promote: the staging server whose feed must have every translation as built.
    staging_url: []const u8 = "",
};

/// The configuration file `--staging` picks.
fn envFile(staging: bool) []const u8 {
    return if (staging) "cli.staging.env" else "cli.env";
}

/// Prints one line naming what failed; returns exit code 1.
fn fail(w: *Io.Writer, comptime format: []const u8, args: anytype) u8 {
    w.print(format ++ "\n", args) catch {};
    return 1;
}

/// Prints one line naming what failed; the command then exits 1.
fn reported(w: *Io.Writer, comptime format: []const u8, args: anytype) error{Reported} {
    w.print(format ++ "\n", args) catch {};
    return error.Reported;
}

/// Adds the `KEY=value` lines of `name` in the current directory to `env`, under the
/// variables `env` already has (specification.md, Configuration › CLI). No file adds nothing.
fn loadEnv(io: Io, a: Allocator, cwd: Io.Dir, name: []const u8, env: *std.process.Environ.Map, w: *Io.Writer) !void {
    const text = cwd.readFileAlloc(io, name, a, .limited(1 << 20)) catch |err| return if (err == error.FileNotFound) {} else err;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse 0;
        if (eq == 0) return reported(w, "{s}: line {d}: not KEY=value", .{ name, n });
        if (!env.contains(line[0..eq])) try env.put(line[0..eq], line[eq + 1 ..]);
    }
}

/// One row of a list: its names (genres and tags 3, authors and languages 1), and for a
/// language its `target` and `translate`.
const ListRow = struct { names: [3][]const u8 = @splat(""), flags: [2]u8 = @splat(0) };

/// The genres, tags, authors and languages, by id: the server's, or the catalogue's
/// (`lists.json`, without languages).
const Lists = [4]std.StringArrayHashMapUnmanaged(ListRow);

const list_paths = [4][]const u8{ "genres", "tags", "authors", "languages" };
/// Each list's name count, and its `GET` and `PUT` body magics.
const list_names = [4]usize{ 3, 3, 1, 1 };
const list_magics = [4]*const [4]u8{ "GNRS", "TAGS", "AUTH", "LANG" };
const put_magics = [3]*const [4]u8{ "GNRP", "TAGP", "AUTP" };

/// The server's lists (`GET /genres`, `/tags`, `/authors`, `/languages`).
fn getLists(io: Io, a: Allocator, server_url: []const u8, w: *Io.Writer) !Lists {
    var lists: Lists = @splat(.empty);
    for (&lists, list_paths, list_magics, list_names) |*l, path, magic, names| {
        const res = try outbound.request(io, a, .{}, .GET, try std.fmt.allocPrint(a, "{s}/{s}", .{ server_url, path }), &.{}, "", "");
        if (res.status != .ok) return reported(w, "GET /{s}: {d}", .{ path, @backingInt(res.status) });
        var r: wire.Reader = .{ .buf = res.body };
        try r.header(magic);
        for (0..try r.int(u16)) |_| {
            const list_id = try r.str();
            var row: ListRow = .{};
            for (row.names[0..names]) |*n| n.* = try r.str();
            if (magic[0] == 'L') row.flags = .{ try r.int(u8), try r.int(u8) };
            try l.put(a, list_id, row);
        }
    }
    return lists;
}

/// The catalogue (specification.md, Catalogue): `path` in `dir`, checked, as `Lists`. With
/// `optional`, a missing file is an empty catalogue. `shown` names it in a failure.
fn readCatalogue(io: Io, a: Allocator, dir: Io.Dir, path: []const u8, shown: []const u8, optional: bool, w: *Io.Writer) !Lists {
    var lists: Lists = @splat(.empty);
    const text = dir.readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| {
        if (optional and err == error.FileNotFound) return lists;
        return reported(w, "{s}: {t}", .{ shown, err });
    };
    const Names = struct { it: []const u8, pt_br: []const u8, en: []const u8 };
    const file = std.json.parseFromSliceLeaky(struct {
        genres: std.json.ArrayHashMap(Names),
        tags: std.json.ArrayHashMap(Names),
        authors: std.json.ArrayHashMap([]const u8),
    }, a, text, .{}) catch |err| return reported(w, "{s}: {t}", .{ shown, err });
    for ([_]std.StringArrayHashMapUnmanaged(Names){ file.genres.map, file.tags.map }, 0..) |m, k| {
        for (m.keys(), m.values()) |id, n| try lists[k].put(a, id, .{ .names = .{ n.it, n.pt_br, n.en } });
    }
    for (file.authors.map.keys(), file.authors.map.values()) |id, name| try lists[2].put(a, id, .{ .names = .{ name, "", "" } });
    for (lists[0..3], list_paths[0..3], list_names[0..3]) |l, path_name, names| {
        for (l.keys(), l.values()) |id, row| {
            if (!wire.isListId(id)) return reported(w, "{s}: {s}: '{s}': not 1 to 64 of a-z, 0-9 and -", .{ shown, path_name, id });
            for (row.names[0..names]) |n| if (n.len == 0 or !std.unicode.utf8ValidateSlice(n)) return reported(w, "{s}: {s}: '{s}': empty name", .{ shown, path_name, id });
        }
    }
    return lists;
}

/// A `PUT /<list>/<id>` to send: the path without its slash, and the body.
const Put = struct { path: []const u8, body: []const u8 };

/// Appends to `puts` the `PUT` that makes the server's row `id` of list `k` (0 genres, 1 tags,
/// 2 authors) what the catalogue says, unless it already is. Returns false when neither has `id`.
fn plan(a: Allocator, server_lists: *const Lists, catalogue: *const Lists, k: usize, id: []const u8, puts: *std.ArrayList(Put)) !bool {
    const have = server_lists[k].get(id);
    const want = catalogue[k].get(id) orelse return have != null;
    if (have) |h| {
        for (h.names, want.names) |x, y| {
            if (!std.mem.eql(u8, x, y)) break;
        } else return true;
    }
    const names = want.names[0..list_names[k]];
    var size: usize = 5;
    for (names) |n| size += wire.strSize(n);
    try puts.append(a, .{
        .path = try std.fmt.allocPrint(a, "{s}/{s}", .{ list_paths[k], id }),
        .body = wire.writeNames(put_magics[k], names, try a.alloc(u8, size)),
    });
    return true;
}

/// Sends every `PUT` in `puts`, one at a time, printing `listed <list>/<id>` for each.
fn putAll(io: Io, a: Allocator, server_url: []const u8, token: []const u8, puts: []const Put, w: *Io.Writer) !void {
    const auth = try std.fmt.allocPrint(a, "Bearer {s}", .{token});
    for (puts) |p| {
        const res = outbound.request(io, a, .{}, .PUT, try std.fmt.allocPrint(a, "{s}/{s}", .{ server_url, p.path }), &.{.{ .name = "authorization", .value = auth }}, p.body, "") catch |err|
            return reported(w, "PUT /{s}: {t}", .{ p.path, err });
        if (res.status != .ok and res.status != .created) return reported(w, "PUT /{s}: {d} {s}", .{ p.path, @backingInt(res.status), std.mem.trimEnd(u8, res.body, "\n") });
        try w.print("listed {s}\n", .{p.path});
    }
}

/// What a server's feed says of one translation: `change` (1 published, 2 removed) and the
/// sha256 of its `.tilla`.
const Published = struct { change: u8 = 0, sha256: [32]u8 = @splat(0) };

/// A feed by story id and language: the 16 bytes of the id, then the 8 of the `lang`.
const Feed = std.AutoArrayHashMapUnmanaged([24]u8, Published);

fn feedKey(id: wire.StoryId, lang: wire.Lang) [24]u8 {
    return id.bytes ++ lang.bytes;
}

/// `GET /stories` on `url` for `langs`, 4 languages to a request: every translation in it. A
/// failure sets `why` to the error or the status and reason line.
fn getFeed(io: Io, a: Allocator, url: []const u8, langs: []const []const u8, why: *[]const u8) !Feed {
    var feed: Feed = .empty;
    var at: usize = 0;
    while (at < langs.len) : (at += 4) {
        const query = try std.mem.join(a, ",", langs[at..@min(at + 4, langs.len)]);
        const res = outbound.request(io, a, .{}, .GET, try std.fmt.allocPrint(a, "{s}/stories?lang={s}", .{ url, query }), &.{}, "", "") catch |err| {
            why.* = @errorName(err);
            return error.Failed;
        };
        if (res.status != .ok) {
            why.* = try std.fmt.allocPrint(a, "{d} {s}", .{ @backingInt(res.status), std.mem.trimEnd(u8, res.body, "\n") });
            return error.Failed;
        }
        var r: wire.Reader = .{ .buf = res.body };
        why.* = "not a FEED body";
        r.header("FEED") catch return error.Failed;
        for (0..r.int(u32) catch return error.Failed) |_| {
            const key = (r.bytes(24) catch return error.Failed)[0..24].*;
            const change = r.int(u8) catch return error.Failed;
            try feed.put(a, key, .{ .change = change, .sha256 = (r.bytes(32) catch return error.Failed)[0..32].* });
            _ = r.int(u32) catch return error.Failed;
        }
    }
    return feed;
}

/// `postilla promote <folder>...` (specification.md): `publish` to production of each
/// folder, refused unless staging's feed has every translation as built here.
fn promote(io: Io, a: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, folders: []const []const u8, w: *Io.Writer) !u8 {
    // Staging's server is the one in cli.staging.env; the environment speaks for production.
    var staging_env: std.process.Environ.Map = .init(a);
    try loadEnv(io, a, cwd, "cli.staging.env", &staging_env, w);
    const staging_url = staging_env.get("POSTILLA_SERVER_URL") orelse "";
    if (staging_url.len == 0) return reported(w, "cli.staging.env: POSTILLA_SERVER_URL: required", .{});
    var failed = false;
    for (folders) |folder| {
        const code = command(io, a, env, cwd, folder, w, .publish, .{ .staging_url = staging_url }) catch |err| switch (err) {
            error.Reported => 1,
            else => fail(w, "promote {s}: {t}", .{ folder, err }),
        };
        failed = failed or code != 0;
    }
    return @intFromBool(failed);
}

/// `postilla ship [--staging] <folder>...` (specification.md): for each folder, `translate`
/// (which does nothing when no language is missing), `narrate` of the stale targets only, then
/// `publish`, stopping the folder at the first step that fails and going on with the next.
fn ship(io: Io, a: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, folders: []const []const u8, w: *Io.Writer, staging: bool) !u8 {
    var failed = false;
    for (folders) |folder| {
        try w.print("ship {s}\n", .{folder});
        for ([_]Command{ .translate, .narrate, .publish }) |step| {
            const code = command(io, a, env, cwd, folder, w, step, .{ .staging = staging, .stale_only = true }) catch |err| switch (err) {
                error.Reported => 1,
                else => fail(w, "{t}: {t}", .{ step, err }),
            };
            if (code == 0) continue;
            failed = true;
            break;
        }
    }
    return @intFromBool(failed);
}

/// `postilla status [folder...]` (specification.md): one line per story, from the folders, a
/// local build with the cached `dict.db`, and each server's languages and feed. Writes nothing.
fn statusReport(io: Io, a: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, given: []const []const u8, w: *Io.Writer) !u8 {
    // Staging, then production: each configuration, its server's languages and feed, and the
    // cached dict.db its builds use. `state` is empty for a server that answered.
    const Server = struct { name: []const u8, env: std.process.Environ.Map, state: []const u8 = "", languages: std.StringArrayHashMapUnmanaged(ListRow) = .empty, feed: Feed = .empty, dict: [:0]const u8 = "", no_dict: []const u8 = "" };
    var servers = [2]Server{ .{ .name = "staging", .env = .init(a) }, .{ .name = "production", .env = env.* } };
    try loadEnv(io, a, cwd, "cli.staging.env", &servers[0].env, w);
    try loadEnv(io, a, cwd, "cli.env", &servers[1].env, w);
    for (&servers) |*sv| {
        const dict_env = sv.env.get("POSTILLA_DICT_DIR") orelse "";
        const dict_dir = if (dict_env.len > 0) dict_env else "./dict";
        var builds: usize = 0;
        if (cwd.openDir(io, dict_dir, .{ .iterate = true })) |d| {
            defer d.close(io);
            var entries = d.iterate();
            while (try entries.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".db")) {
                builds += 1;
                sv.dict = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dict_dir, e.name }, 0);
            };
        } else |_| {}
        if (builds != 1) sv.no_dict = try std.fmt.allocPrint(a, "no single dict.db in {s}", .{dict_dir});

        const url = sv.env.get("POSTILLA_SERVER_URL") orelse "";
        if (url.len == 0) {
            sv.state = "not configured";
            continue;
        }
        var quiet: Io.Writer = .failing;
        const lists = getLists(io, a, url, &quiet) catch |err| {
            sv.state = try std.fmt.allocPrint(a, "unreachable ({s})", .{if (err == error.Reported) "a list request failed" else @errorName(err)});
            continue;
        };
        sv.languages = lists[3];
        var why: []const u8 = "";
        sv.feed = getFeed(io, a, url, lists[3].keys(), &why) catch |err| {
            sv.state = if (err == error.Failed) try std.fmt.allocPrint(a, "unreachable ({s})", .{why}) else return err;
            continue;
        };
    }
    // The languages, with their target and translate: production's, else staging's.
    const languages = if (servers[1].state.len == 0) &servers[1].languages else &servers[0].languages;

    var folders: std.ArrayList([]const u8) = .empty;
    try folders.appendSlice(a, given);
    if (given.len == 0) {
        var stories = cwd.openDir(io, "stories", .{ .iterate = true }) catch |err| return reported(w, "stories: {t}", .{err});
        defer stories.close(io);
        var entries = stories.iterate();
        while (try entries.next(io)) |e| {
            if (e.kind != .directory) continue;
            const folder = try std.fmt.allocPrint(a, "stories/{s}", .{e.name});
            if (cwd.access(io, try std.fmt.allocPrint(a, "{s}/story.json", .{folder}), .{})) |_| try folders.append(a, folder) else |_| {}
        }
        std.mem.sort([]const u8, folders.items, {}, struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan);
    }

    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const o = &stdout.interface;
    for (folders.items) |folder| {
        try o.print("{s}: ", .{folder});
        var dir = cwd.openDir(io, folder, .{}) catch |err| {
            try o.print("{t}\n", .{err});
            continue;
        };
        defer dir.close(io);
        var why: []const u8 = "";
        const story = loadStory(io, a, dir, folder, &why) catch |err| {
            try o.print("{s}\n", .{if (err == error.Invalid) why else @errorName(err)});
            continue;
        };
        const id = wire.StoryId.parse(story.id) catch {
            try o.writeAll("story.json: id: not a UUID\n");
            continue;
        };
        const translations = story.translations.map;

        try o.writeAll("translated");
        for (translations.keys()) |lang| try o.print(" {s}", .{lang});
        for (languages.keys(), languages.values()) |lang, row| {
            if (row.flags[1] == 1 and !translations.contains(lang)) try o.print(", {s} missing", .{lang});
        }
        // Each target: narrated from its current text with both files, stale, or not narrated.
        try o.writeAll("; narrated");
        var targets: usize = 0;
        for (translations.keys(), translations.values()) |lang, t| {
            if ((languages.get(lang) orelse ListRow{}).flags[0] != 1 and t.audio == null) continue;
            targets += 1;
            var text: Sha256 = .init(.{});
            for (t.paragraphs, 0..) |p, i| for (p, 0..) |sentence, j| {
                text.update(if (j > 0) " " else if (i > 0) "\n" else "");
                text.update(sentence);
            };
            var files = true;
            for ([_][]const u8{ "opus", "flac" }) |ext| {
                dir.access(io, try std.fmt.allocPrint(a, "{s}.{s}", .{ lang, ext }), .{}) catch {
                    files = false;
                };
            }
            const state = if (t.audio == null) "no" else if (!std.mem.eql(u8, t.audio.?.text_sha256, &std.fmt.bytesToHex(text.finalResult(), .lower))) "stale" else if (!files) "files missing" else "yes";
            try o.print(" {s} {s}", .{ lang, state });
        }
        if (targets == 0) try o.writeAll(" none");

        for (&servers) |*sv| {
            try o.print("; {s} ", .{sv.name});
            if (sv.state.len > 0) {
                try o.writeAll(sv.state);
                continue;
            }
            var published: usize = 0;
            var removed: usize = 0;
            for (sv.feed.keys(), sv.feed.values()) |key, p| {
                if (!std.mem.eql(u8, key[0..16], &id.bytes)) continue;
                published += @intFromBool(p.change == 1);
                removed += @intFromBool(p.change == 2);
            }
            if (published == 0) {
                try o.writeAll(if (removed > 0) "removed" else "not published");
                continue;
            }
            // Compare with what publish would build here, with this server's dict.db.
            if (sv.no_dict.len > 0) {
                try o.print("published, not compared ({s})", .{sv.no_dict});
                continue;
            }
            const prepared = prepare(io, a, dir, folder, &story, id, &sv.languages, &why) catch |err| {
                try o.print("published, not compared ({s})", .{if (err == error.Invalid) why else @errorName(err)});
                continue;
            };
            var same = published == prepared.inputs.len;
            for (prepared.inputs) |in| {
                const built = tilla.build(a, in, sv.dict) catch |err| {
                    why = try std.fmt.allocPrint(a, "{s}.tilla: {t}", .{ in.lang.text(), err });
                    same = false;
                    break;
                };
                const p = sv.feed.get(feedKey(id, in.lang)) orelse Published{};
                same = same and p.change == 1 and std.mem.eql(u8, &p.sha256, &built.sha256);
            } else why = "";
            try o.print("published, {s}", .{if (why.len > 0) why else if (same) "matches local" else "differs from local"});
        }
        try o.writeAll("\n");
    }
    try o.flush();
    return 0;
}

/// `postilla lists push` (specification.md): every genre, tag and author in
/// `stories/lists.json` that the server lacks, or names otherwise, goes up with `PUT`.
fn listsPush(io: Io, a: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, w: *Io.Writer, staging: bool) !u8 {
    try loadEnv(io, a, cwd, envFile(staging), env, w);
    for ([_][]const u8{ "POSTILLA_SERVER_URL", "POSTILLA_AUTHOR_TOKEN" }) |name|
        if (@as([]const u8, env.get(name) orelse "").len == 0) return reported(w, "{s}: required", .{name});
    const server_url = env.get("POSTILLA_SERVER_URL").?;
    const catalogue = try readCatalogue(io, a, cwd, "stories/lists.json", "stories/lists.json", false, w);
    const lists = try getLists(io, a, server_url, w);
    var puts: std.ArrayList(Put) = .empty;
    for (0..3) |k| for (catalogue[k].keys()) |id| {
        _ = try plan(a, &lists, &catalogue, k, id, &puts);
    };
    try putAll(io, a, server_url, env.get("POSTILLA_AUTHOR_TOKEN").?, puts.items, w);
    if (puts.items.len == 0) try w.writeAll("lists: the server has every entry\n");
    return 0;
}

/// Asks Jev (specification.md, Moderation) for the scores of `state`, in the order of
/// `story.json`'s `moderation`, into `scores`. Returns Jev's status; `scores` is set only on
/// a 200.
pub fn moderate(io: Io, a: Allocator, base: []const u8, headers: []const std.http.Header, state: []const u8, scores: *[6]f64) !std.http.Status {
    const res = try outbound.request(io, a, .{}, .POST, try std.fmt.allocPrint(a, "{s}/systemone/v1/systemone", .{base}), headers, try std.json.Stringify.valueAlloc(a, .{
        .model = "jev-1.13",
        .state = state,
        .questions = .{ .hate = .{ .type = "choice", .instructions = "Does this Italian text contain hate speech? Pick the kind, or none.", .criteria = .{
            .none = "No hate speech: the text attacks no group for who they are",
            .homophobic = "Attacks or demeans people for their sexual orientation or gender identity",
            .racist = "Attacks or demeans people for their race, ethnicity or nationality",
            .sexist = "Attacks or demeans people for their sex or gender",
            .religious = "Attacks or demeans people for their religion",
            .other_hate = "Attacks or demeans another protected group, such as disabled people",
        } } },
    }, .{}), "");
    if (res.status != .ok) return res.status;
    const p = (try std.json.parseFromSliceLeaky(struct { answers: struct { hate: struct { probabilities: struct { none: f64, homophobic: f64, racist: f64, sexist: f64, religious: f64, other_hate: f64 } } } }, a, res.body, .{ .ignore_unknown_fields = true })).answers.hate.probabilities;
    scores.* = .{ p.none, p.homophobic, p.racist, p.sexist, p.religious, p.other_hate };
    return .ok;
}

/// The English name DeepSeek's system message gives each language with `translate` 1.
const prompt_names: std.StaticStringMap([]const u8) = .initComptime(.{.{ "pt-BR", "Brazilian Portuguese" }});

/// Speechify's `voice_id` and `language` for each language with `target` 1.
const voices: std.StaticStringMap([2][]const u8) = .initComptime(.{.{ "it", .{ "daniele-agent", "it-IT" } }});

/// DeepSeek's system message, `{0s}` the prompt name and `{1s}` the CEFR level.
const system_message =
    \\You translate short Italian stories into {0s} for {0s} speakers learning Italian.
    \\
    \\- Write natural {0s}, the way a native writer would, not word for word.
    \\- Keep each sentence's meaning inside that sentence. Never move, merge or split content between sentences.
    \\- Keep the names of people and places as they are in the Italian.
    \\- The story is CEFR level {1s}. Keep the {0s} as simple as the Italian.
    \\- The user message is a JSON object with "title" (the story's title), "previous" (the previous paragraph's Italian sentences, for context only; do not translate them) and "sentences" (the Italian sentences to translate).
    \\- Reply with only a JSON array of strings: one {0s} sentence per Italian sentence, in the same order, the same count. No commentary, no code fences.
;

/// `postilla translate`, `narrate`, `publish` and `vocab <folder>` (specification.md, The
/// CLI): the configuration and `story.json`'s rules, which all share, then `vocab`'s report,
/// or the server's lists and `translate`'s moderation and translations, `narrate`'s
/// Speechify streams, or `publish`'s `.tilla` builds, uploads and last `POST /stories`.
/// Nothing goes to OpenCode, Speechify or R2 until every check has passed.
fn command(io: Io, a: Allocator, env: *std.process.Environ.Map, cwd: Io.Dir, folder: []const u8, w: *Io.Writer, cmd: Command, opts: Options) !u8 {
    assert(cmd != .none and cmd != .lists);
    const translate = cmd == .translate;
    const narrate = cmd == .narrate;
    const force = opts.force;
    const redo = opts.redo;
    try loadEnv(io, a, cwd, envFile(opts.staging), env, w);
    for ([_][]const u8{
        "POSTILLA_SERVER_URL",    "POSTILLA_AUTHOR_TOKEN",     "POSTILLA_OPENCODE_KEY",         "POSTILLA_SPEECHIFY_KEY",
        "POSTILLA_R2_ACCOUNT_ID", "POSTILLA_R2_ACCESS_KEY_ID", "POSTILLA_R2_SECRET_ACCESS_KEY", "POSTILLA_R2_BUCKET",
    }) |name| if (cmd != .vocab and @as([]const u8, env.get(name) orelse "").len == 0) return fail(w, "{s}: required", .{name});
    const server_url = env.get("POSTILLA_SERVER_URL") orelse "";
    if (opts.staging_url.len > 0 and std.mem.eql(u8, opts.staging_url, server_url)) return fail(w, "promote: POSTILLA_SERVER_URL is staging's", .{});
    const endpoint = env.get("POSTILLA_R2_ENDPOINT") orelse "";
    if (endpoint.len > 0 and std.mem.find(u8, endpoint, "://") == null) return fail(w, "POSTILLA_R2_ENDPOINT: not a URL", .{});
    const opencode_env = env.get("POSTILLA_OPENCODE_URL") orelse "";
    const opencode = if (opencode_env.len > 0) opencode_env else "https://opencode.ai/inference";
    if (translate and std.mem.find(u8, opencode, "://") == null) return fail(w, "POSTILLA_OPENCODE_URL: not a URL", .{});
    const speechify_env = env.get("POSTILLA_SPEECHIFY_URL") orelse "";
    const speechify = if (speechify_env.len > 0) speechify_env else "https://api.speechify.ai";
    if (narrate and std.mem.find(u8, speechify, "://") == null) return fail(w, "POSTILLA_SPEECHIFY_URL: not a URL", .{});
    const threshold_env = env.get("POSTILLA_MODERATION_THRESHOLD") orelse "";
    const threshold = std.fmt.parseFloat(f64, if (threshold_env.len > 0) threshold_env else "0.9") catch -1;
    if (translate and !(threshold >= 0 and threshold <= 1)) return fail(w, "POSTILLA_MODERATION_THRESHOLD: not a number from 0 to 1", .{});
    const client: r2.Client = .{
        .endpoint = if (endpoint.len > 0) endpoint else try std.fmt.allocPrint(a, "https://{s}.r2.cloudflarestorage.com", .{env.get("POSTILLA_R2_ACCOUNT_ID") orelse ""}),
        .bucket = env.get("POSTILLA_R2_BUCKET") orelse "",
        .access_key_id = env.get("POSTILLA_R2_ACCESS_KEY_ID") orelse "",
        .secret_access_key = env.get("POSTILLA_R2_SECRET_ACCESS_KEY") orelse "",
    };
    const dict_env = env.get("POSTILLA_DICT_DIR") orelse "";
    const dict_dir = if (dict_env.len > 0) dict_env else "./dict";

    var dir = cwd.openDir(io, folder, .{}) catch |err| return fail(w, "{s}: {t}", .{ folder, err });
    defer dir.close(io);
    var why: []const u8 = "";
    var story = loadStory(io, a, dir, folder, &why) catch |err| return if (err == error.Invalid) fail(w, "{s}", .{why}) else err;
    const id = try wire.StoryId.parse(story.id);
    const translations = story.translations.map;
    const it = translations.get("it").?;

    if (cmd == .vocab) {
        // The cached build when it is the only one, with no network; else the current one
        // from R2, as publish gets it.
        var cached: [:0]const u8 = "";
        var builds: usize = 0;
        if (cwd.openDir(io, dict_dir, .{ .iterate = true })) |d| {
            defer d.close(io);
            var entries = d.iterate();
            while (try entries.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".db")) {
                builds += 1;
                cached = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dict_dir, e.name }, 0);
            };
        } else |err| if (err != error.FileNotFound) return fail(w, "dict: {t}", .{err});
        if (builds != 1) for ([_][]const u8{ "POSTILLA_R2_ACCOUNT_ID", "POSTILLA_R2_ACCESS_KEY_ID", "POSTILLA_R2_SECRET_ACCESS_KEY", "POSTILLA_R2_BUCKET" }) |name| {
            if (@as([]const u8, env.get(name) orelse "").len == 0) return fail(w, "{s}: required, no single dict.db in {s}", .{ name, dict_dir });
        };
        const dict = if (builds == 1) cached else dictPath(io, a, cwd, client, dict_dir) catch |err| return fail(w, "dict: {t}", .{err});

        // Every Italian word's band, as `tilla.build` counts `band_words`; each word outside
        // band 1 counted under its band and normalized form, the band's digit first.
        var bands = tilla.Bands.open(dict) catch |err| return fail(w, "dict.db {s}: {t}", .{ dict, err });
        defer bands.close();
        const key_buf = try a.alloc(u8, 3 << 16);
        var counts: [4]u32 = @splat(0);
        var outside: std.StringArrayHashMapUnmanaged(u32) = .empty;
        for (it.paragraphs) |p| for (p) |s| {
            for (words.split(s, try a.alloc(words.Span, s.len)), 0..) |span, k| {
                const word = s[span.start..span.end];
                const band = bands.band(word, k == 0, key_buf) catch |err| return fail(w, "dict.db {s}: {t}", .{ dict, err });
                counts[band] += 1;
                if (band == 1) continue;
                const key = try a.alloc(u8, 1 + word.len);
                key[0] = '0' + @as(u8, band);
                const norm = words.normalize(word, key[1..]);
                const entry = try outside.getOrPutValue(a, key[0 .. 1 + norm.len], 0);
                entry.value_ptr.* += 1;
            }
        };
        const Sort = struct {
            keys: []const []const u8,
            values: []const u32,
            pub fn lessThan(c: @This(), x: usize, y: usize) bool {
                if (c.values[x] != c.values[y]) return c.values[x] > c.values[y];
                return std.mem.order(u8, c.keys[x][1..], c.keys[y][1..]).compare(.lt) or
                    (std.mem.eql(u8, c.keys[x][1..], c.keys[y][1..]) and c.keys[x][0] < c.keys[y][0]);
            }
        };
        outside.sort(Sort{ .keys = outside.keys(), .values = outside.values() });

        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        const o = &stdout.interface;
        const total = counts[0] + counts[1] + counts[2] + counts[3];
        const share = struct {
            fn f(n: u32, of: u32) f64 {
                return if (of == 0) 0 else 100 * @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(of));
            }
        }.f;
        try o.print("words {d}\n", .{total});
        for ([_]u2{ 1, 2, 3, 0 }, [_][]const u8{ "fondamentale         ", "alto uso             ", "alta disponibilità   ", "outside or not found " }) |band, name|
            try o.print("band {d} {s}{d:>6} {d:>5.1}%\n", .{ band, name, counts[band], share(counts[band], total) });
        try o.print("not in band 1               {d:>6} {d:>5.1}%\n", .{ total - counts[1], share(total - counts[1], total) });
        if (outside.count() > 0) try o.writeAll("\nnot in band 1, most frequent first (count, band, word):\n");
        for (outside.keys(), outside.values()) |key, n| try o.print("{d:>6}  {c}  {s}\n", .{ n, key[0], key[1..] });
        try o.flush();
        return 0;
    }

    // The server's lists, each language with its `target` and `translate`.
    const lists = try getLists(io, a, server_url, w);
    if (translate) {
        // The languages to do: translate 1, and missing or the one --redo names.
        if (redo.len > 0 and (lists[3].get(redo) orelse ListRow{}).flags[1] != 1) return fail(w, "--redo {s}: not a language with translate 1", .{redo});
        var todo: std.ArrayList([2][]const u8) = .empty;
        for (lists[3].keys(), lists[3].values()) |lang, row| {
            if (row.flags[1] == 1 and (!translations.contains(lang) or std.mem.eql(u8, lang, redo)))
                try todo.append(a, .{ lang, prompt_names.get(lang) orelse return fail(w, "{s}: no prompt name", .{lang}) });
        }
        if (todo.items.len == 0) return 0;

        // Jev reads the title, the subtitle, then each paragraph's sentences joined by a space.
        var state: Io.Writer.Allocating = .init(a);
        try state.writer.print("{s}\n{s}", .{ it.title, it.subtitle });
        for (it.paragraphs) |p| for (p, 0..) |s, j| try state.writer.print("{s}{s}", .{ if (j > 0) " " else "\n", s });
        var session: wire.StoryId = .{};
        io.random(&session.bytes);
        const session_text = session.text();
        const headers = [_]std.http.Header{
            .{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{env.get("POSTILLA_OPENCODE_KEY").?}) },
            .{ .name = "x-opencode-session", .value = &session_text },
        };
        var scores: [6]f64 = undefined;
        const status = moderate(io, a, opencode, headers[0..1], state.written(), &scores) catch |err| return fail(w, "moderation: {t}", .{err});
        if (status != .ok) return fail(w, "moderation: {d}", .{@backingInt(status)});
        const rejected = !(scores[0] >= threshold);
        story.moderation = .{ .none = scores[0], .homophobic = scores[1], .racist = scores[2], .sexist = scores[3], .religious = scores[4], .other_hate = scores[5], .forced = rejected and force };

        // story.json is written after moderation, then after each finished language.
        const title = [2][]const u8{ it.title, it.subtitle };
        const chat = try std.fmt.allocPrint(a, "{s}/go/v1/chat/completions", .{opencode});
        for (0..todo.items.len + 1) |n| {
            if (n > 0) {
                const lang = todo.items[n - 1][0];
                const system = try std.fmt.allocPrint(a, system_message, .{ todo.items[n - 1][1], "A1A2B1B2C1C2"[2 * story.level - 2 ..][0..2] });
                var done: std.ArrayList([]const []const u8) = .empty;
                // The title paragraph (0), then each paragraph with the Italian one before it.
                for (0..it.paragraphs.len + 1) |p| {
                    const sentences: []const []const u8 = if (p == 0) &title else it.paragraphs[p - 1];
                    const previous: []const []const u8 = if (p < 2) &.{} else it.paragraphs[p - 2];
                    const body = try std.json.Stringify.valueAlloc(a, .{ .model = "deepseek-v4.1-flash", .temperature = 0.3, .messages = .{
                        .{ .role = "system", .content = system },
                        .{ .role = "user", .content = try std.json.Stringify.valueAlloc(a, .{ .title = it.title, .previous = previous, .sentences = sentences }, .{}) },
                    } }, .{});
                    // 3 tries: a reply that isn't a JSON array of the right length, or has an empty sentence, starts the next.
                    var reason: []const u8 = "";
                    try done.append(a, tries: for (0..3) |_| {
                        const res = outbound.request(io, a, .{}, .POST, chat, &headers, body, "") catch |err| return fail(w, "{s}: paragraph {d}: {t}", .{ lang, p, err });
                        if (res.status != .ok) return fail(w, "{s}: paragraph {d}: {d}", .{ lang, p, @backingInt(res.status) });
                        reason = "not a JSON array of strings";
                        const reply = std.json.parseFromSliceLeaky(struct { choices: [1]struct { message: struct { content: []const u8 } } }, a, res.body, .{ .ignore_unknown_fields = true }) catch continue;
                        const got = std.json.parseFromSliceLeaky([]const []const u8, a, reply.choices[0].message.content, .{}) catch continue;
                        reason = "wrong sentence count";
                        if (got.len != sentences.len) continue;
                        reason = "empty sentence";
                        for (got) |s| if (s.len == 0) continue :tries;
                        break got;
                    } else return fail(w, "{s}: paragraph {d}: {s}", .{ lang, p, reason }));
                }
                _ = story.translations.map.orderedRemove(lang);
                try story.translations.map.put(a, lang, .{ .title = done.items[0][0], .subtitle = done.items[0][1], .paragraphs = done.items[1..] });
            }
            const json_out = try std.json.Stringify.valueAlloc(a, story, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
            dir.writeFile(io, .{ .sub_path = "story.json.tmp", .data = json_out }) catch |err| return fail(w, "story.json: {t}", .{err});
            dir.rename("story.json.tmp", dir, "story.json", io) catch |err| return fail(w, "story.json: {t}", .{err});
            if (n == 0 and rejected and !force) {
                var top: usize = 1;
                for (2..6) |k| top = if (scores[k] > scores[top]) k else top;
                return fail(w, "moderation: rejected, none {d} below {d} (homophobic {d}, racist {d}, sexist {d}, religious {d}, other_hate {d}): {s}", .{ scores[0], threshold, scores[1], scores[2], scores[3], scores[4], scores[5], ([_][]const u8{ "", "homophobic", "racist", "sexist", "religious", "other_hate" })[top] });
            }
        }
        return 0;
    }
    if (narrate) {
        for (translations.keys()) |lang| if ((lists[3].get(lang) orelse ListRow{}).flags[0] == 1 and !voices.has(lang)) return fail(w, "{s}: no voice", .{lang});
        const url = try std.fmt.allocPrint(a, "{s}/v1/audio/stream/with-timestamps", .{speechify});
        const headers = [_]std.http.Header{.{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{env.get("POSTILLA_SPEECHIFY_KEY").?}) }};
        for (translations.keys(), translations.values()) |lang, *t| {
            if ((lists[3].get(lang) orelse ListRow{}).flags[0] != 1) continue;
            // The input, which is also what is hashed: sentences joined by a space, paragraphs
            // by a newline; and the code point each sentence starts at in it.
            var input: Io.Writer.Allocating = .init(a);
            var starts: std.ArrayList(usize) = .empty;
            for (t.paragraphs, 0..) |p, i| for (p, 0..) |s, j| {
                try input.writer.writeAll(if (j > 0) " " else if (i > 0) "\n" else "");
                try starts.append(a, try std.unicode.utf8CountCodepoints(input.written()));
                try input.writer.writeAll(s);
            };
            if (opts.stale_only and t.audio != null) {
                var sha: [32]u8 = undefined;
                Sha256.hash(input.written(), &sha, .{});
                const opus = try std.fmt.allocPrint(a, "{s}.opus", .{lang});
                const flac = try std.fmt.allocPrint(a, "{s}.flac", .{lang});
                const files = if (dir.access(io, opus, .{})) |_| if (dir.access(io, flac, .{})) |_| true else |_| false else |_| false;
                if (files and std.mem.eql(u8, t.audio.?.text_sha256, &std.fmt.bytesToHex(sha, .lower))) continue;
            }
            const voice = voices.get(lang).?;
            const body = try std.json.Stringify.valueAlloc(a, .{ .input = input.written(), .voice_id = voice[0], .model = "simba-3.5", .language = voice[1], .output_format = "pcm_48000", .options = .{ .loudness_normalization = true } }, .{});

            // 3 tries: a stream with speech.error, an event that isn't JSON or base64 audio,
            // a mark time outside u32 ms, an odd byte count or no speech.done starts the next.
            // A mark's sentence is the one its start falls in; the sentence runs from its first
            // mark to its last.
            var reason: []const u8 = "";
            const pcm: []align(2) u8, const times: [][2]u32 = tries: for (0..3) |_| {
                const res = outbound.request(io, a, .{}, .POST, url, &headers, body, "") catch |err| return fail(w, "{s}: narration: {t}", .{ lang, err });
                if (res.status != .ok) return fail(w, "{s}: narration: {d}", .{ lang, @backingInt(res.status) });
                var bytes: std.array_list.Aligned(u8, .of(i16)) = .empty;
                const got = try a.alloc([2]u32, starts.items.len);
                @memset(got, .{ std.math.maxInt(u32), 0 });
                var lines = std.mem.splitScalar(u8, res.body, '\n');
                while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, "data:")) continue;
                    reason = "an event isn't JSON";
                    const e = std.json.parseFromSliceLeaky(struct { type: []const u8 = "", audio: []const u8 = "", speech_marks: []const struct { start: usize, start_time: f64, end_time: f64 } = &.{}, @"error": struct { message: []const u8 = "" } = .{} }, a, line[5..], .{ .ignore_unknown_fields = true }) catch continue :tries;
                    reason = "audio isn't base64";
                    const decoder = std.base64.standard.Decoder;
                    decoder.decode(try bytes.addManyAsSlice(a, decoder.calcSizeForSlice(e.audio) catch continue :tries), e.audio) catch continue :tries;
                    for (e.speech_marks) |m| {
                        var k = got.len - 1;
                        while (starts.items[k] > m.start) k -= 1;
                        reason = "a mark's time is out of range";
                        if (!(m.start_time >= 0 and m.end_time >= 0 and m.start_time < 0x1p32 and m.end_time < 0x1p32)) continue :tries;
                        got[k] = .{ @min(got[k][0], @as(u32, @intFromFloat(m.start_time))), @max(got[k][1], @as(u32, @intFromFloat(m.end_time))) };
                    }
                    reason = e.@"error".message;
                    if (std.mem.eql(u8, e.type, "speech.error")) continue :tries;
                    reason = "odd audio byte count";
                    const done = std.mem.eql(u8, e.type, "speech.done");
                    if (done and bytes.items.len % 2 == 0) break :tries .{ bytes.items, got };
                    if (done) continue :tries;
                } else reason = "no speech.done";
            } else return fail(w, "{s}: narration: {s}", .{ lang, reason });

            // A sentence without marks gets [e, e] at the previous one's end; no end passes the audio.
            const encoded = try @import("audio").encode(a, std.mem.bytesAsSlice(i16, pcm), 48000);
            var end: u32 = 0;
            for (times) |*time| {
                if (time[0] == std.math.maxInt(u32)) time.* = .{ end, end };
                time[1] = @min(time[1], encoded.audio_ms);
                end = time[1];
            }
            const shaped = try a.alloc([]const [2]u32, t.paragraphs.len);
            var at: usize = 0;
            for (t.paragraphs, shaped) |p, *s| {
                s.* = times[at..][0..p.len];
                at += p.len;
            }
            var sha: [32]u8 = undefined;
            Sha256.hash(input.written(), &sha, .{});
            t.audio = .{ .audio_ms = encoded.audio_ms, .text_sha256 = try a.dupe(u8, &std.fmt.bytesToHex(sha, .lower)), .times = shaped };

            // The audio files, then story.json, each as a temp file renamed into place.
            const json_out = try std.json.Stringify.valueAlloc(a, story, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
            for ([_][]const u8{ try std.fmt.allocPrint(a, "{s}.opus", .{lang}), try std.fmt.allocPrint(a, "{s}.flac", .{lang}), "story.json" }, [_][]const u8{ encoded.opus, encoded.flac, json_out }) |name, data| {
                const tmp = try std.fmt.allocPrint(a, "{s}.tmp", .{name});
                dir.writeFile(io, .{ .sub_path = tmp, .data = data }) catch |err| return fail(w, "{s}/{s}: {t}", .{ folder, name, err });
                dir.rename(tmp, dir, name, io) catch |err| return fail(w, "{s}/{s}: {t}", .{ folder, name, err });
            }
        }
        return 0;
    }
    // The story's genre, tags and author: on the server, or in the catalogue, which wins.
    const catalogue = try readCatalogue(io, a, dir, "../lists.json", try std.fmt.allocPrint(a, "{s}/../lists.json", .{folder}), true, w);
    var puts: std.ArrayList(Put) = .empty;
    if (!try plan(a, &lists, &catalogue, 0, story.genre, &puts)) return fail(w, "genre: '{s}' not listed by the server or lists.json", .{story.genre});
    for (story.tags) |tag| if (!try plan(a, &lists, &catalogue, 1, tag, &puts)) return fail(w, "tags: '{s}' not listed by the server or lists.json", .{tag});
    if (story.author.len > 0 and !try plan(a, &lists, &catalogue, 2, story.author, &puts)) return fail(w, "author: '{s}' not listed by the server or lists.json", .{story.author});
    for (lists[3].keys(), lists[3].values()) |lang, row| {
        if (row.flags[1] == 1 and !translations.contains(lang)) return fail(w, "{s}: missing, run translate", .{lang});
    }

    const prepared = prepare(io, a, dir, folder, &story, id, &lists[3], &why) catch |err| return if (err == error.Invalid) fail(w, "{s}", .{why}) else err;
    const inputs = prepared.inputs;
    const audio = prepared.audio;

    const dict = dictPath(io, a, cwd, client, dict_dir) catch |err| return fail(w, "dict: {t}", .{err});
    var uploads: std.ArrayList([2][]const u8) = .empty;
    var body: wire.Writer = .{ .buf = try a.alloc(u8, 22 + 40 * inputs.len) };
    body.header("STRY");
    body.bytes(&id.bytes);
    body.int(u8, @intCast(inputs.len));
    var shas: std.ArrayList([32]u8) = .empty;
    for (inputs) |*in| {
        const built = tilla.build(a, in.*, dict) catch |err| return fail(w, "{s}.tilla: {t} (dict.db {s})", .{ in.lang.text(), err, dict });
        try uploads.append(a, .{ try std.fmt.allocPrint(a, "stories/{s}/{s}/{s}.tilla.gz", .{ &id.text(), in.lang.text(), &std.fmt.bytesToHex(built.sha256, .lower) }), built.gz });
        try shas.append(a, built.sha256);
        body.bytes(&in.lang.bytes);
        body.bytes(&built.sha256);
    }
    if (opts.staging_url.len > 0) {
        // promote: staging has every translation published, as built here.
        const staging = getFeed(io, a, opts.staging_url, translations.keys(), &why) catch |err|
            return if (err == error.Failed) fail(w, "staging: GET /stories: {s}", .{why}) else err;
        for (inputs, shas.items) |*in, sha| {
            const got = staging.get(feedKey(id, in.lang)) orelse Published{};
            if (got.change != 1) return fail(w, "{s}: not on staging, run publish --staging", .{in.lang.text()});
            if (!std.mem.eql(u8, &got.sha256, &sha)) return fail(w, "{s}: differs from staging, run publish --staging", .{in.lang.text()});
        }
    }
    try uploads.appendSlice(a, audio);
    try putAll(io, a, server_url, env.get("POSTILLA_AUTHOR_TOKEN").?, puts.items, w);
    for (uploads.items) |u| {
        const res = client.put(io, a, u[0], u[1]) catch |err| return fail(w, "upload {s}: {t}", .{ u[0], err });
        if (res.status != .ok) return fail(w, "upload {s}: {d}", .{ u[0], @backingInt(res.status) });
        try w.print("uploaded {s}\n", .{u[0]});
    }

    const auth = try std.fmt.allocPrint(a, "Bearer {s}", .{env.get("POSTILLA_AUTHOR_TOKEN").?});
    const res = try outbound.request(io, a, .{}, .POST, try std.fmt.allocPrint(a, "{s}/stories", .{server_url}), &.{.{ .name = "authorization", .value = auth }}, body.written(), "");
    if (res.status != .ok) return fail(w, "POST /stories: {d} {s}", .{ @backingInt(res.status), std.mem.trimEnd(u8, res.body, "\n") });
    try w.print("published {s}\n", .{&id.text()});
    return 0;
}

/// `story.json` (specification.md, Story folder).
const Story = struct {
    id: []const u8,
    level: u8,
    genre: []const u8,
    tags: []const []const u8,
    work: []const u8,
    part: u16,
    author: []const u8,
    adapted: u8,
    license: []const u8,
    moderation: ?struct { none: f64, homophobic: f64, racist: f64, sexist: f64, religious: f64, other_hate: f64, forced: bool } = null,
    translations: std.json.ArrayHashMap(struct {
        title: []const u8,
        subtitle: []const u8,
        paragraphs: []const []const []const u8,
        audio: ?struct { audio_ms: u32, text_sha256: []const u8, times: []const []const [2]u32 } = null,
    }),
};

/// Sets `why` to the line naming what is wrong; the caller prints it or shows it.
fn invalid(a: Allocator, why: *[]const u8, comptime format: []const u8, args: anytype) error{ Invalid, OutOfMemory } {
    why.* = try std.fmt.allocPrint(a, format, args);
    return error.Invalid;
}

/// Reads `story.json` in `dir` and checks its rules (specification.md, Story folder), stopping
/// on the first it breaks with `why` naming it.
fn loadStory(io: Io, a: Allocator, dir: Io.Dir, folder: []const u8, why: *[]const u8) !Story {
    const json = dir.readFileAlloc(io, "story.json", a, .limited(1 << 24)) catch |err| return invalid(a, why, "{s}/story.json: {t}", .{ folder, err });
    const story = std.json.parseFromSliceLeaky(Story, a, json, .{}) catch |err| return invalid(a, why, "story.json: {t}", .{err});

    const translations = story.translations.map;

    var ascii = true;
    for (story.license) |ch| ascii = ascii and ch < 0x80;
    const broken: []const u8 = if (story.genre.len == 0) "genre: empty" else if (story.license.len == 0) "license: empty" else if (!ascii) "license: not ASCII" else if (story.level < 1 or story.level > 6) "level: not 1 to 6" else if (story.adapted > 1) "adapted: not 0 or 1" else if ((story.work.len == 0) != (story.part == 0)) "work: empty but part isn't 0, or the reverse" else if (story.adapted == 1 and story.author.len == 0) "adapted: 1 without an author" else "";
    if (broken.len > 0) return invalid(a, why, "story.json: {s}", .{broken});
    for (story.tags, 0..) |tag, i| {
        if (tag.len == 0) return invalid(a, why, "story.json: tags: empty", .{});
        for (story.tags[0..i]) |prev| if (std.mem.eql(u8, prev, tag)) return invalid(a, why, "story.json: tags: '{s}' repeated", .{tag});
    }
    const it = translations.get("it") orelse return invalid(a, why, "story.json: translations: no 'it'", .{});
    if (it.paragraphs.len == 0) return invalid(a, why, "story.json: it: no paragraphs", .{});
    for (translations.keys(), translations.values()) |lang, t| {
        if (t.title.len == 0 or t.subtitle.len == 0) return invalid(a, why, "story.json: {s}: empty title or subtitle", .{lang});
        if (t.paragraphs.len != it.paragraphs.len) return invalid(a, why, "story.json: {s}: paragraph count differs from it", .{lang});
        for (t.paragraphs, it.paragraphs) |p, it_p| {
            if (p.len == 0 or p.len != it_p.len) return invalid(a, why, "story.json: {s}: sentence count differs from it", .{lang});
            for (p) |s| if (s.len == 0) return invalid(a, why, "story.json: {s}: empty sentence", .{lang});
        }
    }
    var chars: usize = 0;
    for (it.paragraphs) |p| for (p) |s| {
        chars += try std.unicode.utf8CountCodepoints(s);
    };
    if (chars > 20_000) return invalid(a, why, "story.json: it: {d} characters, above 20 000", .{chars});
    return story;
}

/// What publish builds and uploads: every translation's `tilla.Input`, and each language with
/// `target` 1 in `languages` its `.opus` and `.flac` as (R2 key, bytes). A narration that isn't of
/// the current text, or a missing audio file, stops it with `why` naming what to run.
fn prepare(io: Io, a: Allocator, dir: Io.Dir, folder: []const u8, story: *const Story, id: wire.StoryId, languages: *const std.StringArrayHashMapUnmanaged(ListRow), why: *[]const u8) !struct { inputs: []tilla.Input, audio: []const [2][]const u8 } {
    var inputs: std.ArrayList(tilla.Input) = .empty;
    var audio: std.ArrayList([2][]const u8) = .empty;
    for (story.translations.map.keys(), story.translations.map.values()) |lang, t| {
        const flags = (languages.get(lang) orelse return invalid(a, why, "translations: '{s}' not in language", .{lang})).flags;
        var in: tilla.Input = .{
            .id = id,
            .lang = try .fromText(lang),
            .original = try .fromText("it"),
            .title = t.title,
            .subtitle = t.subtitle,
            .level = story.level,
            .genre = story.genre,
            .tags = story.tags,
            .work = story.work,
            .part = story.part,
            .author = story.author,
            .adapted = story.adapted == 1,
            .license = story.license,
            .paragraphs = t.paragraphs,
        };
        if (flags[0] == 1) {
            // What narrate hashes: sentences joined by a space, paragraphs by a newline.
            var text: Sha256 = .init(.{});
            for (t.paragraphs, 0..) |p, i| for (p, 0..) |s, j| {
                text.update(if (j > 0) " " else if (i > 0) "\n" else "");
                text.update(s);
            };
            if (t.audio == null or !std.mem.eql(u8, t.audio.?.text_sha256, &std.fmt.bytesToHex(text.finalResult(), .lower)))
                return invalid(a, why, "{s}: no narration of the current text, run narrate", .{lang});
            var sha: [2][32]u8 = undefined;
            for (&sha, [_][]const u8{ "opus", "flac" }) |*h, ext| {
                const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ lang, ext });
                const file = dir.readFileAlloc(io, name, a, .unlimited) catch |err| return invalid(a, why, "{s}/{s}: {t}, run narrate", .{ folder, name, err });
                Sha256.hash(file, h, .{});
                try audio.append(a, .{ try std.fmt.allocPrint(a, "stories/{s}/{s}/{s}.{s}", .{ &id.text(), lang, &std.fmt.bytesToHex(h.*, .lower), ext }), file });
            }
            var times: std.ArrayList(std.meta.Child(@FieldType(@FieldType(tilla.Input, "narration"), "times"))) = .empty;
            for (t.audio.?.times) |p| for (p) |time| try times.append(a, .{ .start_ms = time[0], .end_ms = time[1] });
            in.narration = .{ .audio_ms = t.audio.?.audio_ms, .opus_sha256 = sha[0], .opus_size = @intCast(audio.items[audio.items.len - 2][1].len), .times = times.items };
        }
        try inputs.append(a, in);
    }
    return .{ .inputs = inputs.items, .audio = audio.items };
}

/// The current `dict.db` build in `dir`, downloaded from R2 unless it is there
/// (specification.md, Vocabulary coverage).
fn dictPath(io: Io, a: Allocator, cwd: Io.Dir, client: r2.Client, dir: []const u8) ![:0]const u8 {
    cwd.createDirPath(io, dir) catch |err| if (err != error.NotDir) return err;
    return a.dupeSentinel(u8, try client.dict(io, a, dir), 0);
}
