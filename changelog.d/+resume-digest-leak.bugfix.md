`digestFromLog` releases the log text, the hash file and a formatted OS error before it returns.
`load` releases a formatted OS error on a failed read of the result.
Before this change, both leaked that memory.
