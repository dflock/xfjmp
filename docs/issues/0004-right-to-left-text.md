# Draw right-to-left text correctly

Status: open. Low priority, unless someone needs it.

Depends on [0002](0002-font-fallback.md): until then, these scripts mostly show as boxes.

Xft draws characters from left to right, one glyph for each, in the order they are stored. For Hebrew and Arabic that is wrong:

- **Order.** The letters of a word appear reversed. `שלום` reads backwards.
- **Joining.** Arabic letters should join and change shape depending on their neighbours. They are drawn separately.

Hindi and other Indic scripts have a related problem: some vowel signs should move, and letters should combine. This isn't about direction, but one of the options below would fix it too.

## Behaviour

- Hebrew and Arabic read correctly, including when mixed with English or numbers in one title.
- Rows stay aligned on the left, whatever the script. Only the order within the text changes.
- A long title is cut at its logical end, so its start stays visible. For right-to-left text the `…` then goes on the left.
- The query is drawn the same way. Its cursor goes where the next letter will appear.
- Matching doesn't change, as it works on the stored order.

## Options

| Option | Fixes | Notes |
| --- | --- | --- |
| **FriBidi** alone | order, and Arabic joining if the font has the older "presentation form" characters | One small library. Text still goes through Xft. |
| **FriBidi and HarfBuzz** | order, joining and Indic scripts | Draw glyphs by number, with positions from HarfBuzz. FreeType already loads HarfBuzz into the daemon here, so it may add little memory. More code. |
| **Pango** | all of it, and font fallback | Would replace most of the text code, and 0002. Brings in GLib and more libraries, so it probably costs the most memory and startup time. |

None of these has been tried or measured. Start with a spike of the first, as it is the smallest and covers Hebrew and Arabic. Text with no right-to-left letters should skip all of this, so that ordinary titles cost nothing more.

## Done when

- [ ] A spike in `docs/spikes/` records the cost of the chosen option in speed, memory and code.
- [ ] The behaviour above works, and someone who reads Hebrew or Arabic has checked it.
- [ ] `test/integration.py` covers right-to-left, mixed and cut-short titles.
- [ ] `zig build valgrind` passes, and `perf/compare.py` flags no regression for ordinary titles. If the new library goes over the `rss-kib` limit, the commit message says why it is worth it.
- [ ] The README's list of packages to build with includes any new library.

## Not included

- Mirroring the layout of the popup for right-to-left languages.
