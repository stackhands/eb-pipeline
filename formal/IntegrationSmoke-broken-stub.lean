def stubRecorded (op : String) : Bool :=
  op == "list" || op == "transaction" || op == "publish" || op == "abort" || op == "nope"

theorem stub_list_is_recorded :
    stubRecorded "list" = true := by
  decide

theorem stub_unknown_is_refused :
    stubRecorded "nope" = false := by
  decide
