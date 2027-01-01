/-
  Data invariants for listingKeeps in zig/summary.zig.
-/
import ComparatorChallenges.StampTypeModel

theorem listed_directory_stays (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.dir statedIsDir statFailed = true := by
  rfl

theorem listed_file_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.reg statedIsDir statFailed = false := by
  rfl

theorem listed_link_leaves (statedIsDir : Bool) (statFailed : Bool) :
    keepsName DirType.lnk statedIsDir statFailed = false := by
  rfl

theorem unknown_uses_stat (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir false = statedIsDir := by
  rfl

theorem unknown_stat_failure (statedIsDir : Bool) :
    keepsName DirType.unknown statedIsDir true = false := by
  rfl
