defmodule Website45sV3.Game.BotSupervisor do
  @moduledoc """
  Supervises `BotPlayerServer` processes, one per bot seat, started on demand
  and stopped when the bot's game ends. `RateLimiter.check_bot_spawn/1`
  bounds bots per network; `max_bots/0` is only a backstop against runaway
  growth, enforced by the supervisor itself (`max_children`) so concurrent
  requests cannot race past it.
  """
  use DynamicSupervisor

  alias Website45sV3.Game.GameSupervisor

  # Bots still waiting in a lobby, on top of those playing.
  @waiting_bots 100

  def start_link(_args) do
    DynamicSupervisor.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(:ok) do
    DynamicSupervisor.init(strategy: :one_for_one, max_children: max_bots())
  end

  @doc """
  Room for three bots at every game the server allows (most games are one
  person against three bots), so the game caps are what a busy server
  runs into, not this. Read once, when the supervisor starts.
  """
  def max_bots, do: 3 * GameSupervisor.max_games() + @waiting_bots

  # `requester` is the session user_id that asked for the bot; it is stored
  # in the bot's presence metadata so the lobby can cap bots per requester,
  # and a public bot leaves the queue with its requester. `seat` is the
  # private lobby seat the bot asks for (nil: the first open one).
  def start_bot(display_name, requester \\ nil) when is_binary(display_name) do
    start_child({:public, display_name, requester})
  end

  def start_private_bot(private_id, display_name, requester \\ nil, seat \\ nil) do
    start_child({:private, private_id, display_name, requester, seat})
  end

  def bot_count do
    DynamicSupervisor.count_children(__MODULE__).active
  end

  defp start_child(arg) do
    case DynamicSupervisor.start_child(__MODULE__, {Website45sV3.Game.BotPlayerServer, arg}) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, :max_children} ->
        {:error, :too_many_bots}

      # The bot refused to start because the queue would not take it (the
      # lobby is gone, or it is rate limited). Unwrap the supervisor's
      # shutdown tuple so callers see the reason itself.
      {:error, {:shutdown, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
