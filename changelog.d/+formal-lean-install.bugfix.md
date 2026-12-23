`zig build formal` runs `lean --version` in `formal/` before any Lean run.
Each Lean run waits for that install run to exit 0.
