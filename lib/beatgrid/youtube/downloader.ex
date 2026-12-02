defmodule Beatgrid.YouTube.Downloader do
  @moduledoc """
  Lists video metadata for review and downloads one confirmed video at a time.
  """
  @type item :: %{
          path: String.t(),
          title: String.t(),
          url: String.t(),
          views: integer() | nil,
          upload_date: String.t() | nil
        }
  @type entry :: %{
          required(:id) => String.t(),
          required(:title) => String.t(),
          required(:url) => String.t(),
          required(:playlist_title) => String.t() | nil,
          optional(:channel) => String.t() | nil,
          optional(:duration_s) => non_neg_integer() | nil
        }

  @callback download(url :: String.t(), dest_dir :: String.t()) ::
              {:ok, [item()]} | {:error, term()}

  @callback list_entries(url :: String.t()) :: {:ok, [entry()]} | {:error, term()}
end
