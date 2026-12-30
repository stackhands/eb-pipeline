Thirteen seeds from `zig/fuzz_corpus/` are byte literals and strings in `zig/fuzz_corpus.zig`.
Twelve contain binary bytes, and `empty.bin` moves because its name ends in `.bin`.
The other 31 seeds stay as plain-text files in `zig/fuzz_corpus/`.
Every seed keeps its bytes and its place in each fuzz test.
`zig build fuzz-corpus-check` refuses a binary file in `zig/fuzz_corpus/`.
It also refuses a `.bin`, `.gz` or `.tar` name in any letter case, a directory or a symlink.
Every test run under `zig build test`, `zig build fuzz-tests` and `zig build fuzz` waits for that check.
`zig build comparator` also checks `formal/StatusLines.lean`, `formal/StatusLineCount.lean` and `formal/FuzzSeeds.lean`.
