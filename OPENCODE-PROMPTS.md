# BadMic Podcast Editor — opencode prompt pack

Based on a code review from 30 Nov 2026 (HEAD `1300d93`). Run the prompts **in order**, one per opencode session, from the repo root.
Each prompt is self-contained. Copy everything inside its block.

Agents (in `.opencode/agents/`):
- `qa`: builds the app and runs the headless tests. It never edits code.
- `reviewer`: reviews the diff before each commit. It never edits code.
- `interop`: FCPXML and Premiere XML specialist.
- `audio-dsp`: sync, speaker detection and Accelerate work.

Status labels used below:
- **[Verified]**: confirmed by reading the code.
- **[Inference]**: reasoned from the code but not run.
- **[Unverified]**: from general knowledge, so the agent must check it.

---

## Prompt 0: Test harness (run first)

```
Read App/SelfTest.swift to see how headless modes work (`--selftest`, `--bench`, ...).

Add two new headless modes, wired the same way in `runIfRequested()`:
  --test-imports <fixturesDir>
  --test-multicam <fixturesDir>
Each prints one line per check, "PASS <name>" or "FAIL <name>: <reason>", then exits with 0 if all passed or 1 otherwise.
Put the new code in a NEW file App/FeatureTests.swift (don't grow SelfTest.swift), add it to the Xcode project, and leave the checks as empty stubs for now.

Create Tests/Fixtures/ with a README saying fixtures must not contain absolute paths to anyone's home folder.
A .githooks/pre-commit hook blocks commits containing $HOME paths, so use relative media paths, resolved against the fixture's folder.
Add a small generated test clip, or a script that makes one. scripts/make-test-clip.swift may already do this; reuse it.

Then use the qa subagent to build and run both modes. Commit as "Add feature test harness".
```

---

## Prompt 1: Fix FCPXML import (Final Cut Pro)

```
Use the interop subagent for format questions. Model/FCPXMLImporter.swift is broken. Fix all of the following:

1. [Verified] The `Parser.result` variable is never assigned, so `importProject` always returns false and every import fails.
   Assign it in `parserDidEndDocument`. If XMLParser reports an error, return nil and surface `parser.parserError` in the alert in EditorModel.importFCPXML().
2. [Unverified, CHECK against Apple's FCPXML docs / FCP's DTD] In FCPXML 1.9 and later, the media path lives in a child element
   `<asset><media-rep kind="original-media" src="file://..."/></asset>`, not in an `src` attribute on <asset>.
   Support both forms. Also support `.fcpxmld` bundles: a folder whose Info.fcpxml is the document.
3. [Verified] Connected clips are positioned wrongly. Child clips (anything nested inside a spine clip, usually with a `lane` attribute) have their `offset` in the PARENT's local time.
   Timeline position = parent.timelineOffset + (child.offset - parent.start). Apply this recursively, including inside <clip>, <ref-clip> and <sync-clip> containers.
   The current `containerOffset` logic ignores the parent's `start` and ignores nesting for asset-clip.
4. [Verified] Every clip goes onto V1/A1. Map lanes to tracks: lane 0 = primary storyline, lane > 0 = video tracks above (create them), lane < 0 = audio tracks below.
5. [Verified] The fps line `parsed.fps = 1.0 / max(seconds(fd), 1.0/30.0)` caps everything at 30 fps.
   Use the frameDuration of the <format> that the <sequence> references (format="rN"), not the last <format> parsed. Do the same for width and height.
6. [Verified] An audio-only asset (hasVideo="0") becomes a video clip. The placeholder line even has `info.hasAudio ? .video : .video`. Create audio clips for audio-only assets.
7. [Verified] `mc-clip` and `ref-clip` reference a <media> element (multicam or compound), not an <asset>, so they're dropped silently.
   Parse <media>. For <multicam>, import it as a real BadMic multicam group (MulticamGroup in Model/Project.swift): use each <mc-angle>'s clips as angles and the mc-clip's <mc-source angleID=... srcEnable=...> as the active angle per segment.
   If that's too much, flatten to the active video and audio angle but never drop the clip.
   For compound clips, inline their spine with the right offsets.
8. [Verified] <transition> has no `kind` attribute; it has `name` and `duration` and sits in the spine between clips.
   Map the name (e.g. "Cross Dissolve") to the closest TransitionKind, default to dissolve, and use its duration.
9. Titles: position them using rule 3 (they're usually connected clips) and read their text from <text><text-style>.
10. Clips whose file is missing must still land, as the placeholders already do. Show one alert at the end listing the missing files.

Add fixtures in Tests/Fixtures/fcpxml/:
- a primary storyline with 3 cuts
- a connected B-roll clip on lane 1 plus music on lane -1
- a title connected to a clip
- a 59.94 fps sequence
- a multicam mc-clip
- a compound clip
- the 1.9+ media-rep form and the older src-attribute form
If any real FCP exports exist in Tests/Fixtures/real/, test those too.
In --test-imports, assert clip counts, track assignment, timeline start, sourceStart, duration (within half a frame) and fps for each fixture.

Use qa to build and test, then reviewer to review. Fix what they find. Commit as "Fix FCPXML import".
```

---

## Prompt 2: Fix Premiere XML import

```
Use the interop subagent. Fix Model/PremiereXMLImporter.swift:

1. [Verified] `Parser.result` is never assigned, so every import fails. Assign it in parserDidEndDocument and surface parser errors.
2. [Verified] Track type is tracked with flags that <video>/<audio> elements INSIDE <file><media> and <format> also flip.
   After the first clip, later video clips get imported as audio. Track context properly with the element stack:
   only <sequence><media><video><track> and <sequence><media><audio><track> count.
3. [Verified] Linked audio is imported twice: once with the video clipitem (because the asset has audio) and again from the audio-track clipitems.
   Use the audio-track clipitems as the source of audio. Link them to their video via <link><linkclipref>. Don't auto-add audio to video clips.
4. [Verified] All clips go to one V and one A track. Create one BadMic track per xmeml <track>, in order.
5. [Verified] The NTSC flag is ignored, which drifts about 3.6 s per hour at 29.97. Effective rate = timebase * 1000/1001 when <ntsc>TRUE</ntsc>.
   Use the SEQUENCE's rate for timeline times, and each file's rate for file durations. The current single `timebase` variable is overwritten by whichever <timebase> came last.
6. Set project.fps from the sequence rate. Read width and height from <sequence><media><video><format><samplecharacteristics>, not from attributes on <sequence>.
7. <start>/<end> can be -1 when a clip sits in a transition. In that case take the edge from the adjacent <transitionitem>.
   Map transitionitem effect names to TransitionKind, with duration.
8. Parse <file> once by id. Later `<file id="file-1"/>` references reuse it.

Add fixtures in Tests/Fixtures/xmeml/:
- 2 video tracks and 3 audio tracks
- a stereo linked pair
- a 29.97 NTSC sequence about 1 hour long; assert the last clip's start within 1 frame
- a cross dissolve
- a title
Add assertions to --test-imports. Use qa, then reviewer. Commit as "Fix Premiere XML import".
```

---

## Prompt 3: Fix multicam sync

```
Use the audio-dsp subagent. Engine/MulticamSync.swift has these problems:

1. [Inference — PROVE IT WITH A TEST FIRST] The sign looks inverted. `bestLag` maximises Σ ref[i]*cand[i+lag], so a sound at reference time t is at candidate time t + lag/rate.
   Everywhere else (EditorModel.addMulticamAtPlayhead and switchMulticamAngle, the LiveAngleView preview) an angle's source time = common time + syncOffsets[angle].
   So the offset should be +lag/rate, but the code returns -lag/rate.
   Write the test FIRST: two synthetic files with the same noise bursts, the second starting 2.0 s later in its file.
   Assert the angle-1 offset puts the bursts in the same place. Then fix the sign only if the test fails.
2. [Verified] The search only covers ±10 s within the first 60 s. Real podcast cameras are often started minutes apart.
   Rewrite: build RMS envelopes (~100 Hz) of the whole files (or at least the first 15 minutes), FFT-cross-correlate the envelopes with vDSP to find the coarse lag over the full overlap, then refine on the 8 kHz audio in a ±50 ms window around it.
3. [Verified] The coarse pass decimates by taking every 8th sample without filtering first, which aliases. The envelope approach above fixes this.
4. [Verified] It's slow: about 1.2e9 Double multiply-adds per angle in plain Swift loops. Use vDSP. It must stay off the main actor; show a progress indicator during "New Multicam Clip".
5. [Verified] No confidence measure. Return (offset, confidence) per angle, using peak-to-second-peak ratio or normalised peak.
   If confidence is low, keep the group but show a warning naming the angle, suggest the nudge controls, and offer "Sync by timecode" (see Prompt 6).
6. [Verified] An angle with no audio silently gets offset 0. Report "no audio — sync manually".
7. [Verified] A negative offset can give a negative clip sourceStart (EditorModel.addMulticamAtPlayhead/switchMulticamAngle). Clamp it.
   When switching to an angle whose footage doesn't cover the segment, trim the segment to the available media or refuse with a message. Never show black silently.

In --test-multicam, test offsets of +2 s, -3 s, +95 s and 0 for 2-4 angles, a file with no audio, and two unrelated files (should be low confidence).
Use qa, then reviewer. Commit as "Rewrite multicam audio sync".
```

---

## Prompt 4: Fix the MCP multicam tool and make switching one undo step

```
1. [Verified] In MCP/MCPTools.swift, case "switch_multicam_angle", the given clip_id and time are only validated. The work is done by
   model.switchMulticamAngle(at:to:), which acts on `multicamClipAtPlayhead` — the clip under the PLAYHEAD.
   So it can do nothing, or change a different clip, and still return "Switched...".
   Refactor EditorModel.switchMulticamAngle to take an explicit clip id: switchMulticamAngle(clipID:at:to:scope:).
   Keep a convenience wrapper for keyboard/UI use that resolves the clip under the playhead.
   The MCP tool must pass its clip_id, check `time` lies inside that clip (error otherwise), and only report success if something changed.
   Also accept a "scope" argument (video, audio, videoAndAudio).
2. [Verified] A switch currently makes TWO undo steps: split(clip:at:) calls mutate, then a second mutate.
   Do the split and the angle change inside ONE mutate, so Cmd-Z undoes the whole switch.
3. [Verified] auto_edit sets StyleStore.shared.activeID as a side effect, which changes the user's selected style in the UI.
   Pass the style into the recipe without changing the global selection.
Add a test in --test-multicam that calls the MCP tool handler with a clip_id while the playhead is elsewhere.
Use qa, then reviewer. Commit as "Fix MCP multicam switch and undo".
```

---

## Prompt 5: Live angle previews

```
In UI/PreviewView.swift, LiveAngleView starts one AVPlayer per angle and then lets it play freely.
[Inference] So previews drift from the main playback, ignore speed and loops, and decode every angle at full resolution.
Fix it:
- Keep the angle players locked to the main playhead: re-seek when drift exceeds 2 frames, checked about 4x per second while playing, and follow the play rate.
- Use the asset's lowest-resolution track or `preferredMaximumResolution` on the AVPlayerItem.
- AVPlayer can't open MXF/MKV, which the app supports through ffmpeg. For those files fall back to the app's own frame source
  (look at how ScrubCache/ScrubStrips or PlaybackEngine get frames) at low frame rate, instead of showing black.
- Show the angle's sync confidence (from Prompt 3) as a small dot on its thumbnail.
Use qa, then reviewer. Commit as "Sync live angle previews".
```

---

## Prompt 6: Multicam features for podcast editing

Run these one at a time, as 6a to 6f. They were chosen for a podcast workflow: Riverside per-speaker audio, Final Cut finishing and 2-4 cameras.

```
6a — Audio-only angles and master audio.
Today createMulticamGroup filters to `.kind == .video`, so separate audio recordings (Riverside per-speaker WAVs, an external recorder) can't join a group.
Allow audio-only assets in a group, synced the same way. Add a per-group "Master audio" setting: one or more audio angles that stay on the timeline for the whole clip and are never switched.
Video switches with scope = video only by default when master audio is set. Each speaker's isolated track stays on its own audio track.
Tests in --test-multicam. Use qa, then reviewer. Commit.
```

```
6b — Auto-switch by speaker (local, no AI needed).
Add "Auto Switch by Speaker" to the multicam clip's context menu and to the angle bar.
The user assigns each video angle to an audio source (that speaker's mic, or "Wide" for none). Use the audio-dsp subagent.
Compute a per-speaker voice-activity envelope (RMS with hysteresis; bleed rejection: a speaker only counts if they're louder than the others by X dB).
Generate cuts with these settings, shown in a small sheet with a preview:
 - minimum shot length (default 2.0 s)
 - switch to Wide when 2+ people talk at once for more than 1.5 s, or after N seconds on one angle (optional)
 - pre-roll so the cut lands slightly before the speaker starts (default 0.25 s)
Apply all switches as ONE undo step. It must work on a 2-hour episode in a few seconds (vDSP, off the main actor).
Tests: a synthetic 3-speaker file set with known talk turns; assert the cut times within 0.1 s.
Use qa, then reviewer. Commit.
```

```
6c — Switch an existing segment without cutting, and live switching.
(1) Option-click an angle (or Option+number key) changes the angle of the WHOLE segment under the playhead without adding a cut, like Final Cut's Option-click.
(2) Live switching while playing: pressing 1-9 during playback cuts at the current play position. Playback must not stutter or stop.
    Afterwards the whole live session should be undoable as one step (group all switches made between play and pause).
(3) Show segment angle names or colours on multicam clips in the timeline (UI/TimelineCanvas.swift).
Use qa, then reviewer. Commit.
```

```
6d — Angle management.
In a multicam group: add an angle, remove an angle (segments using it fall back to angle 0, with a warning), reorder angles (number-key mapping follows the order), and re-sync one angle.
Add "Sync by timecode" (read the tmcd track via AVFoundation) and "Sync by first marker" as alternatives to audio sync.
Persist all of this in the project file, using decodeIfPresent with defaults so old projects still open.
Use qa, then reviewer. Commit.
```

```
6e — Collapse multicam.
"Collapse to Normal Clips": convert multicam segments into normal clips of the active angle (video plus the chosen audio), keeping grades, transitions and speed.
This is needed for exporting to other apps and for clip effects that multicam doesn't support.
Use qa, then reviewer. Commit.
```

```
6f — FCPXML export (round trip to Final Cut Pro).
Use the interop subagent. Add File > Export FCPXML…, writing FCPXML version 1.10 or later (check what the installed Final Cut Pro accepts).
Write media-rep asset references, the primary storyline, connected clips for the upper video tracks and audio lanes, titles as basic titles, dissolves, and markers.
Write a multicam group as a real <media><multicam> with an mc-clip and its angle switches, so the edit stays switchable in Final Cut.
Test: export, import the result with the fixed FCPXML importer (round trip), and assert the same clips and timings.
If Final Cut Pro is installed, note in the commit message that the user should import the result into Final Cut once to confirm.
Use qa, then reviewer. Commit.
```

---

## Prompt 7: Release and update signing (do this with Alex present)

```
[Verified] Info.plist still has Editroom's SUPublicEDKey, and appcast.xml still carries Editroom's 1.0.7 release notes and signature.
[Inference] Sparkle checks updates against that key, so updates signed with Alex's own key would be rejected.
- Find the Sparkle tools (generate_keys, sign_update) in the SPM checkout under DerivedData, or the Sparkle release.
- Tell Alex to run `generate_keys` himself. It stores the private key in his login Keychain. NEVER print, copy or commit the private key.
- Put the PUBLIC key into Info.plist as SUPublicEDKey.
- Replace appcast.xml with an empty channel titled "BadMic Podcast Editor". scripts/release.sh and publish.sh should add items signed with sign_update.
- Check scripts/release.sh and publish.sh for any remaining Editroom/robbietilton/wonderassembly references (grep -ri) and fix them.
  LICENSE must keep the original "Copyright (c) 2026 Wonder Assembly LLC" line; that's required by MIT. Adding his own copyright line below it is fine.
- Check README claims match reality, e.g. the GitHub release link and the FCPXML/Premiere support wording.
Commit as "Own update signing and appcast".
```

---

## Prompt 8: Overall hardening (last)

```
Use the reviewer subagent across the whole codebase, not just the diff. Focus on Model/EditorModel.swift, Model/Project.swift, Engine/Exporter.swift, MCP/MCPServer.swift and MCP/MCPTools.swift.
Report only real defects: crashes, data loss, wrong timing, project-file compatibility, main-thread stalls, and MCP inputs that can crash the app (wrong types, out-of-range values, missing ids).
Then fix the top 10 by severity, each with a test in FeatureTests.swift. Use qa after each fix. Commit each fix separately.
Finally, update README.md so it describes only features that work.
```
