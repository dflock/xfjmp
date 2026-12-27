# Show characters that the main font lacks

Status: done

xfjmp draws everything with one font, `sans-serif`. A character that font lacks shows as an empty box. Window titles often have such characters: terminal programs use symbols like `✳` and `◐`, and web pages have any script or emoji.

xfjmp already reads UTF-8 correctly. What is missing is **font fallback**: drawing each such character with another installed font that has it.

## Behaviour

- A character that any installed font has is drawn with that font. This applies wherever xfjmp draws text, including the query.
- A character that no font has still shows as a box.
- Text that the main font can draw looks the same as now.
- Widths and the `…` on long titles stay correct when a row mixes fonts.
- Rows keep their height. A fallback font with taller glyphs must not draw over the next row.

## Approach

A prototype worked with about 90 more lines: a new `src/fonts.zig`, and small changes to `measure` and `text` in `src/ui.zig`. It needed no new library.

- Split a string into runs that one font can draw, then measure and draw each run.
- ASCII always uses the main font. For anything else, try the main font, then the fallbacks already open, then ask fontconfig for a font with that character (`FcPatternAddCharSet`, then `XftFontMatch`).
- Open a fallback when it is first needed, and keep it open. Allow at most 8.
- Remember characters that no font has, so as not to search for them each time they are drawn.

## Cost

Measured with the prototype on 2026-12-27, in a private session with 12 Windows. The scripts were added in this order, so a later one could use a font that was already open.

| Titles | First opening of Window Mode | Added to the daemon's own memory |
| --- | ---: | ---: |
| only the main font | 2 ms | 0 |
| symbols (`✳ ◐ ✓ ●`) | 6 ms | 136 KiB |
| Chinese and Japanese | 12 ms | 1916 KiB |
| emoji | 10 ms | 304 KiB |
| Hebrew and Arabic | 3 ms | 96 KiB |
| Hindi | 5 ms | 344 KiB |

- The delay comes once for each font. Later openings took about 2 ms again.
- `perf/e2e.py`, whose titles are all ASCII, showed no clear change in speed or memory.
- Chinese and Japanese nearly double the daemon's own memory. Closing fallbacks along with the popup should give most of it back, but then the delay returns at each opening. Keep them open unless this proves to be a problem.

The finished version, measured with `perf/compare.py` when every one of 40 Windows had such a title:

| | Boxes, as before | Real characters |
| --- | ---: | ---: |
| first opening of Window Mode | 5.8 ms | 11.7 ms |
| later openings | 5.8 ms | 6.4 ms |
| key press | 93 µs | 101 µs |
| the daemon's own memory | 2300 KiB | 4594 KiB |

It flagged nothing for ASCII titles.

## Limits

- One opening of the popup opens at most 8 fallbacks, and remembers at most 64 characters that no font has. Past either limit, new characters show as boxes. The next opening starts afresh, so boxes don't stay for good.
- A title with more than 64 different characters that no font has therefore costs a new search at every opening, about 70 ms. This should be very rare.
- Invisible characters that the main font lacks, such as the one that asks for the emoji form of a symbol, are left out.
- Versions of Xft before 2.3.5 can't draw colour fonts, so with those xfjmp doesn't use them.

## Done when

- [x] The behaviour above works.
- [x] `test/integration.py` covers a title that needs a fallback, one that mixes fonts and is cut short, and a character that no font has. These need a font that the test session is sure to have, or a way to skip.
- [x] The `memory` test includes such titles.
- [x] `perf/e2e.py` has some titles that need a fallback. At present it would not notice their cost.
- [x] `zig build valgrind` passes, and `perf/compare.py` flags nothing for ASCII titles.
- [x] `plan.md` mentions font fallback.

## Not included

- Colour emoji. They are drawn in one colour if a font for that is installed, as fontconfig prefers those here.
- Right-to-left text and joined letters: see [0004](0004-right-to-left-text.md).
- Matching: see [0003](0003-ignore-case-and-accents.md).
