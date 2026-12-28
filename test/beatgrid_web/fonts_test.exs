defmodule BeatgridWeb.FontsTest do
  @moduledoc """
  The booth runs where there may be no internet: its typefaces come from the app itself.
  A missing file would go unnoticed, since the browser quietly draws the system's typeface.
  """
  use BeatgridWeb.ConnCase, async: true

  test "a page asks no other host for a style, a script or a typeface", %{conn: conn} do
    html = conn |> get(~p"/discotecagem") |> html_response(200) |> LazyHTML.from_document()

    asked =
      Enum.flat_map(["href", "src"], &LazyHTML.attribute(LazyHTML.query(html, "head *"), &1))

    assert asked != []
    assert Enum.reject(asked, &(&1 =~ ~r"^/[^/]")) == []
  end

  test "the app serves every typeface it declares, and its license" do
    css = File.read!("assets/css/fonts.css")
    files = ~r/url\("([^"]+)"\)/ |> Regex.scan(css, capture: :all_but_first) |> List.flatten()
    assert length(files) == 4

    for path <- files do
      conn = get(build_conn(), path)
      assert <<"wOF2", _::binary>> = response(conn, 200)
      assert response_content_type(conn, :woff2)
      # Asked for again, a page would open in the system's typeface and change under the DJ.
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    end

    for name <- ~w(SpaceGrotesk IBMPlexMono) do
      assert build_conn() |> get("/fonts/#{name}-OFL.txt") |> response(200) =~
               "SIL OPEN FONT LICENSE"
    end
  end
end
