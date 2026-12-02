---
name: synthv-bridge
description: Inspect and edit the project open in Synthesizer V Studio 2 Pro through the SynthV Agent Bridge MCP server. Use when a request involves reading or changing SynthV notes, lyrics, phonemes, pitch curves, automation, Vocal Modes, tracks, Note Groups, selection, or playback.
---

# SynthV Agent Bridge

The bridge is a local stdio MCP server that drives the project currently open in
**Synthesizer V Studio 2 Pro** through its official Lua scripting API. It does
not parse `.svp` files and never touches project data on disk.

SynthV is the only live authority on project state. Every write must be built
from a read taken moments earlier, in the same session.

## 1. The six tools

| Tool | Use |
|---|---|
| `sv_status` | Connection, session, host, build coherence, ping, reload, diagnostics |
| `sv_describe` | List capabilities, or fetch one action's schema just in time |
| `sv_query` | One bounded read; returns data plus a `contextId` |
| `sv_command` | One guarded write inside one SynthV Undo boundary |
| `sv_ui` | Selection, viewport, clipboard, dialogs, snapping, coordinates, playback |
| `sv_review` | Optional native side-panel runtime status (read-only) |

`sv_query` and `sv_command` take `action` + `args`. Action names are listed in
`references/actions.md`; call `sv_describe` for an unfamiliar one rather than
guessing its arguments.

## 2. The read → write loop

```
sv_query { action: "get_phrase_context", args: {...}, contextMode: "writeIntent" }
        → data + contextId
sv_command { action: "edit_notes", args: {...}, contextId }
        → outcome
```

Rules that matter:

- Query **only the target you intend to write**, with
  `contextMode: "writeIntent"`. A `readOnly` context cannot authorize a write.
- Reuse the `contextId` from that read. Do not carry one across turns.
- Indices are **1-based** at the protocol boundary.
- On any `STALE_*` or `UNKNOWN_CONTEXT` result, read again deliberately. Never
  auto-retry the old payload.
- One logical command produces one SynthV Undo record. Only act on undo when a
  result reports `undoRequired: true`.

## 3. Data structures

Time is in **blicks**: 1 quarter note = 705,600,000. Pitch is a MIDI integer
(60 = C4).

A note:

| Field | Type | Meaning |
|---|---|---|
| `onset` | int (blick) | Start, local to its Group |
| `duration` | int (blick) | Length |
| `pitch` | int | MIDI note |
| `lyrics` | string | Lyric text |
| `phonemes` | string | Phoneme override; empty means automatic |
| `detune` | int | Fine tune in cents |
| `languageOverride` | string | Empty for the Group default, or `mandarin`, `japanese`, `english`, `cantonese`, `korean`, `spanish`; SynthV 2.3.0+ adds `french`, `german`, `italian`, `portuguese` |
| `musicalType` | string | `sing` or `rap` |
| `noteIndex` | int | 1-based position in the Group |
| `fingerprint` | string | Guard value; required for edits and deletes |
| `absoluteOnset` / `absolutePitch` | int | Same values with the Reference's offsets applied |

An automation curve:

```json
{
  "parameter": "pitchDelta",
  "interpolation": "cubic",
  "points": [{ "position": 3528000000, "value": -0.5 }]
}
```

Parameter names are `pitchDelta`, `vibratoEnv`, `loudness`, `tension`,
`breathiness`, `voicing`, `gender`, `toneShift`, `mouthOpening` and
`rapIntonation`. Read `definition.range` from `get_automation` before writing
values; ranges differ per parameter and per SynthV version (for example,
`tension` is ±2 on 2.3.0). On SynthV 2.3.0+, `set_automation_points` can also
set `interpolationMethod` to `linear`, `cosine` or `cubic`.

These names and units match the SV Harmony API's `.svp`-mirroring export. Only
the point representation differs — see [harmony-alignment](../../docs/harmony-alignment.md)
for the conversion.

## 4. Vocal Modes need a human handoff

The official scripting API cannot read the current Vocal identity, and cannot
enumerate singing styles that still hold only their default values. An empty
Vocal Mode result does not mean the singer has none.

Before any Vocal Mode work, ask the user to select the Note Group, select or
assign its Vocal, and then either send a screenshot of the complete singing
style panel or type every style name exactly as shown. Do not guess names. Ask
again after the Vocal changes; a previous Vocal's list does not carry over.

The API also cannot select or read the voice/database identity itself. Ask the
user to choose the voicebank in SynthV. Once it is selected, `copy_group_voice`
can copy documented Voice parameters and Vocal Modes from another Group, but it
does not change or name the voicebank.

## 5. Disabled capabilities

These fail with `EXPERIMENTAL_CAPABILITY_DISABLED` after reproducible SynthV
2.2.1 native crashes. Do not plan around them:

- `clone_note_group`, `clone_track`, `clone_track_shell`, `create_harmony_track`
- `apply_transaction`, `rollback_transaction`
- `clone_group_reference` with `cloneIntent: "isolated"` — linked clone works

## 6. SynthV 2.3.0 differences

Check the host version with `sv_status` (`operation: "host"`) when a request
depends on these:

- **Main Group.** A Track's main Group can no longer hold notes. `add_notes`
  defaults to `grouping: "ensureNonMain"`, which creates a separate Group.
  Do not pass `grouping: "target"` for a main Group.
- **Scale.** Note Groups have a `scale` (`{root, type}`), returned by Group
  reads and set with `update_group`. Use roots `C`…`B` with sharps only
  (`C#`, not `Db`), and types such as `Major`, `NaturalMinor` or `Dorian`.
  It is Group content, so the shared-Group rules apply.
- **Phonemes.** SynthV 2.3.0 redesigned its phoneme symbols and added X-SAMPA
  and the `vf` (vocal fry) phoneme. Phoneme strings are passed through
  unchanged; take symbols from SynthV's phoneme tables, not memory.
  `phonesetOverride` maps to the X-SAMPA switch.
- **Track FX.** `get_track_mixer` returns read-only `fx` parameters
  (compressor, EQ, reverb, room). There is no write action.
- **Pitch auto mode.** It can be read but not changed; a change fails with
  `UNSUPPORTED_HOST_CAPABILITY`.

## 7. Errors

| Result | What it means | Do |
|---|---|---|
| `STALE_*` | The target changed since the read | Read that target again |
| `SYNTHV_SESSION_CHANGED`, `UNKNOWN_CONTEXT`, `UNKNOWN_GUARD_TOKEN` | Contexts or Guard Tokens were cleared | Read again; never reuse the old context |
| `SHARED_GROUP_WRITE` | The Group content is shared by several References | Get explicit all-reference intent, or isolate first |
| `QUERY_RESPONSE_BUDGET_EXCEEDED` | The read was too large | Narrower range, smaller page, or fewer `include` fields |
| `HOST_POSTCONDITION_FAILED` | The host did not keep the requested change | If `undoRequired`, one Undo, then read again |
| `UNSUPPORTED_HOST_CAPABILITY` | This SynthV version lacks the feature | Do not retry; tell the user what their version cannot do |
| `BUILD_MISMATCH`, `PROTOCOL_MISMATCH` | Node and Lua components disagree | Ask the user to run `npm run update` (or reinstall the scripts), Rescan in SynthV, restart the Bridge and reconnect the MCP host |

## 8. Working with the user

- Ask only for what the current request is missing: the target, the intended
  effect, anything that must not change, and Vocal Mode names when relevant.
- Suggest saving a working copy before the first write of a session.
- Show a small, reviewable plan before writing. Do not print raw MCP payloads.
- Do not modify anything outside the stated target — not lyrics, not points
  outside the range, not other Groups.
- Artistic intent belongs to the user. The bridge applies explicit values; it
  does not decide how a phrase should sound.

## 9. Audio-capable hosts

The Bridge neither reads nor returns audio; artistic listening and critique
workflows belong in `SynthVCopilot/SKILLS`. When an audio-capable host inspects
audio alongside Bridge calls, keep perceptual listening and deterministic
Bridge state separated and obey these timing, coordinate, and rights rules:

- **Convert clip-relative seconds to project-absolute time.** `get_phrase_context`
  (`startSeconds`/`endSeconds`), `sv_ui` (`playback`), and `convert_time` use
  project-absolute time based on the project tempo map, whereas a clipped audio
  file starts at `0`. Map clip timestamps only when the clip's absolute start in
  the project is known (from the export range, or from `sv_ui` `playback`
  `status` read right before capture) via `projectSeconds = clipStart + clipSeconds`.
  External reference recordings with an independent start or tempo cannot be
  mapped with `convert_time` and must be aligned by lyrics or by ear.
- **Keep Group-local coordinates straight.** `convert_time` returns
  project-absolute blicks, while a note's `onset` and automation point
  `position` are local to the Group (§3). Compare converted times against
  `absoluteOnset`, and subtract the Group Reference's `timeOffset` before
  writing note `onset` or automation positions so non-zero Groups do not shift.
- **Check asynchronous computed data.** `get_computed_group_data` is
  asynchronous (`Computation may still be pending`). Immediately after an edit
  it can return stale or empty phonemes and pitch; check the pending state and
  re-read before relying on it for alignment.
- **Track playhead around external capture.** If an external capture helper
  drives playback, the Agent does not receive `sv_ui` playback output
  automatically. Call `sv_ui` (`playback`, `operation: "status"`) before and
  after each capture, record that playhead alongside the clip as `clipStart`,
  and reread a fresh `writeIntent` Context before the next `sv_command`.
- **Keep rights and existing hard boundaries.** Only use audio the user confirms
  they have the right to use (such as the user's own exports or recordings).
  Audio perception never replaces Vocal Mode onboarding (never guess singer
  identity or untouched singing styles from audio), never bypasses
  `contextId`/fingerprint guards, and never replaces the user as final artistic
  authority.

## References

- `references/actions.md` — the full action catalog by tool
- `references/sv-api.md` — Synthesizer V scripting API reference
