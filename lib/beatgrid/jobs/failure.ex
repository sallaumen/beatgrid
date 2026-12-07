defmodule Beatgrid.Jobs.Failure do
  @moduledoc """
  Why a job gave up, as a stable cause code read from what Oban recorded.

  A worker that stamps `meta["failure"]` is read first. Otherwise the cause is
  parsed from Oban's printed result, which is the only place the reason lives
  today. Unknown text is never guessed: it is `:unclassified` and the technical
  error stays available to the caller.
  """

  @type code ::
          :file_missing
          | :video_unavailable
          | :preview_changed
          | :youtube_forbidden
          | :unclassified
  @type t :: %{code: code(), message: String.t() | nil}

  # Printed reasons are matched as strings, never turned into atoms.
  @codes %{
    "file_missing" => :file_missing,
    "enoent" => :file_missing,
    "video_unavailable" => :video_unavailable,
    "preview_changed" => :preview_changed
  }

  @doc "The cause of a job's latest failure; the message is the domain error's own pt-BR text."
  @spec cause(Oban.Job.t()) :: t()
  def cause(%Oban.Job{meta: meta, errors: errors}) do
    text = last_error(errors)

    code =
      @codes[is_map(meta) && meta["failure"]] || @codes[printed_reason(text)] || forbidden(text)

    %{code: code, message: printed_message(text)}
  end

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
