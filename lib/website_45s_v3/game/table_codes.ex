defmodule Website45sV3.Game.TableCodes do
  @moduledoc """
  The codes of private tables, remembered after their tables close.

  A table closes a minute after its last page is gone, and a lobby nobody
  sits in is swept, but the code stays the table's: opening its link again
  opens the table again, empty and for the game it played (`variant`), for
  `@keep_days` after it was last made or
  reopened (`QueueLive`). In that time the code is not given to another
  table. They are kept in the database, which both deploy slots share, so
  a deploy forgets none.

  The codes can not run out: past `@max_kept` remembered codes (a quarter
  of the 160,000 there are) the ones unused longest are forgotten first.
  """
  use Ecto.Schema
  import Ecto.Query
  require Logger

  alias Website45sV3.Game.PrivateQueueManager
  alias Website45sV3.Game.TableCode
  alias Website45sV3.Game.Variant
  alias Website45sV3.Repo

  @keep_days 30
  @max_kept 40_000

  @primary_key {:code, :string, autogenerate: false}
  schema "table_codes" do
    field :last_used_at, :utc_datetime
    field :variant, :string
  end

  @doc "A code for a new table: no table's now, and nobody's remembered one."
  def fresh do
    code = PrivateQueueManager.new_code()
    if known?(code), do: fresh(), else: code
  end

  @doc """
  The code's table was made or opened again just now, or its players chose
  another game. Anything that is not a code (an older table's UUID) is not
  kept.
  """
  def remember(code, variant \\ Variant.default()) do
    if TableCode.valid?(code) do
      now = DateTime.truncate(DateTime.utc_now(), :second)

      Repo.insert_all(__MODULE__, [%{code: code, last_used_at: now, variant: variant.id}],
        on_conflict: {:replace, [:last_used_at, :variant]},
        conflict_target: :code
      )

      forget_old(now)
    end

    :ok
  rescue
    error ->
      Logger.warning("Table code #{inspect(code)} not remembered: #{Exception.message(error)}")
      :ok
  end

  @doc "Whether the code is a remembered table's: its link opens that table."
  def known?(code) do
    TableCode.valid?(code) and
      Repo.exists?(from c in __MODULE__, where: c.code == ^code and c.last_used_at >= ^cutoff())
  rescue
    error ->
      Logger.warning("Table code #{inspect(code)} not looked up: #{Exception.message(error)}")
      false
  end

  @doc "The game the table of this code plays, the default for one not remembered."
  def variant(code) do
    id =
      if TableCode.valid?(code),
        do: Repo.one(from c in __MODULE__, where: c.code == ^code, select: c.variant)

    Variant.get(id) || Variant.default()
  rescue
    error ->
      Logger.warning("Table code #{inspect(code)} not looked up: #{Exception.message(error)}")
      Variant.default()
  end

  @doc """
  The remembered code of the private table a game was played at, by the
  game's name, or `nil`: where a page of that game goes once it is over.
  """
  def of_game(game_name) when is_binary(game_name) do
    code =
      Repo.one(
        from g in Website45sV3.Game.GameLog,
          where: g.game_name == ^game_name and g.queue == "private",
          order_by: [desc: g.id],
          limit: 1,
          select: g.lobby
      )

    if is_binary(code) and known?(code), do: code
  rescue
    _error -> nil
  end

  def of_game(_game_name), do: nil

  defp cutoff(now \\ DateTime.utc_now()), do: DateTime.add(now, -@keep_days, :day)

  defp forget_old(now) do
    Repo.delete_all(from c in __MODULE__, where: c.last_used_at < ^cutoff(now))
    over = Repo.aggregate(__MODULE__, :count) - max_kept()

    if over > 0 do
      oldest = from c in __MODULE__, order_by: [asc: c.last_used_at], limit: ^over, select: c.code
      Repo.delete_all(from c in __MODULE__, where: c.code in subquery(oldest))
    end
  end

  defp max_kept, do: Application.get_env(:website_45s_v3, :max_table_codes, @max_kept)
end
