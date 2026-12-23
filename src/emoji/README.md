# Emoji catalog

`catalog.tsv` is derived from Unicode Emoji 17.0
[emoji-test.txt](https://www.unicode.org/Public/17.0.0/emoji/emoji-test.txt).
Copyright © 2025 Unicode, Inc. Licensed under the accompanying Unicode License V3.
The generator keeps fully-qualified entries, maps group names to picker category
identifiers and converts code point lists to UTF-8. English short names are
from the source data. No glyph artwork is bundled; the existing font fallback
renders the system's color emoji font.

To regenerate, download the pinned source file and run:

```sh
python3 tools/generate_emoji_catalog.py emoji-test.txt src/emoji/catalog.tsv
```
