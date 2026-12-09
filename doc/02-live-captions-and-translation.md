# Live Captions and Translation Pipeline

> This describes the current pure Swift 6 + XCFramework 5-model local pipeline implementation. See [Conversation rendering requirements](conversation-rendering-requirements.md) and [DEC-20261209-001](DECISIONS.md#dec-20261209-001).

## 1. Dual-channel audio & multi-speaker identity

SameWave supports three selectable audio sources (**System Audio**, **Microphone**, **System + Microphone**), plus CoreAudio microphone device enumeration and hot switching.

| Input | Speaker identity | Capture | Recognition & Diarization |
|---|---|---|---|
| System output | Remote speakers (`S1`, `S2`, … when diarization is on; `Speaker` when off) | [`SystemAudioCaptureSCK`](../Sources/Capture/SystemAudioCaptureSCK.swift) | Own [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) + [`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) + [`SpeakerDiarizer`](../Sources/Engine/SpeakerDiarizer.swift) (`TitaNet-small`) |
| Microphone | Local speaker (`You`) | [`MicrophoneCapture`](../Sources/Capture/MicrophoneCapture.swift) | Own [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) + [`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) (deterministic `You`, no diarization) |

When both channels are active, both `VadChunkedASR` state machines share a **single loaded [`ParakeetRecognizer`](../Sources/Engine/SherpaOnnxWrappers.swift)** actor instance (zero duplicate 630 MB model RAM) and a thread-safe [`SentenceIDAllocator`](../Sources/Engine/SentenceTracker.swift). Sentences from both channels interleave chronologically by true stream-clock speech start time.

## 2. Audio capture & resampling

- [`SystemAudioCaptureSCK`](../Sources/Capture/SystemAudioCaptureSCK.swift) captures all system output excluding SameWave via `SCStream` at 16 kHz mono Float32.
- [`MicrophoneCapture`](../Sources/Capture/MicrophoneCapture.swift) enumerates input devices via CoreAudio (`AudioInputDeviceDiscovery`), binds an optional preferred device UID via `kAudioOutputUnitProperty_CurrentDevice`, supports hot switching via `switchDevice(uid:)`, and emits native-rate mono Float32 samples.
- [`AudioResampler`](../Sources/Engine/AudioResampler.swift) resamples arbitrary device rates (44.1 kHz, 48 kHz, etc.) cleanly to 16 kHz mono Float32 across chunk boundaries.
- Real-time audio callbacks never block on inference; each channel pushes chunks into a bounded `AsyncStream` (`AudioChannelFeed`, buffering newest 200 chunks).

## 3. Silero VAD + `VadChunkedASR` + Parakeet-TDT 0.6B v2 int8

[`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) wraps [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) (`silero_vad.onnx`, 512-sample windows) and [`ParakeetRecognizer`](../Sources/Engine/SherpaOnnxWrappers.swift) (`sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8`):

- `prerollSeconds = 0.4` preserves initial syllables before VAD triggers.
- `minCommitSeconds = 1.0` keeps the opening second tentative until audio stabilizes.
- `decodeIntervalSeconds = 0.5` (configurable), `minSilenceSeconds = 0.4` (configurable), `maxSegmentSeconds = 20.0`.
- Real-time backpressure guard: `minGapFromCost = lastDecodeElapsed * 1.5`, preventing queue buildup on loaded CPUs. In **Power Saving Mode**, adaptive re-decoding (`max(decodeInterval, speechLength / 8)`) activates and actors run on `.utility`/`.background` QoS `DispatchSerialQueue` executors (Apple Silicon efficiency cores).
- Exact stream-clock segment bounds `(startSeconds, endSeconds)` are recorded per segment, subtracting `minSilenceSeconds` when closed by VAD silence.
- [`HypothesisStabilizer`](../Sources/Engine/LocalAgreement.swift) applies word-level `LocalAgreement-2` over character-aligned tails (`TextSegmentation.alignTail`) and holds back the trailing final word until a subsequent word arrives, preventing premature hallucinated periods on unfinished hypotheses.
- **SameWave Vocabulary Hotwords**: Personal (`SpeechVocabularySettings`) + active meeting (`MeetingVocabularyTerm`) phrases are formatted by `ParakeetBPEVocabGenerator` alongside a generated `bpe.vocab` (derived from Parakeet's `tokens.txt`). Parakeet always initializes with `sherpa-onnx`'s `modified_beam_search` + `bpe.vocab` (`hotwords_score = 2.5`), passing per-stream hotwords whenever vocabulary is non-empty so adding or editing personal/meeting vocabulary mid-meeting takes effect immediately across Parakeet ASR, Opus-MT drafts, and Qwen live translation without reloading models.

## 4. TitaNet-small online speaker diarization

[`SpeakerDiarizer`](../Sources/Engine/SpeakerDiarizer.swift) + [`TitaNetEmbedder`](../Sources/Engine/SherpaOnnxWrappers.swift) (`nemo_en_titanet_small.onnx`, 192-dim embeddings) runs on system audio when Speaker Labels are enabled:

- **Provisional peek**: Every 1.5 s during open speech segments, the latest 1.5 s audio window is embedded so known speakers appear before segment closure.
- **Sliding-window finalization**: On VAD segment close, overlapping 1.5 s windows (0.75 s hop) detect mid-segment turn changes without pauses (`EmbeddingMath.splitByVoice`), assign embeddings with hysteresis, continuity margin (`0.1`), confirmation threshold (`5.0 s`), configurable `maxSpeakers` (`0` = unlimited), and configurable `newSpeakerThreshold` (default `0.45`), retroactively relabeling earlier segments once a candidate voice confirms as `S1`, `S2`, ….

## 5. `SentenceTracker`, acoustic paragraphing & 3-stage `TranslationScheduler`

- [`SentenceTracker`](../Sources/Engine/SentenceTracker.swift) closes a sentence when a committed word ends with `. ? !` (excluding abbreviations/initials) AND either a following committed word exists or the VAD segment closes, and enforces `maxWords = 40` at clause boundaries.
- [`CaptionParagraphLayout`](../Sources/Meeting/CaptionParagraph.swift) groups sentences into acoustic paragraphs by recomputing paragraphs from ordered sentences + authoritative segment timestamps (`segmentTimes[segmentID]` updated on every `ASRUpdate`). Across physical channels (`.mine` <-> `.remote`) it always starts a new paragraph; within remote audio it splits ONLY when both sentences have distinct non-nil confirmed speaker labels (`Some(a) != Some(b)` — unassigned `nil` speech never causes a split, and a paragraph starting unassigned adopts the first confirmed remote label) OR `prev.segmentID != curr.segmentID` with `currStart - prevEnd >= pauseSeconds` (default `1.2 s`). The same rule drives `CaptionsView`, `FloatingSubtitleView`, and reopened `HistoryDetailView`.
- [`TranslationScheduler`](../Sources/Engine/TranslationScheduler.swift) runs three stages when **Translate to Chinese** is ON (when OFF, neither Opus-MT nor `llama-server` is loaded and English-only captions are shown):
  1. **Draft (`OpusMTTranslator`)**: CPU INT8 Marian en-zh (`>>cmn_Hans<<`) via `CTranslate2Bridge.xcframework`, latest-wins, skipped once Qwen commits Chinese (`skipHiddenDrafts = true`). Matched terms from [`GlossaryMatcher`](../Sources/Engine/GlossaryMatcher.swift) are protected with collision-free `QX<n>` placeholders and restored after translation (falling back to raw translation if any placeholder drops so tokens never leak).
  2. **Incremental Commit (`LlamaServerManager` + `QwenIncrementalTranslator`)**: Bundled `llama-server` on `127.0.0.1` (auto-selected free loopback port, `-t 2 -tb 2 -ngl 99 -c 4096 -np 1` + `--help`-probed `--poll 0 --cache-ram 0 --ctx-checkpoints 0`). Uses ChatML `/completion` with `<think>\n\n</think>\n\n` preamble, **Assistant Prefill** locking `zhCommitted` as the immutable prefix, live sentence-matched glossary enforcement via [`GlossaryMatcher`](../Sources/Engine/GlossaryMatcher.swift) (longest non-overlapping spans, plurals/possessives/inflections, Title-case/dotted acronym drift excluding common short English words, and 2–4 word whitespace/hyphen joins) rewritten as inline `「Term」` brackets paired with a recency-placed English verbatim rule (stripping echoed brackets from generated tails while leaving `targetPrefix` immutable, active in both default and Power Saving modes), and character-level `LocalAgreement-2`. Triggered every 3 new committed English words (5 in Power Saving) or at `, ; : —` clause boundaries with 3 previous `(en, zh)` context pairs (1 in Power Saving + compact system prompt).
  3. **Final**: Completes the sentence on closure (`continue` mode keeps `zhCommitted`; optional `refine` mode re-translates the full sentence).
- **Non-shrinking display rule & dedicated English/Chinese slots** (`SubtitleSentence.chineseParts()`, `CaptionsView`, `FloatingSubtitleView`): `zhDraft` stays visible until `zhCommitted` is non-empty; once non-empty, `zhCommitted` (solid primary) + `zhPending` (faded secondary) are displayed and `zhDraft` is hidden. Both `CaptionsView` and `FloatingSubtitleView` use natural paragraph height (no height reservation) and strictly separated language slots: in bilingual mode, the Chinese block renders only when visible Chinese exists (never stuffed with untranslated English), while the English block (`en_stable` + `en_unstable`) renders immediately at full opacity underneath (or beside in Side-by-Side overlay) so shorter final Chinese shrinks cleanly with zero blank lines. In English-only mode (`Translate to Chinese` OFF), English renders directly in the primary slot with no duplicate echo. Single-line sanitization strips embedded `\r\n`/`\n` and ignores whitespace-only targets across ASR, Opus-MT, and Qwen outputs.
- Board updates publish to [`CaptionStore`](../Sources/Meeting/CaptionStore.swift) at ≤ 10 FPS (100 ms coalescing timer) with a monotonic `boardVersion`.

## 6. Model management & lifecycle cleanup

- [`ModelManager`](../Sources/Engine/ModelManager.swift) verifies all 12 model files by exact byte size under `~/Library/Application Support/SameWave/Models` (configurable), automatically provisions `bpe.vocab`, probes download speed between Hugging Face and ModelScope, downloads missing required files with resumable `.part` transfers and automatic mirror failover, and provides a manual download sheet fallback.
- On Pause, End, or app termination, `LocalSpeechPipeline` drains audio channels, flushes open VAD segments, awaits pending translations (5 s ceiling), persists SwiftData lines (including speaker label and acoustic offsets), and terminates `llama-server` cleanly so zero orphan processes remain.
