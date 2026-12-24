defmodule Beatgrid.YtDlpErrorTest do
  use ExUnit.Case, async: true

  alias Beatgrid.Error
  alias Beatgrid.YtDlpError

  test "a refused audio download carries the HTTP status and a recovery hint" do
    error =
      YtDlpError.from_exit(1, "ERROR: unable to download video data: HTTP Error 403: Forbidden")

    assert %Error{code: :download_denied} = error
    assert error.message =~ "403"
    assert error.message =~ "yt-dlp"
  end

  test "a rate limit retains the HTTP status in the displayed error" do
    error = YtDlpError.from_exit(1, "HTTP Error 429: Too Many Requests")

    assert %Error{code: :rate_limited} = error
    assert error.message =~ "429"
    assert error.details.exit_code == 1
  end

  test "a 429 inside a path or an id is not a rate limit" do
    out = "sh: /tmp/beatgrid-a429b/not-installed: not found\nvideo id x429y"
    assert %Beatgrid.Error{code: :yt_dlp_exit} = YtDlpError.from_exit(127, out)
  end

  test "rate limit wins even when yt-dlp also claims the video is unavailable" do
    out =
      "WARNING: [youtube] Unable to download webpage: HTTP Error 429: Too Many Requests\n" <>
        "ERROR: [youtube] x: Video unavailable. This video is not available\n"

    assert %Error{code: :rate_limited} = YtDlpError.from_exit(1, out)
  end

  test "YouTube's session limit is a rate limit, not a dead video" do
    out =
      "ERROR: [youtube] x: Video unavailable. This content isn't available, try again later. " <>
        "The current session has been rate-limited by YouTube for up to an hour. It is " <>
        "recommended to use `-t sleep` to add a delay between video requests\n"

    assert %Error{code: :rate_limited} = error = YtDlpError.from_exit(1, out)
    assert error.message =~ "até uma hora"
    assert YtDlpError.persisted_rate_limit?("** (Beatgrid.Error) " <> error.message)
  end

  test "a missing audio format is a downloader problem that asks for a yt-dlp update" do
    out =
      "WARNING: [youtube] x: n challenge solving failed: Some formats may be missing.\n" <>
        "ERROR: [youtube] x: Requested format is not available. Use --list-formats for a list\n"

    assert %Error{code: :format_unavailable} = error = YtDlpError.from_exit(1, out)
    assert error.message =~ "Atualize o yt-dlp"
  end

  test "a warning that something else is not available does not condemn the link" do
    out =
      "WARNING: [soundcloud] 1: Original download format is not available\n" <>
        "ERROR: [soundcloud] 1: Unable to download JSON metadata: The read operation timed out\n"

    assert %Error{code: :yt_dlp_exit} = YtDlpError.from_exit(1, out)
  end

  test "a captcha challenge is a verification request, not a dead video" do
    out =
      "ERROR: [youtube] x: Video unavailable. " <>
        "YouTube is requiring a captcha challenge before playback\n"

    assert %Error{code: :verification_required} = YtDlpError.from_exit(1, out)
  end

  test "each curated permanent refusal classifies as unavailable" do
    for phrase <- [
          "Video unavailable",
          "[youtube] BaW_jenozKc: This video is unavailable",
          "This track is not available",
          "Private video",
          "no longer available",
          "removed by the uploader",
          "account associated with this video has been terminated",
          "Sign in to confirm your age"
        ] do
      assert %Error{code: :video_unavailable} = YtDlpError.from_exit(1, "ERROR: #{phrase}"),
             "expected #{inspect(phrase)} to classify as :video_unavailable"
    end
  end

  test "a temporary unavailability is NOT permanent — generic exit, retried" do
    error = YtDlpError.from_exit(1, "ERROR: This video is temporarily unavailable")

    assert %Error{code: :yt_dlp_exit} = error
    assert error.details.output =~ "temporarily"
  end

  test "anything else is a generic exit carrying code and output" do
    assert %Error{code: :yt_dlp_exit, details: %{exit_code: 127, output: "boom"}} =
             YtDlpError.from_exit(127, "boom")
  end
end
