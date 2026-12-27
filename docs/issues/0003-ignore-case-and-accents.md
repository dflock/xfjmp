# Ignore case and accents when matching

Status: open. Low priority. It can land only if it passes the [stricter limits](#stricter-limits) below.

Matching ignores case only for the letters A to Z, and never ignores accents. `cafe` doesn't match `Café`, `é` doesn't match `É`, and `москва` doesn't match `Москва`.

The cause is that `src/core/match.zig` compares bytes, and lowers their case with `std.ascii.toLower`. A letter outside ASCII takes two or more bytes in UTF-8. This has other effects:

- **False matches.** The bytes of one letter can match bytes from different letters. `é` is `C3 A9`, so it matches `à ĩ` (`C3 A0`, space, `C4 A9`).
- **Uneven scores.** One such letter scores as two or more matched characters. A capital outside ASCII doesn't count as the start of a word, as in `caféÉcole`.
- **Short limits.** Terms over 64 bytes never match, and that is only 21 Chinese characters. Fields are cut at 256 bytes, which can split a letter.

## Behaviour

- Matching ignores case for every letter that has a simple upper and lower case pair in Unicode.
- A letter typed without an accent matches that letter with any accent: `e` matches `é`, `Ê` and `ế`. This covers Latin, Greek and Cyrillic.
- A letter typed with an accent matches only that letter with that accent: `é` matches `É`, but not `e` or `ê`.
- `o` matches `ø`, `l` matches `ł`, `d` matches `đ`, `h` matches `ħ` and `i` matches `ı`. People see these as accented, but Unicode doesn't, so they need a short list of their own.
- An accented match scores the same as a plain one, so `cafe` is a prefix match for `Café`.
- An accent stored as a separate character after its letter counts as part of that letter. `e` matches it with no gap in the score.
- A letter in the query matches only a whole letter in the field.
- Scores and limits count characters, not bytes.
- Results don't change at all when the query and the field are both ASCII.
- Invalid UTF-8 in a title or query must not crash the daemon. It can match byte by byte.

## Approach

- Keep the present code for when the term and the field are both ASCII. Most text is, and this runs for every candidate on every key press.
- Use a second path when either is not. An ASCII term is not enough to choose the first path, as `cafe` must match `Café`. Finding out whether a field is ASCII costs time, so do it once, when the Mode opens, or measure doing it on every key press.
- The second path compares decoded characters. Each character in the field has two forms: its lower case, and that without its accent. A typed character matches if it equals either one. This gives the one-way rule above.
- Decoding each field once, when the Mode opens, would be faster than on every key press, but costs memory. Measure both.
- Zig's standard library has no Unicode case or accent data, and `src/core/` stays free of libc, so `towlower` is out. Generate a small table instead, and commit the script that makes it. There are about 1400 case pairs and 800 accented letters. Many letters are in both sets, and many case pairs are in regular ranges.
- `Narrowing` still works. Adding to a query can still only lose matches, even when the addition is an accent, as `é` matches no more than `e` does.

## Stricter limits

This is worth having only if it costs next to nothing. The usual limits in `perf/compare.py` are too loose to show that. For example, they ignore any micro-benchmark rise under 2 µs, but `rank-windows` takes only about 6 µs, so it could get 30% slower and pass.

Compare with the commit just before this work, using `perf/compare.py BASE --rounds 12`. The usual limits must pass. The changes it prints must also stay within these:

| | Usual limit | Limit for this issue |
| --- | --- | --- |
| Each `rank-*`, `narrow-*`, `key-*` and `open-*` time | 5%, and 20 µs (2 µs for micro-benchmarks) | 3%, however small the time |
| `own-memory-kib` | 64 KiB | 32 KiB |
| `rss-kib` | 5%, and 256 KiB | 1% (about 120 KiB) |

- These are close to the noise: identical commits have differed by up to 2%. If a number is over its limit, run the comparison again. It fails if the same number is over both times.
- `compare.py` doesn't check these limits itself, so read them from its table, and put the table in the commit message.
- The usual exception, where a commit message explains why a change is worth more memory, doesn't apply here.
- If it can't meet the limits, don't merge it. Write down here what was tried and measured.

## Done when

- [ ] The behaviour above works, with unit tests for accented Latin, Greek and Cyrillic, both directions of the accent rule, the extra letters such as `ø`, separate accents, the false match above, and invalid UTF-8.
- [ ] The fuzz test's reference scorer covers text outside ASCII, and `zig build fuzz --fuzz=200K` passes.
- [ ] The random narrowing test includes accented letters.
- [ ] `perf/bench.zig` has benchmarks for text outside ASCII, and for an ASCII query against it.
- [ ] It meets the [stricter limits](#stricter-limits) for speed and memory.
- [ ] `plan.md` says that matching ignores case in all scripts, and how it treats accents. The README does too, if it describes matching.

## Not included

- Matching a letter with some of its accents, so that `ê` matches `ế`.
- One letter that stands for two, such as `ß` and `ss` or `æ` and `ae`.
- Rules for one language, such as the Turkish `ı` as the lower case of `I`.
- Typing an accent as a separate character. Keyboards and compose keys normally send the single letter.
