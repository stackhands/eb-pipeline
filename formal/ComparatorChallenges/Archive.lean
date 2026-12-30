import ComparatorChallenges.Model

theorem gzip_round_trip_agrees (t : Tar) :
    archiveCheck .tarGz (.gzip t) = archiveCheck .tar (.plain t) := by
  cases t <;> decide

theorem gunzip_refuses_non_gzip :
    archiveCheck .tarGz .notGzip = false := by
  decide

theorem gunzip_refuses_trailing_bytes (t : Tar) :
    archiveCheck .tarGz (.gzipTrailing t) = false := by
  cases t <;> decide
