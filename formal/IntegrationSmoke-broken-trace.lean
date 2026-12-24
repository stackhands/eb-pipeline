def stubTrace : String :=
  "list\ntransaction repo.example\nsync --marker\n"

theorem stub_trace_publishes :
    stubTrace = "list\ntransaction repo.example\nsync --marker\npublish repo.example\n" := by
  decide
