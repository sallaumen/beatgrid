defmodule Beatgrid.Playback do
  @moduledoc """
  Backend-owned playback parameters (single source of truth), consumed by the
  global player hook via data attributes. Kept here — not hardcoded in JS — so the
  rule can be changed/consulted from the backend.
  """

  alias Beatgrid.Playback.NowPlaying
  alias Beatgrid.Playback.QuietMode

  @preview_offset_ms 20_000
  @preview_min_duration_ms 25_000

  # ── Now-playing pointer (app-wide) ──────────────────────────────────────────

  @doc "Current now-playing pointer `%{track_id, set_id}` — read on mount."
  defdelegate now_playing(), to: NowPlaying, as: :get

  @doc "Set the now-playing pointer and broadcast the change."
  defdelegate set_now_playing(state), to: NowPlaying, as: :put

  @doc "Clear the now-playing pointer (nothing playing) and broadcast."
  defdelegate clear_now_playing(), to: NowPlaying, as: :clear

  @doc "Remove a matching set association only from the calling player's pointer."
  defdelegate detach_now_playing_set(set_id, track_id), to: NowPlaying, as: :detach_set

  @doc "Advance the shared set pointer only while the calling player owns the current track."
  defdelegate advance_now_playing_set(set_id, current_id, next_id),
    to: NowPlaying,
    as: :advance_set

  @doc "Update the set only when this player still owns the specified track."
  defdelegate update_now_playing_set(track_id, set_id), to: NowPlaying, as: :update_set

  @doc "Release the calling player’s now-playing pointer."
  defdelegate release_now_playing(), to: NowPlaying, as: :release

  @doc "Subscribe the caller to now-playing updates (`{:now_playing, %{track_id, set_id}}`)."
  defdelegate subscribe(), to: NowPlaying

  @doc "Subscribe the caller to cue-point marker changes (`{:markers_changed, track_id}`)."
  defdelegate subscribe_markers(), to: NowPlaying

  @doc "Broadcast a track's marker changes to the player, track page and DJ console."
  defdelegate broadcast_markers_changed(track_id), to: NowPlaying

  @doc "Pause background work while a set is actively playing."
  def activate_quiet_mode do
    result = QuietMode.activate()
    Phoenix.PubSub.broadcast(Beatgrid.PubSub, "show:start", :show_started)
    result
  end

  @doc "Subscribe a studio transport to show starts, including those in other windows."
  @spec subscribe_show_start() :: :ok | {:error, term()}
  def subscribe_show_start, do: Phoenix.PubSub.subscribe(Beatgrid.PubSub, "show:start")

  @doc "Resume background work when set playback pauses or stops."
  defdelegate deactivate_quiet_mode(), to: QuietMode, as: :deactivate

  @doc "Whether playback quiet mode is currently active."
  defdelegate quiet_mode_active?(), to: QuietMode, as: :active?

  @doc "Whether something may be playing in the booth or in the player, on any page."
  @spec sounding?() :: boolean()
  defdelegate sounding?(), to: QuietMode

  @doc "Where a preview play starts (ms) for tracks at least `preview_min_duration_ms/0` long."
  @spec preview_offset_ms() :: pos_integer()
  def preview_offset_ms, do: @preview_offset_ms

  @doc "Minimum track length (ms) for a preview play to jump to `preview_offset_ms/0`; shorter tracks start at 0."
  @spec preview_min_duration_ms() :: pos_integer()
  def preview_min_duration_ms, do: @preview_min_duration_ms
end
