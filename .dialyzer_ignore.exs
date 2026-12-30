[
  # MapSet's opaque type trips Dialyzer on recent OTP, a known false
  # positive: https://github.com/elixir-lang/elixir/issues/14837
  {"lib/mix/tasks/hearth.regen.ex", :call_without_opaque}
]
