A build list line that ends in an invalid UTF-8 tail is kept as written.
Before this change, trimming such a line stopped the process.
