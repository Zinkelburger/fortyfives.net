defmodule Website45sV3Web.RootIcons do
  @moduledoc """
  Answers the home-screen icon at the site root.

  iOS fetches `/apple-touch-icon.png` and `/apple-touch-icon-precomposed.png`
  (older versions also sized names such as `/apple-touch-icon-120x120.png`)
  without reading the page, so the `<link rel="apple-touch-icon">` in the
  layouts never reaches it. The picture lives under `/images/`; this plug
  points those root names at it. It runs before `Plug.Static` in the
  endpoint, which then serves the file with its usual headers.

  The picture has no transparency: iOS paints transparent corners black.
  `/images/apple-touch-icon.png` is the round logo the emails show.
  """
  @behaviour Plug

  @name ~r/\Aapple-touch-icon(-\d+x\d+)?(-precomposed)?\.png\z/
  @icon ["images", "home-screen-icon.png"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: method, path_info: [name]} = conn, _opts)
      when method in ["GET", "HEAD"] do
    if name =~ @name, do: %{conn | path_info: @icon}, else: conn
  end

  def call(conn, _opts), do: conn
end
