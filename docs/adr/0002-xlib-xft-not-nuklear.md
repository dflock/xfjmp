# Hand-drawn UI on Xlib + Xft instead of Nuklear

The UI is drawn directly with Xlib and Xft/fontconfig from Zig, without an immediate-mode UI library. The original plan proposed Nuklear, but its Xlib backend renders text with X core fonts (no antialiasing), and getting good text from it means using the rawfb backend plus stb_truetype and blitting with XShm ourselves. Our whole UI is one text field and one highlighted list, so a UI library saves little, and Xft gives native antialiased system fonts with the fewest dependencies.
