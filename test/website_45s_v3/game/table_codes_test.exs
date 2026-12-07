defmodule Website45sV3.Game.TableCodesTest do
  use Website45sV3.DataCase, async: false

  alias Website45sV3.Game.GameLog
  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.TableCodes

  defp put(code, days_ago) do
    at = DateTime.utc_now() |> DateTime.add(-days_ago, :day) |> DateTime.truncate(:second)
    Repo.insert!(%TableCodes{code: code, last_used_at: at})
  end

  test "a remembered code is known; anything else is not" do
    refute TableCodes.known?("KWPX")
    assert TableCodes.remember("KWPX") == :ok
    assert TableCodes.known?("KWPX")
    refute TableCodes.known?("BCDF")

    # Not codes: nothing is kept for them.
    uuid = Ecto.UUID.generate()
    assert TableCodes.remember(uuid) == :ok
    refute TableCodes.known?(uuid)
    refute TableCodes.known?(nil)
    assert Repo.aggregate(TableCodes, :count) == 1
  end

  test "a code is kept thirty days from when it was last used" do
    put("KWPX", 29)
    put("BCDF", 31)
    assert TableCodes.known?("KWPX")
    refute TableCodes.known?("BCDF")

    # Using it again starts its thirty days over; the lapsed one is dropped.
    TableCodes.remember("KWPX")
    assert [%{code: "KWPX", last_used_at: at}] = Repo.all(TableCodes)
    assert DateTime.diff(DateTime.utc_now(), at) < 5
  end

  test "past the most that are kept, the codes unused longest go first" do
    Application.put_env(:website_45s_v3, :max_table_codes, 3)
    on_exit(fn -> Application.delete_env(:website_45s_v3, :max_table_codes) end)

    for {code, days} <- [{"BBBB", 20}, {"CCCC", 10}, {"DDDD", 5}, {"FFFF", 1}],
        do: put(code, days)

    TableCodes.remember("GGGG")

    assert Repo.all(from c in TableCodes, select: c.code, order_by: c.code) ==
             ["DDDD", "FFFF", "GGGG"]
  end

  test "a new table's code is no open lobby's and no remembered table's" do
    code = TableCodes.fresh()
    assert TableCode.valid?(code)
    refute TableCodes.known?(code)
    refute PrivateQueueManager.queue_exists?(code)
  end

  test "a finished game names its table's code while the code is remembered" do
    log = fn game, queue, lobby ->
      Repo.insert!(%GameLog{
        game_name: game,
        queue: queue,
        lobby: lobby,
        player_usernames: ["A", "B", "C", "D"]
      })
    end

    log.("GAME1", "private", "KWPX")
    log.("GAME2", "private", "BCDF")
    log.("GAME3", "public", nil)
    log.("GAME4", "private", "8a0d3b4f")
    TableCodes.remember("KWPX")

    assert TableCodes.of_game("GAME1") == "KWPX"
    assert TableCodes.of_game("GAME2") == nil
    assert TableCodes.of_game("GAME3") == nil
    assert TableCodes.of_game("GAME4") == nil
    assert TableCodes.of_game("NOGAME") == nil
  end
end
