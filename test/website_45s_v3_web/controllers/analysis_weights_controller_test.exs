defmodule Website45sV3Web.AnalysisWeightsControllerTest do
  use Website45sV3Web.ConnCase, async: true

  alias Website45sV3.Analysis.Advisor
  alias Website45sV3.Analysis.Net
  alias Website45sV3.Analysis.Variant

  @tag weights: "team4"
  test "serves a variant's weights under a name that changes with them, cached for good", %{
    conn: conn
  } do
    path = Advisor.weights_path(Variant.get!("team4"))
    assert path =~ ~r"^/analysis/weights/team4-[0-9a-f]{16}\.bin$"

    conn = get(conn, path)
    assert conn.status == 200
    assert conn.resp_body == File.read!(Net.weights_file("team4").path)
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    assert get_resp_header(conn, "content-type") == ["application/octet-stream"]
    assert get_resp_header(conn, "set-cookie") == []
  end

  test "weights replaced on disk no longer have the name the app knows" do
    path = Path.join(System.tmp_dir!(), "weights_#{System.unique_integer([:positive])}.bin")
    File.write!(path, "old")
    on_exit(fn -> File.rm(path) end)
    weights = %{path: path, stat: weights_stat(path)}
    assert Net.current?(weights)

    File.write!(path, "newer")
    refute Net.current?(weights)
    File.rm!(path)
    refute Net.current?(weights)
  end

  defp weights_stat(path) do
    %{size: size, mtime: mtime, inode: inode} = File.stat!(path, time: :posix)
    {size, mtime, inode}
  end

  test "any other name is not found", %{conn: conn} do
    for name <- ~w(team4-0000000000000000.bin team4.bin ct7-0000000000000000.bin x) do
      assert get(conn, "/analysis/weights/" <> name).status == 404
    end

    assert get(conn, "/analysis/weights/..%2Fteam4.bin").status == 404
    assert get(conn, "/analysis/weights/..%2F..%2Fconfig%2Fprod.exs-x").status == 404
  end
end
