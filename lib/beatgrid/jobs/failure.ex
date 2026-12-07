defmodule Beatgrid.Jobs.Failure do
  @moduledoc """
  Why a job gave up, as a stable cause code read from what Oban recorded.

  A worker that stamps `meta["failure"]` is read first. Otherwise the cause is
  parsed from Oban's printed result, which is the only place the reason lives
  today. Unknown text is never guessed: it is `:unclassified` and the technical
  error stays available to the caller.

  Every screen that names a failure (Fila, Manutenção) reads the cause here.
  """

  @type code ::
          :file_missing
          | :video_unavailable
          | :preview_changed
          | :youtube_forbidden
          | :track_not_found
          | :track_unavailable
          | :cancelled
          | :unclassified
  @type t :: %{code: code(), message: String.t() | nil}

  # Printed reasons are matched as strings, never turned into atoms.
  @codes %{
    "file_missing" => :file_missing,
    "enoent" => :file_missing,
    "video_unavailable" => :video_unavailable,
    "preview_changed" => :preview_changed,
    "track_not_found" => :track_not_found,
    "track_unavailable" => :track_unavailable
  }

  @doc "The cause of a job's latest failure; the message is the domain error's own pt-BR text."
  @spec cause(Oban.Job.t() | %{meta: map() | nil, errors: [map()] | nil}) :: t()
  def cause(%{meta: meta, errors: errors}) do
    text = last_error(errors)
    stamp = is_map(meta) && meta["failure"]

    code =
      cond do
        stamped = @codes[stamp] -> stamped
        # A job stopped from the screen never ran, so it recorded no error.
        !stamp and errors in [nil, []] -> :cancelled
        true -> @codes[printed_reason(text)] || forbidden(text)
      end

    %{code: code, message: printed_message(text)}
  end

  @doc "The cause in the DJ's words, lower case and without a full stop, to sit in a sentence or a count."
  @spec label(code()) :: String.t()
  def label(:file_missing), do: "arquivo ausente"
  def label(:video_unavailable), do: "vídeo indisponível"
  def label(:preview_changed), do: "faixa mudou durante a análise"
  def label(:youtube_forbidden), do: "YouTube recusou o áudio"
  def label(:track_not_found), do: "faixa removida"
  def label(:track_unavailable), do: "faixa fora da biblioteca"
  def label(:cancelled), do: "cancelada antes de começar"
  def label(:unclassified), do: "erro não classificado"

  defp last_error(errors) do
    case List.last(errors || []) do
      %{"error" => error} when is_binary(error) -> error
      _ -> ""
    end
  end

  defp printed_reason(text) do
    case Regex.run(~r/%Beatgrid\.Error\{code: :(\w+)|\{:(?:cancel|error|discard), :(\w+)\}/, text) do
      [_, code] -> code
      [_, "", code] -> code
      _ -> nil
    end
  end

  defp forbidden(text) do
    if text =~ ~r/HTTP Error 403|403: Forbidden/, do: :youtube_forbidden, else: :unclassified
  end

  defp printed_message(text) do
    case Regex.run(~r/%Beatgrid\.Error\{code: :\w+, message: "((?:[^"\\]|\\.)*)"/, text) do
      [_, message] -> message
      _ -> nil
    end
  end
end
