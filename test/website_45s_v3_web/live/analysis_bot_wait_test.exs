defmodule Website45sV3Web.AnalysisBotWaitTest do
  # Not async: sets how long a strong bot waits for the browser.
  use Website45sV3Web.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Engine
  alias Website45sV3Web.AnalysisLiveTest

  @moduletag weights: "team4"

  setup do
    previous = Application.get_env(:website_45s_v3, :analysis_bot_wait_ms)
    Application.put_env(:website_45s_v3, :analysis_bot_wait_ms, 0)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:website_45s_v3, :analysis_bot_wait_ms, previous),
        else: Application.delete_env(:website_45s_v3, :analysis_bot_wait_ms)
    end)
  end

  test "a strong bot the browser never answers plays the site bot's move", %{conn: conn} do
    view = AnalysisLiveTest.strong_game(conn)
    assert_push_event(view, "analysis:eval", %{id: _})

    {:ok, state} = Engine.replay(AnalysisLiveTest.strong_setup(), [])
    assert [first | _] = AnalysisLiveTest.game_actions(view)
    assert first == Advisor.move(state, 1, [])
  end
end
