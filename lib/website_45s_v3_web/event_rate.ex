defmodule Website45sV3Web.EventRate do
  @moduledoc """
  Bounds how fast one page may send events to its LiveView.

  nginx counts connections and the lobby counts joins, but a page that is
  already at a table can send events over its socket as fast as it likes,
  and each is a call into the game. `attach/1` puts a hook in front of the
  view's `handle_event/3` that lets `@per_second` through, with `@burst` at
  once for a flurry of taps, and drops the rest unanswered. No person taps
  that fast: the fastest run of taps in a game (choosing five cards and
  confirming) is six events.

  The first drop on a page is logged, with the view and the event.
  """

  require Logger

  import Phoenix.LiveView, only: [attach_hook: 4, put_private: 3]

  @per_second 20
  @burst 40

  @doc "Limits the events of `socket`'s page from here on."
  def attach(socket) do
    socket
    |> put_private(:event_rate, {@burst * 1.0, now(), false})
    |> attach_hook(:event_rate, :handle_event, &handle_event/3)
  end

  defp handle_event(event, _params, socket) do
    {tokens, at, said?} = socket.private.event_rate
    now = now()

    case take(tokens, now - at) do
      {:ok, tokens} ->
        {:cont, put_private(socket, :event_rate, {tokens, now, said?})}

      :over ->
        if not said? do
          Logger.warning(
            "#{inspect(socket.view)}: events over #{@per_second} a second dropped, " <>
              "first #{inspect(event)}"
          )
        end

        {:halt, put_private(socket, :event_rate, {refill(tokens, now - at), now, true})}
    end
  end

  @doc """
  One event taken from a bucket holding `tokens`, `elapsed_ms` after it was
  last touched: `{:ok, tokens_left}` or `:over`.
  """
  def take(tokens, elapsed_ms) do
    case refill(tokens, elapsed_ms) do
      tokens when tokens >= 1 -> {:ok, tokens - 1}
      _ -> :over
    end
  end

  defp refill(tokens, elapsed_ms),
    do: min(@burst * 1.0, tokens + max(elapsed_ms, 0) * @per_second / 1000)

  defp now, do: System.monotonic_time(:millisecond)
end
