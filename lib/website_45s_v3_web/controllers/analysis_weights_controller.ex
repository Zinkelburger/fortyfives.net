defmodule Website45sV3Web.AnalysisWeightsController do
  @moduledoc """
  `GET /analysis/weights/<variant>-<hash>.bin`: a trained network's weights,
  for the analysis board to evaluate in the browser
  (`Website45sV3.Analysis.Advisor`). The name carries a hash of the file, so
  it is cached for a year; any other name, including one for weights since
  replaced, is a 404.
  """
  use Website45sV3Web, :controller

  alias Website45sV3.Analysis.Net

  # The path is the server's own weights file (`Net.weights_file/1`), sent
  # only when the name asked for is exactly its name.
  # sobelow_skip ["Traversal.SendFile"]
  def show(conn, %{"file" => file}) do
    with [variant, _hash] <- String.split(file, "-", parts: 2),
         %{name: ^file, path: path} <- Net.weights_file(variant) do
      conn
      |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
      |> put_resp_content_type("application/octet-stream", nil)
      |> send_file(200, path)
    else
      _ -> send_resp(conn, 404, "")
    end
  end
end
