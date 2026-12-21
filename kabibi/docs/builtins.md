# Built-in Search & Stream Tools (`sed`, `grep`, `rg`)

Kabibi embeds pure-Go, reentrant `sed`, `grep`, and `rg` under `u-root/cmds/core/` (invoked via `Main(ctx, ioEnv, args...)` per [uroot.md](uroot.md)) backed by the shared `mohabbat/regast` regex engine.

## 1. Shared Byte-Preserving Regex Engine (`mohabbat/regast`)

`mohabbat/regast` forks Go's `regexp` parser, compiler, one-pass engine, NFA, and bit-state matcher so byte slices (`[]byte`) are the canonical subject and pattern input without converting to strings:

- **Invalid UTF-8 sentinels:** Valid UTF-8 decodes as Unicode runes; each invalid input byte maps to a distinct internal sentinel rune above `unicode.MaxRune` (at most 256). Sentinels participate in `.`, negated character classes, repetitions, captures, and explicit invalid-byte literals/escapes; they are excluded from Unicode-positive classes and **never leak into output**—all match and capture indices refer to byte offsets in the original slice.
- **Explicit dialects (no silent fallback on unsupported/invalid syntax):**
  - POSIX BRE (`-G`), ERE (`-E`), fixed strings (`-F`), ripgrep Unicode defaults, and practical PCRE (`-P`, including `\1`–`\9` backreferences parsed at top level so `\10` is `\1` + literal `'0'`, plus leading lookahead/lookbehind assertions).
  - C/POSIX byte mode treats each byte as an ordinary character rather than applying UTF-8 decoding.

## 2. `sed`

Modeled after MIT-licensed `uutils/sed` (flat opcode ASTs, reusable Pattern/Hold `[]byte` buffers cleared with `buf[:0]` between lines, BRE/ERE translation onto `regast`). The `e` and `s///e` commands execute through Kabibi's injected in-process shell runner rather than spawning a host shell.

## 3. `grep` & `rg`

- **Exit codes & streams:** `0` match, `1` no match, `2` usage/pattern/I/O error; diagnostics go to stderr; closed downstream pipes terminate cleanly. Context cancellation maps to the repository's cancellation status.
- **`grep`:** Default BRE, `-E` ERE, `-F` fixed, `-P` PCRE, repeatable `-e`/`-f` (`-f -` reads stdin), `-i`/`-v`/`-w`/`-x`, `-c`/`-l`/`-L`/`-q`/`-s`/`-o`/`-n`/`-b`/`-H`/`-h`/`-m`, `-A`/`-B`/`-C`, `-r`/`-R`, `--include`/`--exclude`/`--exclude-dir`, `--null`/`-Z`, and binary detection (`-a`/`-I`/`--binary-files`).
- **`rg`:** Recursive traversal honoring `.gitignore`/`.ignore`/`.rgignore`, `.git/info/exclude`, and global Git excludes; `-g`/`--glob-case-insensitive`, `-t` types, `--hidden`/`--no-ignore`, `--maxdepth`, `-A`/`-B`/`-C`, `-c`/`-o`/`--files`/`--files-without-match`, `--json` (`begin`/`match`/`end`/`summary`), `--stats`, `-0`, `-U` multiline, `-P` PCRE, and `-z`/`--search-zip` (gzip, bzip2, xz, lz4, lzma, zstd).
