//! Starts the real server on a free port with a temp SQLite file, and talks HTTP to it
//! over a plain TCP socket, so a test can send any bytes it wants.

const std = @import("std");
const Io = std.Io;
const server = @import("server");
const cli = @import("cli");

const io = std.testing.io;

pub const Harness = struct {
    tmp: std.testing.TmpDir,
    db_path: [:0]u8,
    config: server.Config,
    listener: Io.net.Server,
    task: Io.Future(Io.Cancelable!void),
    port: u16,

    /// In place, since the running server keeps pointers into `h`.
    pub fn start(h: *Harness) !void {
        h.tmp = std.testing.tmpDir(.{});
        errdefer h.tmp.cleanup();
        h.db_path = try std.fmt.allocPrintSentinel(
            std.testing.allocator,
            ".zig-cache/tmp/{s}/postilla.db",
            .{h.tmp.sub_path},
            0,
        );
        errdefer std.testing.allocator.free(h.db_path);
        h.config = .{ .port = 0, .db_path = h.db_path, .author_token = token };
        h.listener = try server.listen(io, &h.config);
        errdefer h.listener.deinit(io);
        h.port = h.listener.socket.address.getPort();
        h.task = try io.concurrent(server.serve, .{ io, &h.listener, &h.config });
    }

    pub fn stop(h: *Harness) void {
        h.task.cancel(io) catch {};
        h.listener.deinit(io);
        std.testing.allocator.free(h.db_path);
        h.tmp.cleanup();
    }

    /// Sends one request with `Connection: close` and reads the whole response into
    /// `buf`. `head` is the request line and headers without the final blank line, so a
    /// test can send anything, malformed requests included.
    pub fn send(h: *const Harness, head: []const u8, body: []const u8, buf: []u8) !Response {
        return sendTo(h.port, head, body, buf);
    }

    /// Runs `text` on the harness's database with its own connection, the way an
    /// operator edits `postilla.db` by hand.
    pub fn sql(h: *const Harness, text: [:0]const u8) !void {
        var d = try server.db.open(h.db_path);
        defer d.close();
        try d.exec(text);
    }
};

pub const token = "test-token";

/// `Harness.send` to any port on 127.0.0.1.
pub fn sendTo(port: u16, head: []const u8, body: []const u8, buf: []u8) !Response {
    const address = try Io.net.IpAddress.parse("127.0.0.1", port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var out_buf: [4096]u8 = undefined;
    var out = stream.writer(io, &out_buf);
    try out.interface.print("{s}\r\nhost: test\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n", .{ head, body.len });
    try out.interface.writeAll(body);
    try out.interface.flush();
    var in_buf: [4096]u8 = undefined;
    var in = stream.reader(io, &in_buf);
    const n = try in.interface.readSliceShort(buf);
    return Response.parse(buf[0..n]);
}

pub const Response = struct {
    status: u16,
    head: []const u8,
    body: []const u8,

    pub fn parse(raw: []const u8) !Response {
        const split = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse return error.NoHead;
        const head = raw[0..split];
        if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.1 ")) return error.BadStatusLine;
        return .{
            .status = try std.fmt.parseInt(u16, head[9..12], 10),
            .head = head,
            .body = raw[split + 4 ..],
        };
    }

    /// The value of header `name` (case-insensitive), or "" when it's missing.
    pub fn header(r: Response, name: []const u8) []const u8 {
        var lines = std.mem.splitSequence(u8, r.head, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
        }
        return "";
    }
};

/// The lowercase hex sha256 of `data`.
pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// `data` gzipped.
pub fn gzip(a: std.mem.Allocator, data: []const u8) ![]u8 {
    var gz: std.Io.Writer.Allocating = try .initCapacity(a, 64);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var z: std.compress.flate.Compress = try .init(&gz.writer, &window, .gzip, .default);
    try z.writer.writeAll(data);
    try z.finish();
    return gz.written();
}

/// Golden files (test/golden/): `data` must equal `test/golden/<name>` byte for byte. On a
/// mismatch, or with no reference yet, `data` goes to `test/golden/<name>.candidate` and the test
/// fails; the reference is never overwritten. Review the candidate (the formats' `.ksy` check
/// reads every reference, `zig build test-formats`), then rename it over the reference.
pub fn expectGolden(name: []const u8, data: []const u8) !void {
    const dir = try Io.Dir.cwd().createDirPathOpen(io, "test/golden", .{});
    defer dir.close(io);
    var path_buf: [256]u8 = undefined;
    const candidate = try std.fmt.bufPrint(&path_buf, "{s}.candidate", .{name});
    var ref_buf: [64 * 1024]u8 = undefined;
    const ref = dir.readFile(io, name, &ref_buf) catch |err| switch (err) {
        error.FileNotFound => {
            try dir.writeFile(io, .{ .sub_path = candidate, .data = data });
            std.debug.print("golden: test/golden/{s} is missing; wrote test/golden/{s}\n", .{ name, candidate });
            return error.GoldenMissing;
        },
        else => return err,
    };
    if (std.mem.eql(u8, ref, data)) {
        dir.deleteFile(io, candidate) catch {};
        return;
    }
    try dir.writeFile(io, .{ .sub_path = candidate, .data = data });
    const at = std.mem.indexOfDiff(u8, ref, data) orelse @min(ref.len, data.len);
    std.debug.print("golden: test/golden/{s} differs at byte {d} ({d} bytes, now {d}); wrote test/golden/{s}\n", .{ name, at, ref.len, data.len, candidate });
    return error.GoldenMismatch;
}

/// Seeded fault injection for the fakes of outside services (OpenCode, Speechify, R2): which
/// fault request number `n` gets under `seed`, the same every time for the same pair. Null
/// `seed` means no faults. Each fake applies the ones its protocol allows.
pub const Chaos = enum {
    none,
    /// A 503 with `Retry-After: 0`: the CLI retries at once.
    unavailable,
    /// The request is acted on (a PUT stored) but answered as a 503: it arrives twice.
    stored_unavailable,
    /// Answered 20 ms late.
    slow,
    /// The connection closes before any answer: the CLI waits its first 5 s.
    drop,
    /// An upload's connection closes halfway through its body.
    cut,
    /// The answer's body ends halfway, short of its `content-length`.
    short_body,

    /// How often each fault comes, out of their sum: the instant ones often, the ones that
    /// cost the CLI's first 5 s wait rarely, so a seed's run takes seconds.
    const weights = [_]struct { Chaos, u32 }{
        .{ .none, 70 }, .{ .unavailable, 10 }, .{ .stored_unavailable, 6 }, .{ .slow, 8 },
        .{ .drop, 3 },  .{ .cut, 2 },          .{ .short_body, 1 },
    };

    pub fn pick(seed: ?u64, n: u64) Chaos {
        const s = seed orelse return .none;
        var prng: std.Random.DefaultPrng = .init(s ^ (n *% 0x9e3779b97f4a7c15));
        var total: u32 = 0;
        for (weights) |w| total += w[1];
        var at = prng.random().uintLessThan(u32, total);
        for (weights) |w| {
            if (at < w[1]) return w[0];
            at -= w[1];
        }
        unreachable;
    }
};

/// A connection's next request read whole: its method, target, `authorization` and body,
/// copied into `buf` so they outlive the reader's buffer.
const Received = struct { method: std.http.Method, target: []const u8, authorization: []const u8, body: []const u8, keep_alive: bool };

fn receive(request: *std.http.Server.Request, a: std.mem.Allocator) !Received {
    var got: Received = .{ .method = request.head.method, .target = try a.dupe(u8, request.head.target), .authorization = "", .body = "", .keep_alive = request.head.keep_alive };
    var headers = request.iterateHeaders();
    while (headers.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "authorization")) got.authorization = try a.dupe(u8, h.value);
    }
    const body = try a.alloc(u8, request.head.content_length orelse 0);
    if (body.len > 0) try (try request.readerExpectContinue(&.{})).readSliceAll(body);
    got.body = body;
    return got;
}

/// Answers `request` as the fault says: a 503 with `Retry-After: 0` for `unavailable` and
/// `stored_unavailable`, a body cut short of its `content-length` for `short_body`, else
/// `status` and `body` with `content_type`.
fn answer(request: *std.http.Server.Request, out: *Io.Writer, fault: Chaos, status: std.http.Status, body: []const u8, content_type: []const u8) !void {
    if (fault == .unavailable or fault == .stored_unavailable) {
        return request.respond("", .{ .status = .service_unavailable, .keep_alive = false, .extra_headers = &.{.{ .name = "retry-after", .value = "0" }} });
    }
    if (fault == .short_body and status == .ok and body.len > 1) {
        try out.print("HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: {d}\r\n\r\n", .{body.len});
        try out.writeAll(body[0 .. body.len / 2]);
        return out.flush();
    }
    const typed = [_]std.http.Header{.{ .name = "content-type", .value = content_type }};
    try request.respond(body, .{ .status = status, .keep_alive = false, .extra_headers = typed[0..@intFromBool(content_type.len > 0)] });
}

/// A proxy in front of a test server, as the CLI's `POSTILLA_SERVER_URL`. It forwards each
/// request and its answer; with a `chaos` seed each request draws a fault (`Chaos`) the way
/// the outside-service fakes do (a `drop` or `cut` never reaches the server; a
/// `stored_unavailable` does, then answers 503). `down` answers every request 503 with
/// `Retry-After: 0`: a server the CLI gives up on after its four tries.
pub const Proxy = struct {
    listener: Io.net.Server,
    task: Io.Future(Io.Cancelable!void),
    target: u16,
    url_buf: [32]u8,
    url: []const u8,
    mutex: Io.Mutex = .init,
    chaos: ?u64 = null,
    down: bool = false,
    /// Requests seen, and the faults drawn.
    count: u64 = 0,
    faults: usize = 0,

    /// In place, since the running proxy keeps a pointer to `p`.
    pub fn start(p: *Proxy, target: u16) !void {
        p.* = .{ .listener = undefined, .task = undefined, .target = target, .url_buf = undefined, .url = "" };
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        p.listener = try address.listen(io, .{ .reuse_address = true });
        errdefer p.listener.deinit(io);
        p.url = try std.fmt.bufPrint(&p.url_buf, "http://127.0.0.1:{d}", .{p.listener.socket.address.getPort()});
        p.task = try io.concurrent(serveProxy, .{p});
    }

    pub fn stop(p: *Proxy) void {
        p.task.cancel(io) catch {};
        p.listener.deinit(io);
    }

    /// Sets the faults from here on.
    pub fn set(p: *Proxy, chaos: ?u64, down: bool) void {
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.chaos = chaos;
        p.down = down;
    }

    /// The next request's fault, and whether the proxy is down.
    fn next(p: *Proxy) struct { Chaos, bool } {
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.count += 1;
        const fault: Chaos = .pick(p.chaos, p.count);
        p.faults += @intFromBool(fault != .none);
        return .{ fault, p.down };
    }

    fn serveProxy(p: *Proxy) Io.Cancelable!void {
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = p.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            group.concurrent(io, connection, .{ p, stream }) catch stream.close(io);
        }
    }

    fn connection(p: *Proxy, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(io);
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena.deinit();
        var in_buf: [16384]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var in = stream.reader(io, &in_buf);
        var out = stream.writer(io, &out_buf);
        var http: std.http.Server = .init(&in.interface, &out.interface);
        var request = http.receiveHead() catch return;
        const fault, const down = p.next();
        if (fault == .drop or fault == .cut) return;
        const got = receive(&request, arena.allocator()) catch return;
        if (fault == .slow) io.sleep(.fromMilliseconds(20), .awake) catch return;
        if (down or fault == .unavailable) return answer(&request, &out.interface, .unavailable, .ok, "", "") catch {};
        const head = (if (got.authorization.len > 0)
            std.fmt.allocPrint(arena.allocator(), "{t} {s} HTTP/1.1\r\nauthorization: {s}", .{ got.method, got.target, got.authorization })
        else
            std.fmt.allocPrint(arena.allocator(), "{t} {s} HTTP/1.1", .{ got.method, got.target })) catch return;
        const buf = arena.allocator().alloc(u8, 1 << 20) catch return;
        const r = sendTo(p.target, head, got.body, buf) catch return;
        answer(&request, &out.interface, fault, @fromBackingInt(@intCast(r.status)), r.body, r.header("content-type")) catch {};
    }
};

/// A fake of every outside service at one base URL. R2, path-style (`/<bucket>/<key>`): a PUT
/// stores the object, a GET returns it or 404, with no signature check (`cli_publish.zig`
/// checks SigV4). OpenCode: Jev passes every text (P(none) 0.98), DeepSeek answers each
/// sentence as `pt: <sentence>`. Speechify streams 100 ms of tone per word with a speech
/// mark for each. With a `chaos` seed each request draws a fault (`Chaos`), as `Proxy` does.
pub const Fake = struct {
    listener: Io.net.Server,
    task: Io.Future(Io.Cancelable!void),
    url_buf: [32]u8,
    url: []const u8,
    arena: std.heap.ArenaAllocator,
    mutex: Io.Mutex = .init,
    chaos: ?u64 = null,
    count: u64 = 0,
    faults: usize = 0,
    objects: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    /// Every request read whole: its method and target.
    seen: std.ArrayList(struct { method: std.http.Method, target: []const u8 }) = .empty,

    /// In place, since the running fake keeps a pointer to `f`.
    pub fn start(f: *Fake) !void {
        f.* = .{ .listener = undefined, .task = undefined, .url_buf = undefined, .url = "", .arena = .init(std.testing.allocator) };
        errdefer f.arena.deinit();
        const address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        f.listener = try address.listen(io, .{ .reuse_address = true });
        errdefer f.listener.deinit(io);
        f.url = try std.fmt.bufPrint(&f.url_buf, "http://127.0.0.1:{d}", .{f.listener.socket.address.getPort()});
        f.task = try io.concurrent(serveFake, .{f});
    }

    pub fn stop(f: *Fake) void {
        f.task.cancel(io) catch {};
        f.listener.deinit(io);
        f.arena.deinit();
    }

    pub fn setChaos(f: *Fake, chaos: ?u64) void {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        f.chaos = chaos;
    }

    /// Stores `body` at `target` (`/<bucket>/<key>`), as if it had been uploaded.
    pub fn object(f: *Fake, target: []const u8, body: []const u8) !void {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        const a = f.arena.allocator();
        try f.objects.put(a, try a.dupe(u8, target), try a.dupe(u8, body));
    }

    /// How many objects' targets start with `head`.
    pub fn stored(f: *Fake, head: []const u8) usize {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        var n: usize = 0;
        for (f.objects.keys()) |k| n += @intFromBool(std.mem.startsWith(u8, k, head));
        return n;
    }

    /// The `method` requests read whole so far whose target contains `part`.
    pub fn requests(f: *Fake, method: std.http.Method, part: []const u8) usize {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        var n: usize = 0;
        for (f.seen.items) |s| n += @intFromBool(s.method == method and std.mem.find(u8, s.target, part) != null);
        return n;
    }

    fn serveFake(f: *Fake) Io.Cancelable!void {
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = f.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            group.concurrent(io, connection, .{ f, stream }) catch stream.close(io);
        }
    }

    fn connection(f: *Fake, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(io);
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena.deinit();
        var in_buf: [16384]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var in = stream.reader(io, &in_buf);
        var out = stream.writer(io, &out_buf);
        var http: std.http.Server = .init(&in.interface, &out.interface);
        var request = http.receiveHead() catch return;
        const fault = f.next();
        if (fault == .drop) return;
        if (fault == .cut and request.head.method == .PUT) {
            const body = request.readerExpectContinue(&.{}) catch return;
            body.discardAll((request.head.content_length orelse 0) / 2) catch {};
            return;
        }
        const got = receive(&request, arena.allocator()) catch return;
        if (fault == .slow) io.sleep(.fromMilliseconds(20), .awake) catch return;
        const status: std.http.Status, const body = f.handle(got, fault) catch return;
        answer(&request, &out.interface, fault, status, body, "") catch {};
    }

    fn next(f: *Fake) Chaos {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        f.count += 1;
        const fault: Chaos = .pick(f.chaos, f.count);
        f.faults += @intFromBool(fault != .none);
        return fault;
    }

    /// Records the request and acts on it, unless the fault is `unavailable`.
    fn handle(f: *Fake, got: Received, fault: Chaos) !struct { std.http.Status, []const u8 } {
        f.mutex.lockUncancelable(io);
        defer f.mutex.unlock(io);
        const a = f.arena.allocator();
        try f.seen.append(a, .{ .method = got.method, .target = try a.dupe(u8, got.target) });
        if (fault == .unavailable) return .{ .service_unavailable, "" };
        if (got.method == .POST) return .{ .ok, try outside(a, got) };
        switch (got.method) {
            .PUT => {
                try f.objects.put(a, try a.dupe(u8, got.target), try a.dupe(u8, got.body));
                return .{ .ok, "" };
            },
            .GET => return if (f.objects.get(got.target)) |b| .{ .ok, b } else .{ .not_found, "" },
            else => return .{ .method_not_allowed, "" },
        }
    }
};

/// The answer of OpenCode or Speechify to `got`, by its path.
fn outside(a: std.mem.Allocator, got: Received) ![]const u8 {
    if (std.mem.endsWith(u8, got.target, "/systemone/v1/systemone"))
        return "{\"answers\":{\"hate\":{\"probabilities\":{\"none\":0.98,\"homophobic\":0.004,\"racist\":0.004,\"sexist\":0.004,\"religious\":0.004,\"other_hate\":0.004}}}}";
    if (std.mem.endsWith(u8, got.target, "/go/v1/chat/completions")) {
        const chat = try std.json.parseFromSliceLeaky(struct { messages: []const struct { content: []const u8 } }, a, got.body, .{ .ignore_unknown_fields = true });
        const user = try std.json.parseFromSliceLeaky(struct { sentences: []const []const u8 }, a, chat.messages[1].content, .{ .ignore_unknown_fields = true });
        const out = try a.alloc([]const u8, user.sentences.len);
        for (out, user.sentences) |*o, sentence| o.* = try std.fmt.allocPrint(a, "pt: {s}", .{sentence});
        const content = try std.json.Stringify.valueAlloc(a, out, .{});
        return std.json.Stringify.valueAlloc(a, .{ .choices = .{.{ .message = .{ .role = "assistant", .content = content } }} }, .{});
    }
    if (std.mem.endsWith(u8, got.target, "/v1/audio/stream/with-timestamps")) {
        const input = (try std.json.parseFromSliceLeaky(struct { input: []const u8 }, a, got.body, .{ .ignore_unknown_fields = true })).input;
        // Each word: its code-point offsets in the input, and 100 ms (4800 samples at 48 kHz).
        var marks: Io.Writer.Allocating = .init(a);
        var samples: std.ArrayList(i16) = .empty;
        var cp: usize = 0;
        var start: ?usize = null;
        var k: u32 = 0;
        for (input, 0..) |b, i| {
            const space = b == ' ' or b == '\n';
            if (!space and start == null) start = cp;
            if (start != null and (space or i == input.len - 1)) {
                const end = if (space) cp else cp + 1;
                try marks.writer.print("{s}{{\"type\":\"word\",\"start\":{d},\"end\":{d},\"start_time\":{d},\"end_time\":{d},\"value\":\"w\"}}", .{ if (k == 0) "" else ",", start.?, end, k * 100, k * 100 + 90 });
                for (0..4800) |n| try samples.append(a, @intCast(@as(i32, @intCast(n % 96)) * 200 - 9600));
                start = null;
                k += 1;
            }
            if (b & 0xc0 != 0x80) cp += 1;
        }
        const pcm = std.mem.sliceAsBytes(samples.items);
        const audio = try a.alloc(u8, std.base64.standard.Encoder.calcSize(pcm.len));
        _ = std.base64.standard.Encoder.encode(audio, pcm);
        return std.fmt.allocPrint(a, "event: speech.chunk\ndata: {{\"type\":\"speech.chunk\",\"audio\":\"{s}\",\"speech_marks\":[{s}]}}\n\nevent: speech.done\ndata: {{\"type\":\"speech.done\"}}\n\n", .{ audio, marks.written() });
    }
    return error.UnknownPath;
}

/// CONTRACT.md's `dict.db` schema with a few words, as the content build ships it.
const dict_sql =
    \\CREATE TABLE meta  (key TEXT PRIMARY KEY, value TEXT NOT NULL);
    \\CREATE TABLE entry (id INTEGER PRIMARY KEY, word TEXT NOT NULL, word_norm TEXT NOT NULL,
    \\                    pos TEXT NOT NULL, band INTEGER NOT NULL, data TEXT NOT NULL);
    \\CREATE TABLE form  (form TEXT NOT NULL, form_norm TEXT NOT NULL, entry_id INTEGER NOT NULL);
    \\CREATE INDEX form_form ON form(form);
    \\CREATE INDEX form_form_norm ON form(form_norm);
    \\INSERT INTO entry (id, word, word_norm, pos, band, data) VALUES
    \\  (1, 'casa', 'casa', 'sostantivo', 1, '{}'), (2, 'gatto', 'gatto', 'sostantivo', 2, '{}');
    \\INSERT INTO form (form, form_norm, entry_id) VALUES ('casa', 'casa', 1), ('gatto', 'gatto', 2);
    \\PRAGMA journal_mode = DELETE;
;

/// `Desk.story`'s Italian as narrated (sentences joined by a space, paragraphs by a newline),
/// its audio and its JSON.
pub const story_text = "Il gatto entra in casa. Apre la porta.\nFuori tira aria di festa.";
pub const story_opus = "OggS\x00\x02 the narration for the app \xff\x00";
pub const story_flac = "fLaC\x00\x00\x00\x22 the narration master \xff\x00";
pub const story_pt =
    \\"pt-BR": {"title": "O gato e a porta", "subtitle": "Uma história de casa", "paragraphs": [["O gato entra em casa.", "Abre a porta."], ["Lá fora há ar de festa."]]}
;
pub const story_audio =
    \\"audio": {"audio_ms": 5000, "text_sha256": "TEXT_SHA256", "times": [[[0, 1500], [1600, 2900]], [[3000, 4800]]]}
;
const story_template =
    \\{
    \\  "id": "STORY_ID",
    \\  "level": 2,
    \\  "genre": "classici",
    \\  "tags": ["casa"],
    \\  "work": "",
    \\  "part": 0,
    \\  "author": "collodi",
    \\  "adapted": 1,
    \\  "license": "public-domain",
    \\  "moderation": {"none": 0.98, "homophobic": 0.0, "racist": 0.01, "sexist": 0.0, "religious": 0.0, "other_hate": 0.01, "forced": false},
    \\  "translations": {
    \\    "it": {"title": "Il gatto e la porta", "subtitle": "Una storia di casa", "paragraphs": [["Il gatto entra in casa.", "Apre la porta."], ["Fuori tira aria di festa."]],
++ " " ++ story_audio ++ "},\n    " ++ story_pt ++ "\n  }\n}\n";

/// What a CLI run gave: its exit code and everything it printed, stdout and stderr together.
pub const Run = struct { code: u8, out: []const u8 };

/// Where the CLI's commands run against both servers: production and staging (each a
/// `Harness` behind a `Proxy`), one `Fake` holding both story buckets (`postilla` and
/// `postilla-staging`, each with a fixture `dict.db` build), and a temp directory as the
/// current directory, with `cli.env` pointing at production and `cli.staging.env` at
/// staging, each with its own dict cache. The stories go in `stories/`.
pub const Desk = struct {
    /// 0 production, 1 staging.
    servers: [2]Harness,
    proxies: [2]Proxy,
    fake: Fake,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp directory's absolute path.
    root: [:0]const u8,

    pub const buckets = [2][]const u8{ "postilla", "postilla-staging" };

    /// In place, since the running servers, proxies and fake keep pointers into `d`.
    pub fn start(d: *Desk) !void {
        try d.servers[0].start();
        errdefer d.servers[0].stop();
        try d.servers[1].start();
        errdefer d.servers[1].stop();
        try d.proxies[0].start(d.servers[0].port);
        errdefer d.proxies[0].stop();
        try d.proxies[1].start(d.servers[1].port);
        errdefer d.proxies[1].stop();
        try d.fake.start();
        errdefer d.fake.stop();
        d.tmp = std.testing.tmpDir(.{});
        errdefer d.tmp.cleanup();
        d.arena = .init(std.testing.allocator);
        errdefer d.arena.deinit();
        const a = d.arena.allocator();
        d.root = try d.tmp.dir.realPathFileAlloc(io, ".", a);

        const fixture = try std.fmt.allocPrintSentinel(a, "{s}/fixture.db", .{d.root}, 0);
        {
            var db = try server.db.open(fixture);
            defer db.close();
            try db.exec(dict_sql);
        }
        const gz = try gzip(a, try d.tmp.dir.readFileAlloc(io, "fixture.db", a, .limited(1 << 20)));
        const hex = sha256Hex(gz);
        for (buckets, [2][]const u8{ "cli.env", "cli.staging.env" }, [2][]const u8{ "dict", "dict-staging" }, &d.proxies) |bucket, name, cache, *p| {
            try d.fake.object(try std.fmt.allocPrint(a, "/{s}/dict/{s}.db.gz", .{ bucket, &hex }), gz);
            try d.fake.object(try std.fmt.allocPrint(a, "/{s}/dict/latest", .{bucket}), try std.fmt.allocPrint(a, "{s} {d}\n", .{ &hex, gz.len }));
            try d.tmp.dir.writeFile(io, .{ .sub_path = name, .data = try std.fmt.allocPrint(a,
                \\POSTILLA_SERVER_URL={s}
                \\POSTILLA_AUTHOR_TOKEN={s}
                \\POSTILLA_OPENCODE_KEY=test-opencode-key
                \\POSTILLA_OPENCODE_URL={s}
                \\POSTILLA_SPEECHIFY_KEY=test-speechify-key
                \\POSTILLA_SPEECHIFY_URL={s}
                \\POSTILLA_R2_ACCOUNT_ID=test-account
                \\POSTILLA_R2_ENDPOINT={s}
                \\POSTILLA_R2_ACCESS_KEY_ID=test-key-id
                \\POSTILLA_R2_SECRET_ACCESS_KEY=test-secret
                \\POSTILLA_R2_BUCKET={s}
                \\POSTILLA_DICT_DIR={s}/{s}
                \\
            , .{ p.url, token, d.fake.url, d.fake.url, d.fake.url, bucket, d.root, cache }) });
        }
        try d.tmp.dir.createDirPath(io, "stories");
    }

    pub fn stop(d: *Desk) void {
        d.arena.deinit();
        d.tmp.cleanup();
        d.fake.stop();
        d.proxies[1].stop();
        d.proxies[0].stop();
        d.servers[1].stop();
        d.servers[0].stop();
    }

    /// Writes `data` at `path` under the temp directory, making its directory.
    pub fn write(d: *Desk, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try d.tmp.dir.createDirPath(io, dir);
        try d.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    /// `path` under the temp directory as it is on disk.
    pub fn read(d: *Desk, path: []const u8) ![]const u8 {
        return d.tmp.dir.readFileAlloc(io, path, d.arena.allocator(), .unlimited);
    }

    /// Runs `postilla <args>` in the temp directory with an empty environment, so the
    /// configuration comes from the files, stdout and stderr captured together.
    pub fn run(d: *Desk, args: []const [:0]const u8) !Run {
        const a = d.arena.allocator();
        var env: std.process.Environ.Map = .init(a);
        const argv = try std.mem.concat(a, [:0]const u8, &.{ &.{"postilla"}, args });
        const file = try d.tmp.dir.createFile(io, "output.txt", .{ .read = true });
        defer file.close(io);
        const saved = [2]c_int{ std.c.dup(1), std.c.dup(2) };
        _ = std.c.dup2(file.handle, 1);
        _ = std.c.dup2(file.handle, 2);
        const code: u8 = cli.run(io, a, &env, d.tmp.dir, argv);
        _ = std.c.dup2(saved[0], 1);
        _ = std.c.dup2(saved[1], 2);
        for (saved) |fd| _ = std.c.close(fd);
        return .{ .code = code, .out = try d.tmp.dir.readFileAlloc(io, "output.txt", a, .limited(1 << 20)) };
    }

    /// Writes a story folder at `stories/<name>` that passes every check of `publish`: id
    /// `id`, genre `classici`, tag `casa`, author `collodi`, narrated in Italian (its `it.opus`
    /// and `it.flac` are fixed bytes) and translated into pt-BR. Each edit's first string, which
    /// must occur exactly once, is replaced by its second. Returns the folder's path.
    pub fn story(d: *Desk, name: []const u8, id: []const u8, edits: []const [2][]const u8) ![:0]const u8 {
        const a = d.arena.allocator();
        var json: []const u8 = try std.mem.replaceOwned(u8, a, story_template, "TEXT_SHA256", &sha256Hex(story_text));
        json = try std.mem.replaceOwned(u8, a, json, "STORY_ID", id);
        for (edits) |e| {
            try std.testing.expectEqual(1, std.mem.count(u8, json, e[0]));
            json = try std.mem.replaceOwned(u8, a, json, e[0], e[1]);
        }
        const folder = try std.fmt.allocPrintSentinel(a, "stories/{s}", .{name}, 0);
        try d.write(try std.fmt.allocPrint(a, "{s}/story.json", .{folder}), json);
        try d.write(try std.fmt.allocPrint(a, "{s}/it.opus", .{folder}), story_opus);
        try d.write(try std.fmt.allocPrint(a, "{s}/it.flac", .{folder}), story_flac);
        return folder;
    }

    /// Server `i`'s list body at `path` (`/authors`, `/stories?lang=it,pt-BR`…), after
    /// checking it is a 200, straight from the server.
    pub fn get(d: *Desk, i: usize, path: []const u8) ![]const u8 {
        const a = d.arena.allocator();
        const buf = try a.alloc(u8, 1 << 16);
        const r = try d.servers[i].send(try std.fmt.allocPrint(a, "GET {s} HTTP/1.1", .{path}), "", buf);
        try std.testing.expectEqual(200, r.status);
        return r.body;
    }
};
