# Beat grid audit: where the booth's beats come from, and how far they are from the band

> **Historical study.** For the current musical rules, effect parameters and
> acceptance workflow, see [Booth FX quality](2026-12-10-booth-fx-quality.md).
> Later listening decisions supersede earlier proposals.

2026-12-03. Measured offline on five of the DJ's forró records: Eu Tava Aqui Pensando, Cuidado
Bento, Tô Sem Você, Cabana do Amor and Condução. The tools are `test/browser/fx_listen.mjs` and
librosa scripts kept outside the repository, because the audio and lyrics are the DJ's.

## What the booth assumes

- **Tempo.** `tracks.bpm_manual || bpm_detected`. `bpm_detected` comes from `priv/scripts/analyze.py`.
- **Phase.** `fx_booth.js gridPhase(track)`: the first `intro` marker, or the first marker that is not
  an outro. It is a section marker, not a measured beat.
- **A steady grid from there to the end.** Every grid-timed effect counts on it: Picote, Repete,
  Tremolo, Queda, Subida, Varredura, Jato, Phaser, and the echo repeat period (a beat or more).

## What the records show

1. **Every stored tempo is rounded.** `librosa.beat.beat_track` with its defaults reports the
   tempo as a whole autocorrelation lag at hop 512. At 22050 Hz, neighbouring tempos are 3.4-7.1%
   apart between 85 and 175 BPM. All 622 analysed tracks sit on one of 23 values.

   | Record | Stored BPM | Measured BPM |
   |---|---|---|
   | Condução | 152.00 | 148.0 |
   | Eu Tava | 92.29 | ~94 |
   | Cabana | 123.05 | ~125 |

   A 2-3% error moves the grid a whole beat every 35-50 beats.
2. **A live forró drifts even at the right mean tempo.** Tempo per 20 s:

   | Record | Range (BPM) |
   |---|---|
   | Eu Tava | 93.2-94.6 |
   | Cabana | 123.8-127.0 |
   | Tô Sem Você (produced) | 144.0-144.1 |
   | Condução | 147.7-148.1 |

3. **The grid against the band.** Against librosa's tracked beats, the grid line nearest any
   moment is 96-123 ms off at the median and up to 230 ms at p90.
   - Only 10-20% of a grid-timed Picote's openings fell within 12 ms of a real stroke (#706).
   - About 30% of the planned "ones" of band moves have a strong stroke within half a sixteenth,
     which is chance.

## What changed

- **#707.** The Picote opens on the record's own strokes (`hitsOf`) instead of the grid.
  Against librosa's backtracked onsets, precision is 56-86% within 20 ms.
- **This change.** `analyze.py` tracks beats at hop 256 from the coarse tempo and stores the mean
  interval.

  | Record | Old stored BPM | New stored BPM |
  |---|---|---|
  | Condução | 152.00 | 147.98 |
  | Eu Tava | 92.29 | 93.96 |
  | Cabana | 123.05 | 125.03 |
  | Tô Sem Você | 143.55 | 144.01 |
  | Cuidado Bento | 117.45 | 117.64 |

  On synthetic bands, the result is within 0.2 BPM of the true tempo (`analyze_test.py`).
  - Only new analyses and a track's own "Reanalisar" get it.
  - The library is not re-analysed by this change.

## Not done, and why

- **A local beat fit per effect.** `beatFit` fits tempo and phase from the strokes around an
  effect. It agreed with librosa's beats on the two steady records (Condução: 28-34 ms; Tô Sem Você:
  33 ms at the median). On the three live ones the two methods disagree by 100-180 ms, and there is
  no ground truth to say which is right. It was shelved rather than shipped on a guess.
- **A stored beat grid (the beat times, or at least the first beat's phase).** This would give
  every effect, the sync and the transitions the band's real beats, drift included. It needs a
  migration and a re-analysis of the library, both of which are the DJ's call.

## Follow-up: the tracked beats (2026-12-03, approved by the DJ)

- **#715: the beats are stored and the library is re-analysed.**
  - `analyze.py` also prints the beats it tracked, and `tracks.beat_times_ms` stores them.
  - A track analysed before that is pending again in Manutenção → "Analisar faltantes".
  - The booth payload carries `beats`, and the effects' grid phase sits on the tracked beat nearest the intro marker.
- **Next PR: Auto's roteiro and the effects count on the tracked beats (`assets/js/dj/beat_grid.js`).**
  - Bars and phrases are every fourth and eighth tracked beat from that phase.
  - A band block is as many tracked beats as it is long.
  - Each armed effect counts in the band's own beat where the needle is: the echo period, the Picote's roll, the Tremolo's eighths and the Repete's slice.
  - Without beats, the grid is the steady one as before; the whole JS suite holds it to the same plans.
- **Measured** on the five records, with `priv/scripts/analyze.py` run on each and Alta's roteiro over three seeds.

  | Share of band moves' "ones" (Queda, Repete, Tremolo, Picote, Varredura) | Old grid | Tracked beats |
  |---|---|---|
  | Strong stroke within 30 ms | 15% | 35% |
  | Strong stroke within a sixteenth | 55% | 74% |

  - Cabana do Amor's strong strokes sit a sixteenth off its tracked beats (the baião's accent on the "a"). Within 30 ms it reads worse (22% to 9%), within a sixteenth better (76% to 80%).
  - Snapping a "one" to the nearest strong stroke was not done: in a baião, that stroke is often the "a" a sixteenth before the beat.
