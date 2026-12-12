# Live Meeting Conversation Rendering Requirements

> Current contract for the pure Swift 6 local 5-model pipeline across the main stage, floating subtitle `NSPanel`, and saved history. See [the pipeline reference](02-live-captions-and-translation.md) and [DEC-20261209-001](DECISIONS.md#dec-20261209-001).

## 1. Dual-channel speaker identity and chronological order

- Microphone segments are deterministically labeled **You** (`Speaker.mine`) without running diarization.
- System-audio segments run online `TitaNet-small` diarization when Speaker Labels are enabled, labeling remote voices **S1**, **S2**, … (provisional 1.5 s peek during open segments + 1.5 s sliding-window finalization to detect mid-segment speaker turns without pauses), or **Speaker** when diarization is off.
- Sentences from both channels share one monotonic `SentenceIDAllocator` and order chronologically by true stream-clock speech onset time (`startOffsetSec`).

## 2. Stabilized recognition and sentence boundaries

- `SileroVADEngine` (`prerollSeconds = 0.4`, `minCommitSeconds = 1.0`, `decodeIntervalSeconds = 0.75` normal / `1.5` Power Saving, `minSilenceSeconds = 0.65`, `maxSegmentSeconds = 20.0`) drives `VadChunkedASR` with adaptive preview intervals (`max(decodeInterval, segmentSeconds / 6)` normal, `/ 5` Power Saving) and real-time backpressure (`minGapFromCost = lastDecodeElapsed * 1.5`).
- `HypothesisStabilizer` enforces word-level `LocalAgreement-2` with character-level tail alignment and holds back the trailing final word until a subsequent word arrives, keeping committed English monotonic and tentative English visually muted.
- `SentenceTracker` closes a sentence when a committed word ends with `. ? !` (excluding abbreviations and single-letter initials) AND either another committed word follows or the VAD segment closes, and enforces `maxWords = 40` at clause boundaries.

## 3. Non-shrinking 3-stage translation and acoustic paragraphs

- When **Translate to Chinese** is ON, `TranslationScheduler` combines:
  1. **Opus-MT CPU INT8 draft** (latest-wins over full current sentence, skipped once Qwen commits Chinese).
  2. **Hy-MT3 Metal GPU translation** (`Hy-MT3-7B` or `Hy-MT3-1.8B`) via bundled `llama-server` with `--cache-ram 2048` KV prompt caching, incremental Assistant Prefill (`LocalAgreement-2`) during speech, sentence-final `Refine` (default) or `Continue` mode, `term -> target` vocabulary mappings, untranslated-English echo guard, and optional additive **Live Auto-Refine** on completed paragraph windows.
  3. **Final sentence completion** (`continue` or `refine`).
- **Non-shrinking display rule**: Keep `zhDraft` visible until `zhCommitted` is non-empty; once non-empty, show `zhCommitted` (solid primary) + `zhPending` (faded secondary) and hide `zhDraft`.
- **Dedicated English / Chinese slots and natural height**:
  - Never lock or reserve maximum paragraph height in live captions (`CaptionsView`) or the floating overlay (`FloatingSubtitleView`); every paragraph lays out at its natural wrapped height so shrinking from a longer Opus-MT draft to a shorter Qwen final leaves zero blank lines.
  - When **Translate to Chinese** is ON, keep the Chinese block strictly for Chinese (`zh_stable` solid + `zh_unstable` faded) and omit it while empty — never fall back to stuffing untranslated English into the 25 pt Chinese slot. Keep the English block strictly for English (`en_stable` solid + `en_unstable` faded) and render it immediately at full opacity as soon as English speech arrives (never hidden via `.opacity(0)`). On failure without a Chinese target, the English source remains visible in the English block alongside the header failure indicator.
  - When **Translate to Chinese** is OFF, skip Opus-MT and `llama-server`, render English directly as the single 25 pt primary block, and suppress any duplicate echo.
  - Sanitize single-line ASR and translation outputs so embedded newlines (`\r\n`, `\n`) and whitespace-only targets never introduce blank lines.
- **Acoustic paragraph grouping**: Recompute paragraphs from ordered sentences + authoritative segment timestamps (`segmentTimes[segmentID]`). Physical channel switches (`.mine` <-> `.remote`) always start a new paragraph; within remote audio, start a new paragraph ONLY when both sentences have distinct non-nil confirmed speaker labels (`Some(a) != Some(b)` — unassigned `nil` remote speech never triggers a `"Speaker"` break, and a paragraph starting unassigned adopts the first confirmed remote label) OR `prev.segmentID != curr.segmentID` with `currStart - prevEnd >= pauseSeconds` (default `1.2 s`). Share this exact grouping across `CaptionsView`, `FloatingSubtitleView`, and reopened `HistoryDetailView` (which continues to render as one selectable `NSTextView` document per [DEC-20260917-005](DECISIONS.md#dec-20260917-005)).
- Push UI snapshots at ≤ 10 FPS using a monotonic board version counter; preserve reader-controlled scroll-follow and history reading stability.

## 4. Floating subtitle window

- Toggleable native `NSPanel` (`⌘⇧F`, control dock, and menu bar) bound to the single `CaptureCoordinator` state.
- Supports Stacked and Side-by-Side layouts, show/hide English (forced visible when translation is off), adjustable Chinese/English font sizes and background opacity, scrollable retained history paragraphs, distinct speaker badges, show-on-all-Spaces, and click-through lock unlockable via menu bar or `⌘⇧L`.

## 5. Repeatable validation

`FiveModelPipelineTests`, `CaptionStoreTests`, `CaptionParagraphTests`, `CaptionPresentationTests`, `MeetingHistoryStoreTests`, `HistoryPerformanceTests`, `HistoryTranscriptTests`, `TranscriptExporterTests`, `TranscriptRefinerTests`, `LocalizationTests`, and `MainViewRenderingTests` exercise the pure state machines, persistence safety, native rendering, and localization. `RealFiveModelSmokeTests` (`SAMEWAVE_RUN_REAL_SMOKE=1`) validates all five real on-device models end-to-end on real 16 kHz English speech audio.
