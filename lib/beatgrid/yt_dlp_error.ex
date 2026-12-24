defmodule Beatgrid.YtDlpError do
  @moduledoc """
  Classifies a failed yt-dlp run into the domain error (`Beatgrid.Error`) the
  download workers branch on. One home for the tool's error-string knowledge,
  shared by both adapters (tracks and mixes) — the workers match on `code`,
  never on yt-dlp's prose.

  A 429 and YouTube's session limit (up to an hour) often *also* print "Video
  unavailable" (the unavailability is the rate limit talking), so rate-limit is
  checked first. The permanent list is curated from real failures — deliberately
  specific phrases, so a "temporarily unavailable" or a missing audio format
  still retries instead of being cancelled.
  """

  alias Beatgrid.Error

  # Opens both rate-limit messages; a stored error is recognized by it.
  @rate_limited "O YouTube limitou os downloads"

  # Genuinely permanent yt-dlp refusals — retrying burns every attempt for
  # nothing (76 real jobs did exactly that before "Private video" & friends
  # were listed).
  @permanent [
    "Video unavailable",
    "This video is unavailable",
    "This video is not available",
    "This track is not available",
    "Private video",
    "no longer available",
    "removed by the uploader",
    "account associated with this video has been terminated",
    "Sign in to confirm your age"
  ]

  @doc "The classified domain error for a nonzero yt-dlp exit."
  @spec from_exit(integer(), String.t()) :: Error.t()
  def from_exit(code, out) do
    details = %{exit_code: code, output: String.slice(out, -1000, 1000)}

    cond do
      # Only yt-dlp's own HTTP report: a bare "429" also turns up in temp paths and ids.
      http_rate_limit?(out) ->
        Error.new(
          :rate_limited,
          @rate_limited <> " (429). Aguarde a próxima tentativa.",
          details
        )

      out =~ "This content isn't available, try again later" ->
        Error.new(
          :rate_limited,
          @rate_limited <> " desta conexão por até uma hora. Aguarde a próxima tentativa.",
          details
        )

      out =~ "not a bot" or out =~ "captcha challenge" ->
        Error.new(
          :verification_required,
          "O YouTube pediu verificação. Importe um arquivo local ou tente mais tarde.",
          details
        )

      out =~ "HTTP Error 403" ->
        Error.new(
          :download_denied,
          "O YouTube recusou o áudio (403). Confira a versão do yt-dlp e tente novamente.",
          details
        )

      out =~ "Requested format is not available" ->
        Error.new(
          :format_unavailable,
          "O yt-dlp não encontrou o áudio deste link. Atualize o yt-dlp e tente novamente.",
          details
        )

      Enum.any?(@permanent, &String.contains?(out, &1)) ->
        Error.new(:video_unavailable, "O vídeo está privado, restrito ou indisponível.", details)

      true ->
        Error.new(
          :yt_dlp_exit,
          "O yt-dlp encerrou com código #{code}. Consulte os detalhes da tarefa.",
          details
        )
    end
  end

  @doc "Whether a stored error contains a classified rate-limit message or yt-dlp's HTTP report."
  @spec persisted_rate_limit?(String.t()) :: boolean()
  def persisted_rate_limit?(message),
    do: message =~ @rate_limited or http_rate_limit?(message)

  defp http_rate_limit?(output),
    do: output =~ ~r/HTTP Error 429\b/ or output =~ "Too Many Requests"
end
