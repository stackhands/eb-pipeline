import ComparatorChallenges.Model

/-
  Trusted statements for Archive.
  The solution module FuzzInputs proves these statements.
-/

theorem gzip_round_trip_agrees (t : Tar) :
    archiveCheck .tarGz (.gzip t) = archiveCheck .tar (.plain t) := by
  sorry

theorem gunzip_refuses_non_gzip :
    archiveCheck .tarGz .notGzip = false := by
  sorry

theorem gunzip_refuses_trailing_bytes (t : Tar) :
    archiveCheck .tarGz (.gzipTrailing t) = false := by
  sorry
