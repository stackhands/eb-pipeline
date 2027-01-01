`eb-pipeline run --site-approvals FILE` runs a site file only when `FILE` lists the SHA-256 of its bytes.
`FILE` takes the usual lines that `sha256sum` writes, bare digests, empty lines and comment lines that start with `#`.
`run` reads the site file once, checks those bytes and uses the same bytes for the pre-start checks, the plan, the input attestation and the watch record.
A site file whose digest is not listed exits 78 before any pre-start check, and no result file is written.
An unreadable `FILE`, one larger than 1 MiB, or a malformed line exits 2.
The digest covers the bytes of the site file only.
A command that a phase starts can still read the file on disk through `EB_PIPELINE_SITE`.
Without the option, `run` keeps its plan, result and exit status.
`run --help` gains one line for the option, and the bash completion of `run` lists it.
