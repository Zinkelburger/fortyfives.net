defmodule Website45sV3Web.AnalysisWeightsController do
  @moduledoc """
  `GET /analysis/weights/<variant>-<hash>.bin`: a trained network's weights,
  for the analysis board to evaluate in the browser
  (`Website45sV3.Analysis.Advisor`). The name carries a hash of the file, so
  it is cached for a year; any other name, including one for weights since
  replaced, is a 404, also while the app still knows them by it.
  """
  use Website45sV3Web, :controller

  alias Website45sV3.Analysis.Net

  # Reviewed: nothing from the request reaches the path. `Net.weights_file/1`
  # takes only a known variant name and builds the path itself, and the file
  # is sent only when the name asked for is exactly its name (traversal
  # attempts are in the controller's tests).
  # sobelow_skip ["Traversal.SendFile"]
  def show(conn, %{"file" => file}) do
    with [variant, _hash] <- String.split(file, "-", parts: 2),
         %{name: ^file, path: path} = weights <- Net.weights_file(variant),
         true <- Net.current?(weights) do
      conn
      |> put_resp_header("cache-control", "public, max-age=31536000, immutable")
      |> put_resp_content_type("application/octet-stream", nil)
      |> send_file(200, path)
    else
      _ -> send_resp(conn, 404, "")
    end
  end
end
