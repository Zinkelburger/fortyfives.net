defmodule Website45sV3Web.StaticFilesTest do
  @moduledoc """
  Files that phones, browsers and crawlers ask for by a fixed name, and the
  pictures the pages name, must all answer. A 404 here never shows on the
  page; it only shows in the access log.
  """
  use Website45sV3Web.ConnCase, async: true

  import Phoenix.Template, only: [render_to_string: 4]

  @static_dir Path.expand("../../priv/static", __DIR__)
  @home_screen_icon Path.join(@static_dir, "images/home-screen-icon.png")

  # Built or fingerprinted by `mix assets.deploy` / `mix phx.digest`.
  defp build_output?(name) do
    name == "cache_manifest.json" or String.ends_with?(name, ".gz") or
      name =~ ~r/-[0-9a-f]{32}\./
  end

  # Local files a page points at: href/src paths and absolute fortyfives.net
  # URLs (og:image). `/assets` is left out because it only exists once built.
  defp static_refs(html) do
    statics = Website45sV3Web.static_paths() -- ["assets"]

    ~r{(?:href|src|content)="(?:https://fortyfives\.net)?(/[^"?#]+)}
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.filter(fn "/" <> path -> hd(String.split(path, "/")) in statics end)
    |> Enum.uniq()
  end

  describe "the home-screen icon at the root" do
    for name <- ~w(
          apple-touch-icon.png
          apple-touch-icon-precomposed.png
          apple-touch-icon-120x120.png
          apple-touch-icon-152x152-precomposed.png
          apple-touch-icon-180x180.png
        ) do
      test "GET /#{name} is the icon", %{conn: conn} do
        conn = get(conn, "/" <> unquote(name))

        assert response(conn, 200) == File.read!(@home_screen_icon)

        assert get_resp_header(conn, "content-type") == ["image/png"]
      end
    end

    # iOS paints transparent parts black. Byte 25 of a PNG is its colour
    # type: 2 is RGB with no alpha channel.
    test "is 180 px square with no transparency" do
      <<_::binary-16, width::32, height::32, _depth, colour_type, _::binary>> =
        File.read!(@home_screen_icon)

      assert {width, height, colour_type} == {180, 180, 2}
    end

    test "HEAD works too", %{conn: conn} do
      conn = head(conn, "/apple-touch-icon.png")

      assert response(conn, 200) == ""
      assert get_resp_header(conn, "content-type") == ["image/png"]
    end

    test "sets no session cookie", %{conn: conn} do
      assert get(conn, "/apple-touch-icon.png").resp_cookies == %{}
    end

    test "names that only look similar still get the 404 page", %{conn: conn} do
      for path <- ~w(
            /apple-touch-icon.png.bak
            /apple-touch-icon-.png
            /apple-touch-icon-big.png
            /xapple-touch-icon.png
            /rules/apple-touch-icon.png
          ) do
        assert html_response(get(conn, path), 404) =~ "Page not found"
      end
    end
  end

  describe "files asked for by name" do
    for path <- ~w(/favicon.ico /robots.txt /sitemap.xml) do
      test "GET #{path}", %{conn: conn} do
        assert response(get(conn, unquote(path)), 200) != ""
      end
    end
  end

  test "everything at the top of priv/static is served" do
    unserved =
      @static_dir
      |> File.ls!()
      |> Enum.reject(&build_output?/1)
      |> Kernel.--(Website45sV3Web.static_paths())

    assert unserved == [],
           "in priv/static but missing from Website45sV3Web.static_paths/0: #{inspect(unserved)}"
  end

  describe "pictures and icons the pages name" do
    for path <- ~w(/ /rules /play) do
      test "on #{path} all exist", %{conn: conn} do
        refs = conn |> get(unquote(path)) |> html_response(200) |> static_refs()

        assert "/images/home-screen-icon.png" in refs
        assert "/favicon.ico" in refs

        for ref <- refs do
          assert response(get(build_conn(), ref), 200), "#{unquote(path)} names #{ref}"
        end
      end
    end

    for status <- ~w(404 500) do
      test "on the #{status} page all exist" do
        refs =
          Website45sV3Web.ErrorHTML
          |> render_to_string(unquote(status), "html", [])
          |> static_refs()

        assert refs != []

        for ref <- refs do
          assert response(get(build_conn(), ref), 200), "the error page names #{ref}"
        end
      end
    end
  end
end
