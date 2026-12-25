def reuseAllowed (_inside ready tools : Bool) : Bool :=
  ready && tools

theorem ready_tools_are_reused :
    reuseAllowed true true true = true := by
  decide

theorem reuse_outside_the_image_is_refused :
    reuseAllowed false true true = false := by
  decide
