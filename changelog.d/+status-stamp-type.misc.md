`status` reads each run directory's type from the directory listing.
A directory the listing already typed stays in the list without another stat.
`status` stats a run directory when the listing type is unknown.
A known file or symbolic link stays out of the list without a stat.
The README, the contributing page and `formal/COVERAGE.md` say how to run `zig build formal` and what it needs.
