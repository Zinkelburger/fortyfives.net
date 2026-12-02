# The analysis board's trained weights are not in git (they come from the
# private Frank-45s-Opus repo); tests that need a missing file are skipped.
weights = ~w(team4 ct2 ct3 ct4 ct5 ct6)

missing =
  Enum.reject(
    weights,
    &File.regular?(Path.join(Website45sV3.Analysis.Net.weights_dir(), &1 <> ".bin"))
  )

exclude = Enum.map(missing, &{:weights, &1}) ++ if(missing == [], do: [], else: [weights: "all"])

# Every test's visitor comes from one address, and the tests of the game cap
# fill the server: the per-network seat limit is tested on its own
# (network_seats_test.exs, queue_live_test.exs) and off for the rest.
Application.put_env(:website_45s_v3, :network_seats, enabled: false)

# A game stopping writes its log before its monitors hear of it; on a busy
# machine that takes longer than the default 100 ms.
ExUnit.start(capture_log: true, exclude: exclude, assert_receive_timeout: 1_000)
Ecto.Adapters.SQL.Sandbox.mode(Website45sV3.Repo, :manual)
