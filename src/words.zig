//! The word rule, the normalization and the lookup keys of tilla.md (Words). Pure: no
//! allocation and no I/O; callers size the buffers.

const std = @import("std");
const table = @import("words_table.zig").table;

/// A word: its byte range in the sentence text, the `.tilla` word.
pub const Span = struct { start: u16 = 0, end: u16 = 0 };

const final_apostrophe = [_][]const u8{ "po", "va", "fa", "da", "di", "sta", "to", "mo", "be", "ca", "pie", "vo", "te" };
const leading_apostrophe = [_][]const u8{ "sto", "sta", "sti", "ste", "na", "ndrangheta" };

/// Splits a sentence into its words. `out.len >= text.len` is always enough. A word that
/// would end past byte 65 535 isn't returned.
pub fn split(text: []const u8, out: []Span) []Span {
    var n: usize = 0;
    var i: usize = 0;
    var lead: usize = 0; // where an apostrophe right before i starts, when lead < i
    var after_word = false; // the character before i is part of a word
    while (i < text.len) {
        const c, const len = char(text[i..]);
        if (!isAlnum(c)) {
            lead = if (std.mem.eql(u8, c, "'") and !after_word) i else i + len;
            after_word = false;
            i += len;
            continue;
        }
        var end = i;
        var letter = false; // the last character taken is a letter, with its accents
        while (end < text.len) {
            const d, const l = char(text[end..]);
            // An accent after a letter, or an apostrophe or hyphen between two letters.
            const joins = letter and (d.len == 0 or
                ((std.mem.eql(u8, d, "'") or std.mem.eql(u8, d, "-")) and isLetter(at(text, end + l))));
            if (isAlnum(d)) letter = isLetter(d) else if (!joins) break;
            end += l;
        }
        const start = if (lead < i and inList(&leading_apostrophe, text[i..end])) lead else i;
        after_word = true;
        if (std.mem.eql(u8, at(text, end), "'") and !isAlnum(at(text, end + char(text[end..])[1])) and
            inList(&final_apostrophe, text[i..end]))
        {
            end += char(text[end..])[1];
            after_word = false;
        }
        if (end > std.math.maxInt(u16)) break;
        out[n] = .{ .start = @intCast(start), .end = @intCast(end) };
        n += 1;
        i = end;
    }
    return out[0..n];
}

/// Normalizes `text` into `out`: letters to their lowercase base, combining accents
/// dropped, apostrophes to `'`, hyphens to `-`, the rest unchanged. `out.len >= text.len`
/// is always enough.
pub fn normalize(text: []const u8, out: []u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c, const len = char(text[i..]);
        @memcpy(out[n..][0..c.len], c);
        n += c.len;
        i += len;
    }
    return out[0..n];
}

/// The keys to look `word` up by, in order: lowercased when it opens a sentence, as written,
/// normalized, then the same two for the part after the last apostrophe between two
/// letters, skipping a key equal to an earlier one. A word opening a sentence goes first in
/// lowercase when it is capitalized (an uppercase first letter, no other uppercase letter):
/// that capital is typography, so "La" finds the article before the abbreviation.
/// `buf.len >= 3 * word.len` is always enough.
pub fn lookupKeys(word: []const u8, opens_sentence: bool, buf: []u8, keys: *[5][]const u8) []const []const u8 {
    var tail: usize = 0;
    var prev: []const u8 = "";
    var i: usize = 0;
    while (i < word.len) {
        const c, const len = char(word[i..]);
        if (std.mem.eql(u8, c, "'") and isLetter(prev) and isLetter(at(word, i + len))) tail = i + len;
        if (c.len > 0) prev = c;
        i += len;
    }
    const lower = if (opens_sentence) lowerFirst(word, buf[0..word.len]) else word;
    const rest = buf[word.len..];
    const norm = normalize(word, rest);
    const all = [5][]const u8{ lower, word, norm, word[tail..], normalize(word[tail..], rest[norm.len..]) };
    var n: usize = 0;
    outer: for (all[0..if (tail > 0) 5 else 3]) |key| {
        for (keys[0..n]) |k| if (std.mem.eql(u8, key, k)) continue :outer;
        keys[n] = key;
        n += 1;
    }
    return keys[0..n];
}

/// `word` with its first letter lowercased, into `out`, when the word is capitalized: an
/// uppercase first letter (A–Z, or À–Þ without ×) and no other uppercase letter. Otherwise
/// `word` itself.
fn lowerFirst(word: []const u8, out: []u8) []const u8 {
    if (word.len == 0) return word;
    const first = std.unicode.utf8ByteSequenceLength(word[0]) catch return word;
    if (first > word.len or !isUpper(word[0..first])) return word;
    var i: usize = first;
    while (i < word.len) {
        const len = std.unicode.utf8ByteSequenceLength(word[i]) catch 1;
        if (i + len > word.len) break;
        if (isUpper(word[i..][0..len])) return word;
        i += len;
    }
    @memcpy(out, word);
    if (first == 1) out[0] += 0x20 else out[1] += 0x20; // U+00C0–U+00DE: the second byte, +0x20
    return out;
}

/// Whether the UTF-8 character `c` is A–Z or À–Þ (U+00C0–U+00DE) without × (U+00D7).
fn isUpper(c: []const u8) bool {
    if (c.len == 1) return c[0] >= 'A' and c[0] <= 'Z';
    if (c.len != 2 or c[0] != 0xC3) return false;
    return c[1] >= 0x80 and c[1] <= 0x9E and c[1] != 0x97;
}

/// The first character of `text`: its normalization and its length in bytes. A byte that
/// doesn't start valid UTF-8 is a character of its own and stays as it is. The
/// normalization tells the class: a letter starts with `a`–`z`, a digit is itself, an
/// apostrophe is `'`, a hyphen `-`, and a combining accent is empty.
fn char(text: []const u8) struct { []const u8, usize } {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return .{ text[0..1], 1 };
    if (len > text.len) return .{ text[0..1], 1 };
    const cp = std.unicode.utf8Decode(text[0..len]) catch return .{ text[0..1], 1 };
    return .{ switch (cp) {
        'A'...'Z' => "abcdefghijklmnopqrstuvwxyz"[cp - 'A' ..][0..1],
        0xC0...0x24F => if (table[cp - 0xC0].len > 0) table[cp - 0xC0] else text[0..len],
        0x300...0x36F => "",
        '\'', 0x2019, 0x2BC => "'",
        '-', 0x2010, 0x2011 => "-",
        else => text[0..len],
    }, len };
}

/// The normalized character at `text[i]`; empty past the end.
fn at(text: []const u8, i: usize) []const u8 {
    return if (i < text.len) char(text[i..])[0] else "";
}

fn isLetter(c: []const u8) bool {
    return c.len > 0 and std.ascii.isLower(c[0]);
}

fn isAlnum(c: []const u8) bool {
    return c.len > 0 and std.ascii.isAlphanumeric(c[0]);
}

/// Whether `word`, normalized, is in `list`.
fn inList(list: []const []const u8, word: []const u8) bool {
    var buf: [32]u8 = undefined;
    if (word.len > buf.len) return false;
    const norm = normalize(word, &buf);
    for (list) |w| if (std.mem.eql(u8, w, norm)) return true;
    return false;
}
