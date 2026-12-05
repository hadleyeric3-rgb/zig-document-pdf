# zig-document-pdf

Initial source drop for a dependency-free Termux/Zig document-to-PDF tool.

## Target
- Zig 0.17.1
- Termux / Android ARM64
- No libc and no third-party libraries
- No camera interface or camera permissions

## Current implementation boundary

This is an early, deliberately limited source drop, **not the completed scanner/merger**.

Implemented in this draft:
- Reads JPEG and PNG files from paths.
- Parses JPEG dimensions and embeds the original JPEG bitstream using `/DCTDecode`.
- Parses 8-bit grayscale, RGB, grayscale+alpha, and RGBA PNG IDAT data and embeds the zlib stream using PDF PNG predictor parameters.
- Writes one valid one-page PDF per input image.

Not implemented yet:
- Combining multiple images into one multi-page PDF.
- Importing/merging existing PDFs.
- Page preview, crop, perspective correction, rotate, reorder, remove.
- PNG alpha compositing; alpha-bearing PNGs may not render correctly in all PDF viewers.
- Palette PNG, interlaced PNG, non-8-bit PNG.
- EXIF orientation handling.
- PDF page preservation.

The command currently writes `OUTPUT_PREFIX.1.pdf`, `OUTPUT_PREFIX.2.pdf`, etc. This is intentional so the first compile/debug cycle can validate the image parser and PDF writer before adding the page-tree merge layer.

## Build

```sh
zig build -Doptimize=ReleaseFast
```

## Run

```sh
./zig-out/bin/zig-document-pdf scanned page1.jpg page2.png
```

Outputs:
- `scanned.1.pdf`
- `scanned.2.pdf`

## Notes

This archive is a development starting point. It has not been compiled with the user's local Zig 0.17.1 toolchain. Please send the complete build output from Termux for the first compatibility pass.
