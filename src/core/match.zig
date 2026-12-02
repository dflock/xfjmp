//! Fuzzy matching and ranking for Modes.
//!
//! A query is split on spaces into terms. Every term must match (as a
//! case-insensitive subsequence) at least one field of a candidate; the
//! candidate's score is the sum of each term's best score across fields.
//! A term that is a prefix of a field scores far above any fuzzy match.

const std = @import("std");

pub const Score = i32;

const prefix_bonus: Score = 10_000;
const match_score: Score = 16;
const word_start_bonus: Score = 32;
const consecutive_bonus: Score = 24;
const first_char_bonus: Score = 16;
const gap_penalty: Score = 1;

/// Longest field considered for fuzzy matching; longer fields are truncated.
const max_field_len = 256;
/// Longest single term considered; longer terms never match.
const max_term_len = 64;

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

fn isSeparator(c: u8) bool {
    return switch (c) {
        ' ', '-', '_', '.', '/', '\\', ':', '|', '(', ')', '[', ']', ',', '@' => true,
        else => false,
    };
}

fn isWordStart(field: []const u8, i: usize) bool {
    if (i == 0) return true;
    const prev = field[i - 1];
    const cur = field[i];
    if (isSeparator(prev)) return true;
    if (std.ascii.isLower(prev) and std.ascii.isUpper(cur)) return true;
    if (!std.ascii.isDigit(prev) and std.ascii.isDigit(cur)) return true;
    return false;
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (needle, haystack[0..needle.len]) |a, b| {
        if (lower(a) != lower(b)) return false;
    }
    return true;
}

/// Scores one term against one field, or null if the term is not a
/// case-insensitive subsequence of the field.
pub fn scoreTerm(term: []const u8, field_full: []const u8) ?Score {
    if (term.len == 0) return 0;
    if (term.len > max_term_len) return null;
    const field = field_full[0..@min(field_full.len, max_field_len)];
    if (term.len > field.len) return null;

    if (startsWithIgnoreCase(field_full, term)) {
        // Shorter fields rank higher among prefix matches.
        const len_penalty: Score = @intCast(@min(field_full.len, 1000));
        return prefix_bonus + @as(Score, @intCast(term.len)) * match_score - len_penalty;
    }

    // Most fields can't match, so rule them out before the DP. `first` is
    // where term[0] first appears; nothing before it can matter.
    var first: usize = 0;
    var matched: usize = 0;
    for (field, 0..) |fc, j| {
        if (lower(fc) != lower(term[matched])) continue;
        if (matched == 0) first = j;
        matched += 1;
        if (matched == term.len) break;
    }
    if (matched < term.len) return null;
    // Nor can anything after the last place the term's last character appears.
    var end = field.len;
    while (lower(field[end - 1]) != lower(term[term.len - 1])) end -= 1;

    // DP over (term index, field index). best[j] = best score of matching
    // term[0..=i] with term[i] placed exactly at field[j]; null if impossible.
    const neg_inf = std.math.minInt(Score) / 2;
    var prev_row: [max_field_len]Score = undefined;
    var cur_row: [max_field_len]Score = undefined;

    for (0..term.len) |i| {
        const tc = lower(term[i]);
        // Best of prev_row[k] - gap*(j-k-1) for k < j-1, carried forward.
        var running: Score = neg_inf;
        for (first..end) |j| {
            var s: Score = neg_inf;
            if (lower(field[j]) == tc) {
                var bonus: Score = match_score;
                if (isWordStart(field, j)) bonus += word_start_bonus;
                if (i == 0) {
                    if (j == 0) bonus += first_char_bonus;
                    s = bonus - @as(Score, @intCast(j)) * gap_penalty;
                } else if (j > first) {
                    const consecutive = if (prev_row[j - 1] > neg_inf)
                        prev_row[j - 1] + consecutive_bonus
                    else
                        neg_inf;
                    const gapped = running;
                    const base = @max(consecutive, gapped);
                    if (base > neg_inf) s = base + bonus;
                }
            }
            if (i > 0 and j > first) {
                // Extend the running max to include prev_row[j-1] for the next column.
                running = if (running > neg_inf) running - gap_penalty else neg_inf;
                if (prev_row[j - 1] > neg_inf) running = @max(running, prev_row[j - 1] - gap_penalty);
            }
            cur_row[j] = s;
        }
        @memcpy(prev_row[first..end], cur_row[first..end]);
    }

    var best: Score = neg_inf;
    for (prev_row[first..end]) |s| best = @max(best, s);
    return if (best > neg_inf) best else null;
}

/// Scores a query against a candidate's fields, or null if any term fails
/// to match every field. An empty query matches everything with score 0.
pub fn scoreFields(query: []const u8, fields: []const []const u8) ?Score {
    var total: Score = 0;
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| {
        var best: ?Score = null;
        for (fields) |field| {
            if (scoreTerm(term, field)) |s| {
                if (best == null or s > best.?) best = s;
            }
        }
        total += best orelse return null;
    }
    return total;
}

/// Filters and ranks candidates. Writes the indices of matching candidates
/// into `out`, best first; ties keep their original (most-recent-first)
/// order. Returns the filled prefix of `out`.
pub fn rank(
    gpa: std.mem.Allocator,
    query: []const u8,
    candidates: []const []const []const u8,
    out: []usize,
) ![]usize {
    std.debug.assert(out.len >= candidates.len);
    // Each key is the inverted score, then the index, so sorting the keys
    // gives best first with ties in their original order.
    const keys = try gpa.alloc(u64, candidates.len);
    defer gpa.free(keys);

    var n: usize = 0;
    for (candidates, 0..) |fields, i| {
        if (scoreFields(query, fields)) |s| {
            const inverted = @as(u32, @bitCast(s)) ^ 0x7fff_ffff;
            keys[n] = @as(u64, inverted) << 32 | @as(u32, @intCast(i));
            n += 1;
        }
    }
    std.mem.sortUnstable(u64, keys[0..n], {}, std.sort.asc(u64));
    for (keys[0..n], out[0..n]) |key, *o| o.* = @as(u32, @truncate(key));
    return out[0..n];
}

const testing = std.testing;

test "subsequence matches, non-subsequence does not" {
    try testing.expect(scoreTerm("mcr", "Minecraft") != null);
    try testing.expect(scoreTerm("xyz", "Minecraft") == null);
    try testing.expect(scoreTerm("minecrafts", "Minecraft") == null);
}

test "matching is case-insensitive" {
    try testing.expect(scoreTerm("MINE", "minecraft") != null);
    try testing.expect(scoreTerm("mine", "MINECRAFT") != null);
}

test "prefix ranks above any fuzzy match" {
    const prefix = scoreTerm("bo", "Books").?;
    const fuzzy = scoreTerm("bo", "Home Dashboard").?;
    try testing.expect(prefix > fuzzy);
}

test "shorter field wins among prefix matches" {
    try testing.expect(scoreTerm("ema", "Email").? > scoreTerm("ema", "Emacs config files").?);
}

test "word starts beat mid-word matches" {
    // "hd" hits the starts of "Home Dashboard" but is scattered in "thrashed".
    try testing.expect(scoreTerm("hd", "Home Dashboard").? > scoreTerm("hd", "thrashed").?);
}

test "consecutive characters beat scattered ones" {
    try testing.expect(scoreTerm("craft", "minecraft").? > scoreTerm("craft", "mixcxrxaxfxt").?);
}

test "every term must match some field" {
    const fields = [_][]const u8{ "Inbox - Thunderbird", "thunderbird", "Email" };
    try testing.expect(scoreFields("thun email", &fields) != null);
    try testing.expect(scoreFields("thun books", &fields) == null);
}

test "empty query matches everything" {
    const fields = [_][]const u8{"anything"};
    try testing.expectEqual(@as(?Score, 0), scoreFields("", &fields));
    try testing.expectEqual(@as(?Score, 0), scoreFields("   ", &fields));
}

test "rank filters and orders best first, ties keep input order" {
    const a = [_][]const u8{"Home Dashboard"};
    const b = [_][]const u8{"Books"};
    const c = [_][]const u8{"Music"};
    const d = [_][]const u8{"Books"};
    const candidates = [_][]const []const u8{ &a, &b, &c, &d };
    var out: [4]usize = undefined;
    const r = try rank(testing.allocator, "bo", &candidates, &out);
    try testing.expectEqualSlices(usize, &.{ 1, 3, 0 }, r);
}

test "rank with empty query keeps input order" {
    const a = [_][]const u8{"x"};
    const b = [_][]const u8{"y"};
    const candidates = [_][]const []const u8{ &a, &b };
    var out: [2]usize = undefined;
    const r = try rank(testing.allocator, "", &candidates, &out);
    try testing.expectEqualSlices(usize, &.{ 0, 1 }, r);
}

/// The plain DP over the whole field, which `scoreTerm` must agree with.
fn referenceScoreTerm(term: []const u8, field_full: []const u8) ?Score {
    if (term.len == 0) return 0;
    if (term.len > max_term_len) return null;
    const field = field_full[0..@min(field_full.len, max_field_len)];
    if (term.len > field.len) return null;

    if (startsWithIgnoreCase(field_full, term)) {
        // Shorter fields rank higher among prefix matches.
        const len_penalty: Score = @intCast(@min(field_full.len, 1000));
        return prefix_bonus + @as(Score, @intCast(term.len)) * match_score - len_penalty;
    }

    // DP over (term index, field index). best[j] = best score of matching
    // term[0..=i] with term[i] placed exactly at field[j]; null if impossible.
    const neg_inf = std.math.minInt(Score) / 2;
    var prev_row: [max_field_len]Score = undefined;
    var cur_row: [max_field_len]Score = undefined;

    for (0..term.len) |i| {
        const tc = lower(term[i]);
        // Best of prev_row[k] - gap*(j-k-1) for k < j-1, carried forward.
        var running: Score = neg_inf;
        for (0..field.len) |j| {
            var s: Score = neg_inf;
            if (lower(field[j]) == tc) {
                var bonus: Score = match_score;
                if (isWordStart(field, j)) bonus += word_start_bonus;
                if (i == 0) {
                    if (j == 0) bonus += first_char_bonus;
                    s = bonus - @as(Score, @intCast(j)) * gap_penalty;
                } else if (j > 0) {
                    const consecutive = if (prev_row[j - 1] > neg_inf)
                        prev_row[j - 1] + consecutive_bonus
                    else
                        neg_inf;
                    const gapped = running;
                    const base = @max(consecutive, gapped);
                    if (base > neg_inf) s = base + bonus;
                }
            }
            if (i > 0 and j > 0) {
                // Extend the running max to include prev_row[j-1] for the next column.
                running = if (running > neg_inf) running - gap_penalty else neg_inf;
                if (prev_row[j - 1] > neg_inf) running = @max(running, prev_row[j - 1] - gap_penalty);
            }
            cur_row[j] = s;
        }
        @memcpy(prev_row[0..field.len], cur_row[0..field.len]);
    }

    var best: Score = neg_inf;
    for (prev_row[0..field.len]) |s| best = @max(best, s);
    return if (best > neg_inf) best else null;
}

test "scores agree with the plain DP on random input" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    const alphabet = "abAB -c1";
    var matches: usize = 0;
    for (0..200_000) |_| {
        var tb: [5]u8 = undefined;
        var fb: [300]u8 = undefined;
        const term = tb[0..r.uintAtMost(usize, tb.len)];
        const max_len: usize = if (r.uintLessThan(u8, 20) == 0) fb.len else 14;
        const field = fb[0..r.uintAtMost(usize, max_len)];
        for (term) |*ch| ch.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        for (field) |*ch| ch.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        const got = scoreTerm(term, field);
        try testing.expectEqual(referenceScoreTerm(term, field), got);
        if (got != null and term.len > 1) matches += 1;
    }
    try testing.expect(matches > 10_000);
}

test "ranking is best first, with ties in their original order" {
    // A far-off match scores below zero.
    const a200: [200]u8 = @splat('a');
    const a150: [150]u8 = @splat('a');
    const far = a200 ++ "x";
    const nearer = a150 ++ "x";
    try testing.expect(scoreTerm("x", far).? < 0);
    const candidates = [_][]const []const u8{ &.{far}, &.{"ax"}, &.{nearer}, &.{"none"}, &.{"xa"}, &.{"bx"}, &.{"xb"}, &.{far} };
    var out: [candidates.len]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 4, 6, 1, 5, 2, 0, 7 }, try rank(testing.allocator, "x", &candidates, &out));
}
