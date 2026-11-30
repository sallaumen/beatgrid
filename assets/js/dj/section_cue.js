// Source milliseconds on this recording. Older novelty cues have no musical role.
export function isSectionCue(marker, durationMs) {
  if (marker?.type !== "cue" || !Number.isInteger(marker.ms) ||
      marker.ms < 0 || !(marker.ms < durationMs)) return false
  if (marker.source === "manual") return marker.role === "chorus"
  return marker.source === "auto" &&
    (marker.role === "repeated_section" || marker.role === "repeated_vocal") &&
    Number.isInteger(marker.repeat_ms) && marker.ms < marker.repeat_ms && marker.repeat_ms < durationMs
}
