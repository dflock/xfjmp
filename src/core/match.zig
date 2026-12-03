//! Fuzzy matching and ranking for Modes.
//!
//! A query is split on spaces into terms. Every term must match (as a
//! case-insensitive subsequence) at least one field of a candidate; the
//! candidate's score is the sum of each term's best score across fields.
//! A term that is a prefix of a field scores far above any fuzzy match.

const std = @import("std");
const builtin = @import("builtin");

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
    return scoreField(term, field_full, .boosted);
}

/// The lowest score a prefix match can get, above any fuzzy match's.
const min_prefix_score = prefix_bonus - 1000;
comptime {
    std.debug.assert(min_prefix_score > max_term_len * (match_score + word_start_bonus + consecutive_bonus) + first_char_bonus);
}

/// What to make of a term that is a prefix of the field.
const Prefix = enum {
    boosted,
    /// Boosted, and nothing else is scored.
    boosted_only,
    /// Scored like any other match.
    plain,
};

/// As `scoreTerm`, but handling prefixes by `prefix`.
fn scoreField(term: []const u8, field_full: []const u8, comptime prefix: Prefix) ?Score {
    // The checks cost a tenth of a keystroke here. Debug builds, which is how
    // tests and fuzzing run this, keep them.
    @setRuntimeSafety(builtin.mode == .debug);
    if (term.len == 0) return 0;
    if (term.len > max_term_len) return null;
    const field = field_full[0..@min(field_full.len, max_field_len)];
    if (term.len > field.len) return null;

    if (prefix != .plain and startsWithIgnoreCase(field_full, term)) {
        // Shorter fields rank higher among prefix matches.
        const len_penalty: Score = @intCast(@min(field_full.len, 1000));
        return prefix_bonus + @as(Score, @intCast(term.len)) * match_score - len_penalty;
    }
    if (prefix == .boosted_only) return null;

    // Most fields can't match, so rule them out before the DP. `earliest[i]`
    // is the first place term[0..=i] fits; term[i] can't go before it.
    var earliest: [max_term_len]usize = undefined;
    var matched: usize = 0;
    for (field, 0..) |fc, j| {
        if (lower(fc) != lower(term[matched])) continue;
        earliest[matched] = j;
        matched += 1;
        if (matched == term.len) break;
    }
    if (matched < term.len) return null;
    // Nothing can go after the last place the term's last character appears.
    var last = field.len - 1;
    while (lower(field[last]) != lower(term[term.len - 1])) last -= 1;

    // DP over (term index, field index). cur[j] = best score of matching
    // term[0..=i] with term[i] placed exactly at field[j]; neg_inf if
    // impossible. Row i covers only [start, end), where term[i] could go.
    const neg_inf = std.math.minInt(Score) / 2;
    var rows: [2][max_field_len]Score = undefined;
    var best: Score = neg_inf;

    for (term, 0..) |term_char, i| {
        const tc = lower(term_char);
        const prev: []const Score = &rows[(i + 1) % 2];
        const cur: []Score = &rows[i % 2];
        const start = if (i == 0) earliest[0] else earliest[i - 1] + 1;
        const end = last + 1 - (term.len - 1 - i);
        // Best of prev[k] - gap*(j-k-1) for k < j-1, carried forward.
        var running: Score = neg_inf;
        best = neg_inf;
        for (start..end) |j| {
            var s: Score = neg_inf;
            if (lower(field[j]) == tc) {
                var bonus: Score = match_score;
                if (isWordStart(field, j)) bonus += word_start_bonus;
                if (i == 0) {
                    if (j == 0) bonus += first_char_bonus;
                    s = bonus - @as(Score, @intCast(j)) * gap_penalty;
                } else {
                    const consecutive = if (prev[j - 1] > neg_inf) prev[j - 1] + consecutive_bonus else neg_inf;
                    const base = @max(consecutive, running);
                    if (base > neg_inf) s = base + bonus;
                }
                best = @max(best, s);
            }
            if (i > 0) {
                // Extend the running max to include prev[j-1] for the next column.
                running = if (running > neg_inf) running - gap_penalty else neg_inf;
                if (prev[j - 1] > neg_inf) running = @max(running, prev[j - 1] - gap_penalty);
            }
            cur[j] = s;
        }
    }
    return if (best > neg_inf) best else null;
}

/// How a candidate's fields count against each other.
pub const Fields = enum {
    /// All alike.
    equal,
    /// The first is its name and the rest describe it: the start of the name
    /// beats anything else, and otherwise the name wins a near tie.
    name_first,
};

/// Taken off a match in a describing field, plus a little more for each later
/// field. Enough that a word in a name beats the same word starting a
/// description (unless it's far along the name), but little enough that
/// scattered letters in a name usually don't.
const describing_penalty: Score = 24;
const later_field_penalty: Score = 8;

/// Scores a query against a candidate's fields, or null if any term fails
/// to match every field. An empty query matches everything with score 0.
pub fn scoreFields(query: []const u8, fields: []const []const u8, comptime how: Fields) ?Score {
    var total: Score = 0;
    var terms = std.mem.tokenizeScalar(u8, query, ' ');
    while (terms.next()) |term| {
        var best: ?Score = null;
        for (fields, 0..) |field, i| {
            const describing = how == .name_first and i > 0;
            // A boosted prefix can only be beaten by another.
            const settled = best != null and best.? >= min_prefix_score;
            if (settled and describing) break;
            var s = (if (describing)
                scoreField(term, field, .plain)
            else if (settled)
                scoreField(term, field, .boosted_only)
            else
                scoreField(term, field, .boosted)) orelse continue;
            if (describing) s -= describing_penalty + later_field_penalty * @as(Score, @intCast(i));
            if (best == null or s > best.?) best = s;
        }
        total += best orelse return null;
    }
    return total;
}

/// Filters and ranks candidates. Writes the indices of matching candidates
/// into `out`, best first; ties keep their original (most-recent-first)
/// order. All fields count alike. Returns the filled prefix of `out`.
pub fn rank(
    gpa: std.mem.Allocator,
    query: []const u8,
    candidates: []const []const []const u8,
    out: []usize,
) ![]usize {
    return rankAmong(gpa, query, candidates, .equal, null, out);
}

/// Like `rank`, but considers only the candidates indexed by `subset`.
fn rankAmong(
    gpa: std.mem.Allocator,
    query: []const u8,
    candidates: []const []const []const u8,
    how: Fields,
    subset: ?[]const usize,
    out: []usize,
) ![]usize {
    // Settled here, so that scoring doesn't keep checking.
    switch (how) {
        inline else => |h| return rankBy(h, gpa, query, candidates, subset, out),
    }
}

fn rankBy(
    comptime how: Fields,
    gpa: std.mem.Allocator,
    query: []const u8,
    candidates: []const []const []const u8,
    subset: ?[]const usize,
    out: []usize,
) ![]usize {
    const count = if (subset) |s| s.len else candidates.len;
    std.debug.assert(out.len >= count);
    // Each key is the inverted score, then the index, so sorting the keys
    // gives best first with ties in their original order.
    const keys = try gpa.alloc(u64, count);
    defer gpa.free(keys);

    var n: usize = 0;
    for (0..count) |pos| {
        const i = if (subset) |s| s[pos] else pos;
        if (scoreFields(query, candidates[i], how)) |s| {
            const inverted = @as(u32, @bitCast(s)) ^ 0x7fff_ffff;
            keys[n] = @as(u64, inverted) << 32 | @as(u32, @intCast(i));
            n += 1;
        }
    }
    std.mem.sortUnstable(u64, keys[0..n], {}, std.sort.asc(u64));
    for (keys[0..n], out[0..n]) |key, *o| o.* = @as(u32, @truncate(key));
    return out[0..n];
}

/// Ranks one list of candidates as a query is typed. Adding to a query can
/// only lose matches, so when it extends the last one, only the last
/// matches are scored again.
pub const Narrowing = struct {
    how: Fields = .equal,
    query: std.ArrayList(u8) = .empty,
    matches: std.ArrayList(usize) = .empty,
    started: bool = false,

    /// As `rank`, but weighing fields by `how`. `candidates` must be the same list on every call.
    pub fn rank(
        self: *Narrowing,
        gpa: std.mem.Allocator,
        query: []const u8,
        candidates: []const []const []const u8,
        out: []usize,
    ) ![]usize {
        const extends = self.started and std.mem.startsWith(u8, query, self.query.items);
        const ranked = try rankAmong(gpa, query, candidates, self.how, if (extends) self.matches.items else null, out);
        self.started = false;
        self.query.clearRetainingCapacity();
        try self.query.appendSlice(gpa, query);
        self.matches.clearRetainingCapacity();
        try self.matches.appendSlice(gpa, ranked);
        self.started = true;
        return ranked;
    }

    pub fn deinit(self: *Narrowing, gpa: std.mem.Allocator) void {
        self.query.deinit(gpa);
        self.matches.deinit(gpa);
    }
};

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
    try testing.expect(scoreFields("thun email", &fields, .equal) != null);
    try testing.expect(scoreFields("thun books", &fields, .equal) == null);
}

test "empty query matches everything" {
    const fields = [_][]const u8{"anything"};
    try testing.expectEqual(@as(?Score, 0), scoreFields("", &fields, .equal));
    try testing.expectEqual(@as(?Score, 0), scoreFields("   ", &fields, .equal));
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

test "narrowing agrees with a full rank as a query is edited at random" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    const alphabet = "abc d-";
    var bufs: [60][2][12]u8 = undefined;
    var fields: [60][2][]const u8 = undefined;
    var candidates: [60][]const []const u8 = undefined;
    for (&bufs, &fields, &candidates) |*b, *f, *cand| {
        for (b, f) |*text, *field| {
            for (text) |*ch| ch.* = alphabet[r.uintLessThan(usize, alphabet.len)];
            field.* = text[0..r.uintAtMost(usize, text.len)];
        }
        cand.* = f;
    }
    for ([_]Fields{ .equal, .name_first }) |how| {
        var narrowing: Narrowing = .{ .how = how };
        defer narrowing.deinit(testing.allocator);
        var query: [8]u8 = undefined;
        var len: usize = 0;
        var got: [60]usize = undefined;
        var want: [60]usize = undefined;
        var nonempty: usize = 0;
        for (0..20_000) |_| {
            switch (r.uintLessThan(u8, 10)) {
                0 => len = 0,
                1, 2 => len -|= 1,
                else => if (len < query.len) {
                    query[len] = alphabet[r.uintLessThan(usize, alphabet.len)];
                    len += 1;
                },
            }
            // Like an empty query in Jump Mode, some edits never reach the ranker.
            if (r.uintLessThan(u8, 8) == 0) continue;
            const a = try narrowing.rank(testing.allocator, query[0..len], &candidates, &got);
            const b = try rankAmong(testing.allocator, query[0..len], &candidates, how, null, &want);
            try testing.expectEqualSlices(usize, b, a);
            if (len > 2 and a.len > 0) nonempty += 1;
        }
        try testing.expect(nonempty > 1000);
    }
}

test "name_first: a name outranks as good a match in a description" {
    const apps = [_][]const []const u8{
        &.{ "Settings Player", "Firefox Image", "" },
        &.{ "Configure Things", "", "" },
        &.{ "Mozilla Firefox", "Web Browser", "" },
        &.{ "Other", "", "web firefox" },
        &.{ "Firefox Firefox 16", "Terminal File", "" },
        &.{ "Nothing", "", "" },
    };
    var narrowing: Narrowing = .{ .how = .name_first };
    defer narrowing.deinit(testing.allocator);
    var out: [apps.len]usize = undefined;
    // Start of the name, word in a name, generic name, keyword, scattered.
    try testing.expectEqualSlices(usize, &.{ 4, 2, 0, 3, 1 }, try narrowing.rank(testing.allocator, "fire", &apps, &out));
    try testing.expectEqualSlices(usize, &.{2}, try narrowing.rank(testing.allocator, "fire browser", &apps, &out));
}

test "running out of memory leaves a Narrowing that can be used and freed" {
    const S = struct {
        fn exercise(gpa: std.mem.Allocator) !void {
            var narrowing: Narrowing = .{};
            defer narrowing.deinit(gpa);
            const candidates = [_][]const []const u8{ &.{"Books"}, &.{"Email"}, &.{"Boots"} };
            var out: [candidates.len]usize = undefined;
            for ([_][]const u8{ "", "b", "bo", "e" }) |q| _ = try narrowing.rank(gpa, q, &candidates, &out);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, S.exercise, .{});
}

test "fuzz: scoring agrees with the reference" {
    const S = struct {
        fn one(_: void, smith: *testing.Smith) !void {
            // Longer than the limits, to cross them.
            var tb: [max_term_len + 8]u8 = undefined;
            var fb: [max_field_len + 64]u8 = undefined;
            const term = tb[0..smith.slice(&tb)];
            const field = fb[0..smith.slice(&fb)];
            try testing.expectEqual(referenceScoreTerm(term, field), scoreTerm(term, field));
            const fields = [_][]const u8{ field, term };
            _ = scoreFields(term, &fields, .equal);
            _ = scoreFields(field, &fields, .name_first);
        }
    };
    try testing.fuzz({}, S.one, .{ .corpus = &.{"\x02\x00\x00\x00bo\x05\x00\x00\x00Books"} });
}
