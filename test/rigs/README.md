# Rigs: the same night on two booths

For a change that must not change anything. Each rig plays the same random nights on another
revision and on this working tree, writes down everything the booth does, and compares.

| Rig | Plays | Compares |
| --- | --- | --- |
| `engine_diff.sh [old-ref] [first-seed] [nights]` | the audio engine, with every kind of passage, breather and hand | every automation call and its time, media calls, connections, events, the engine's answers ten times a second |
| `booth_diff.sh [old-ref] [first-seed] [sessions]` | the booth's LiveView, with queue edits, broken files and reconnects | messages, flashes, state, now-playing pointer, quiet mode, the page |

On GitHub, without using this machine:

```sh
gh workflow run compare.yml --ref my-branch -f old=origin/main -f first=5000
```

Three rules, learned by using them:

1. **Prove the rig is awake.** Break the new code on purpose, once per rule you moved, and see it differ. A path the random nights never reach proves nothing: write the test first.
2. **An unexplained difference stops the change.** Find the first line that parts, then the cause. If the difference is right, say so in the pull request, and put the same line in the old tree to show it is the only one.
3. **They do not hear.** Two identical traces sound the same. For a change that is meant to be heard, `engine_diff.sh` also says how many nights sound different, when, and after which gesture (`ear.mjs`: level, record, position, tempo, tone and echo send at the speakers, every 50 ms). It does not judge them: that needs an ear, in the booth.

When a change renames what a trace reads (`dump/1` in `booth_trace.exs`, `look` in `engine_trace.mjs`), teach the trace both names in the same pull request.

These compare two versions. To look for defects in one, see [the booth's map](../../docs/cabine.md).
