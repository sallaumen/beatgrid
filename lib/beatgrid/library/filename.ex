defmodule Beatgrid.Library.Filename do
  @moduledoc "Fits generated audio names to the filesystem component and catalogue path."
  alias Beatgrid.Error

  @limit 255

  @doc "Preserves a prefix of both the credit and title, together with the extension."
  @spec canonical(String.t(), String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def canonical(artist, title, ext, dir, version \\ 1) do
    ending = if version == 1, do: ext, else: " (#{version})" <> ext
    fit_credit(clean(artist), clean(title), ending, budget(dir))
  end

  defp fit_credit(artist, title, ending, room) do
    name = String.trim(artist <> " - " <> title) <> ending

    if fits?(name, room) do
      {:ok, name}
    else
      shorten_credit(artist, title, ending, room)
    end
  end

  defp shorten_credit(artist, title, ending, room) do
    with {first_artist, artists} <- String.next_grapheme(artist),
         {first_title, titles} <- String.next_grapheme(title),
         {bytes, chars} = left <- remaining(room, first_artist <> " - " <> first_title <> ending),
         true <- bytes >= 0 and chars >= 0 do
      # Split the remaining space and return unused capacity from either short field.
      artist_share = take_prefix(artists, {div(bytes, 2), div(chars, 2)})
      title_tail = take_prefix(titles, remaining(left, artist_share))
      artist_tail = take_prefix(artists, remaining(left, title_tail))
      {:ok, first_artist <> artist_tail <> " - " <> first_title <> title_tail <> ending}
    else
      _ -> too_long()
    end
  end

  @doc "Recognizes a generated version, including pending names from before directory limits."
  @spec version(String.t(), String.t(), String.t(), String.t(), String.t()) :: pos_integer() | nil
  def version(artist, title, ext, dir, name) do
    original = String.trim(clean(artist) <> " - " <> clean(title)) <> ext

    if name == original or canonical(artist, title, ext, dir) == {:ok, name} do
      1
    else
      with [digits] <-
             Regex.run(~r/ \((\d+)\)$/, Path.basename(name, ext), capture: :all_but_first),
           n = String.to_integer(digits),
           true <- n >= 2 and canonical(artist, title, ext, dir, n) == {:ok, name},
           do: n,
           else: (_ -> nil)
    end
  end

  @doc "The stem, collision number (1 when there is none) and extension of a file name."
  @spec split_number(String.t()) :: {String.t(), non_neg_integer(), String.t()}
  def split_number(name) do
    ext = Path.extname(name)
    base = Path.basename(name, ext)

    case Regex.run(~r/^(.*) \((\d+)\)$/, base) do
      [_, stem, number] -> {stem, String.to_integer(number), ext}
      _ -> {base, 1, ext}
    end
  end

  @doc "Whether `name` is still `original`, or that name with the number a collision gave it."
  @spec same_name?(String.t(), String.t()) :: boolean()
  def same_name?(name, original) do
    {stem, number, ext} = split_number(name)
    match?({^stem, first, ^ext} when first <= number, split_number(original))
  end

  @doc "Checks a literal review target without modifying the DJ's edit."
  @spec check_path(String.t()) :: :ok | {:error, Error.t()}
  def check_path(rel) do
    if byte_size(Path.basename(rel)) <= @limit and codepoints(rel) <= @limit,
      do: :ok,
      else: too_long()
  end

  defp too_long,
    do:
      {:error,
       Error.new(:filename_too_long, "The folder leaves too little space for the filename")}

  defp clean(text) do
    text
    |> to_string()
    |> String.replace(~r/[\/\\:*?"<>|]/u, "-")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp budget("."), do: {@limit, @limit}
  defp budget(dir), do: {@limit, @limit - codepoints(dir) - 1}
  defp codepoints(text), do: length(String.to_charlist(text))
  defp remaining({bytes, chars}, text), do: {bytes - byte_size(text), chars - codepoints(text)}
  defp fits?(text, {bytes, chars}), do: byte_size(text) <= bytes and codepoints(text) <= chars

  defp take_prefix(text, room), do: take_prefix(text, room, [])
  defp take_prefix("", _room, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp take_prefix(text, room, acc) do
    {g, rest} = String.next_grapheme(text)

    if fits?(g, room),
      do: take_prefix(rest, remaining(room, g), [g | acc]),
      else: acc |> Enum.reverse() |> IO.iodata_to_binary()
  end
end
