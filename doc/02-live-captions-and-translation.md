# Live Captions and Translation Pipeline

> This describes the current pure Swift 6 + Apple Metal (`MLXAudioSTT`/`MLXAudioVAD`) + XCFramework (`SherpaOnnx`, `CTranslate2Bridge`) + `llama-server` v2 local pipeline implementation. See [Conversation rendering requirements](conversation-rendering-requirements.md) and [DEC-20261212-001](DECISIONS.md#dec-20261212-001).

## 1. Dual-channel audio & multi-speaker identity

SameWave supports three selectable audio sources (**System Audio**, **Microphone**, **Both**), switchable before starting, while recording, and while paused from the main dock, floating controls, or Settings > General, plus CoreAudio microphone device enumeration and hot switching.

| Input | Speaker identity | Capture | Recognition & Diarization |
|---|---|---|---|
| System output | Remote speakers (`S1`, `S2`, … when diarization is on; `Speaker` when off) | [`SystemAudioCaptureSCK`](../Sources/Capture/SystemAudioCaptureSCK.swift) | Own [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) + [`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) + [`SpeakerDiarizer`](../Sources/Engine/SpeakerDiarizer.swift) (`TitaNet-small` on pre-AGC raw audio) |
| Microphone | Local speaker (`You`) | [`MicrophoneCapture`](../Sources/Capture/MicrophoneCapture.swift) | Own [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) + [`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) (deterministic `You`, no diarization) |

When both channels are active, both `VadChunkedASR` state machines share a **single serialized [`MLXAudioRuntime`](../Sources/Engine/MLXAudioASR.swift)** actor instance pinned to one `DispatchSerialQueue` executor (so dual channels, Pass-1 previews, Pass-2 finals, and Smart Turn v3.2 probes never race on Metal command buffers) and a thread-safe [`SentenceIDAllocator`](../Sources/Engine/SentenceTracker.swift). Sentences from both channels interleave chronologically by true stream-clock speech start time.

`LocalSpeechPipeline` opens and closes each channel independently. Closing finishes its sample feed, drains buffered audio, flushes the final VAD utterance through `TranslationScheduler`, and waits for its speaker jobs without stopping the other input or translation. Reopened inputs retain the original `MeetingCaptureClock`; a separate shared monotonic segment allocator issues IDs at speech onset, strictly above restored segments, with no stride ranges or reopen collisions. MLX ASR models, Opus-MT, Hy-MT3 (`llama-server`), and the meeting's speaker tracker stay loaded across source changes.

A microphone-only start skips TitaNet. Adding system audio with Speaker Labels enabled loads the optional embedder on demand and retains existing meeting voiceprints. A missing TitaNet file does not prevent live capture: remote captions remain unassigned (`Speaker`), with a non-fatal download notice. Replacement capture starts before the old input is removed, so a permission or hardware failure closes only the failed replacement and leaves source preferences, mute, and the previous capture intact.

## 2. Audio capture, resampling & causal speech AGC

- [`SystemAudioCaptureSCK`](../Sources/Capture/SystemAudioCaptureSCK.swift) captures all system output excluding SameWave via `SCStream` at 16 kHz mono Float32.
- [`MicrophoneCapture`](../Sources/Capture/MicrophoneCapture.swift) enumerates input devices via CoreAudio (`AudioInputDeviceDiscovery`), binds an optional preferred device UID via `kAudioOutputUnitProperty_CurrentDevice`, supports hot switching via `switchDevice(uid:)`, and emits native-rate mono Float32 samples.
- [`AudioResampler`](../Sources/Engine/AudioResampler.swift) resamples arbitrary device rates (44.1 kHz, 48 kHz, etc.) cleanly to 16 kHz mono Float32 across chunk boundaries.
- [`CausalSpeechAGC`](../Sources/Engine/CausalSpeechAGC.swift) normalizes active speech frames toward `-20 dBFS` using Accelerate `vDSP` with a noise-floor gate (leaving silence untouched so background noise never triggers false VAD) and a `-1 dBFS` soft tanh peak limiter. `VadChunkedASR` feeds **AGC-conditioned audio** to Silero VAD, Smart Turn v3.2, and MLX ASR while retaining **pre-AGC raw 16 kHz audio** in parallel for `TitaNetEmbedder`.
- Real-time audio callbacks never block on inference; each channel pushes chunks into a bounded `AsyncStream` (`AudioChannelFeed`, buffering newest 200 chunks).

## 3. Frame-level Silero VAD, Smart Turn v3.2, 20 s soft-split & Two-Pass MLX ASR

[`VadChunkedASR`](../Sources/Engine/VadChunkedASR.swift) combines frame-level [`SileroVADEngine`](../Sources/Engine/SherpaOnnxWrappers.swift) (`silero_vad.onnx`, `min_silence_duration = 0.001`, `min_speech_duration = 0.001` to avoid `sherpa-onnx`'s `0.0 -> 0.5 s` default override), optional [`MLXSmartTurnDetector`](../Sources/Engine/SmartTurnDetector.swift) (`SmartTurnModel` v3.2), and [`MLXAudioRuntime`](../Sources/Engine/MLXAudioASR.swift):

- **Prosodic End-of-Turn Detection (Smart Turn v3.2)**: When enabled (default `true`, configurable in **Settings → Subtitles**, automatically falling back to `asrMinSilenceSeconds = 0.65 s` when off or model missing), after `0.40 s` of silence `VadChunkedASR` evaluates the trailing 8 s of AGC audio with Smart Turn v3.2:
  - `prob >= 0.50` closes the segment immediately (low latency),
  - `prob < 0.50` holds mid-thought hesitations open up to `1.40 s` patience before closing.
- **Lossless 20 s soft-split**: When continuous speech reaches `maxSegmentSeconds = 20.0`, `VadChunkedASR` never calls `vad.reset()`. Instead, it splits at the lowest-energy ~100 ms dip in the trailing 2–4 s, emits the prefix cleanly, and carries all post-dip frames seamlessly into the next open segment with zero dropped audio.
- **Memory-aware Apple Metal ASR tiers (`EngineSettings.asrTier`)**:
  - **Two-Pass High Accuracy** (default on `>= 20 GB` RAM when Power Saving is off): Pass 1 runs `ParakeetModel` (`mlx-community/parakeet-tdt-0.6b-v3`) on an adaptive preview cadence (`decodeIntervalSeconds = 0.75 s`, `max(decodeInterval, segmentSeconds / 6)`, scaling from `0.75 s` on 0–4.5 s speech up to `3.3 s` at 20 s; `1.5 s` and `/ 5` in Power Saving) via `HypothesisStabilizer` (`LocalAgreement-2`) for responsive live preview without `O(n²)` GPU thrashing; Pass 2 runs `Qwen3ASRModel` (`mlx-community/Qwen3-ASR-1.7B-8bit`) once on segment closure with 1-line meeting topic, canonical English vocabulary terms, and rolling last 2 sentences. Pass 2 replaces the segment's sentences cleanly in-place via `SentenceTracker` (`isUpgradedFinal = true`).
  - **Lightweight Single-Pass** (default on `<= 16 GB` RAM or Power Saving): runs `Qwen3ASRModel` (`mlx-community/Qwen3-ASR-0.6B-8bit`) for both preview and contextual final.
  - **Mandatory `< 0.8 s` short-segment echo guard (`Qwen3ASRContextBuilder`)**: segments shorter than `0.8 s` omit rolling prior sentences so trailing stubs can never echo earlier text.
  - Dynamic mid-meeting vocabulary and title edits update `MLXAudioRuntime` immediately with zero model reload; `Memory.cacheLimit` is capped at 256 MB.

## 4. TitaNet-small online speaker diarization

[`SpeakerDiarizer`](../Sources/Engine/SpeakerDiarizer.swift) + [`TitaNetEmbedder`](../Sources/Engine/SherpaOnnxWrappers.swift) (`nemo_en_titanet_small.onnx`, 192-dim embeddings) runs on system audio's **pre-AGC raw 16 kHz audio** when Speaker Labels are enabled:

- **Provisional peek**: Every 1.5 s during open speech segments (decoupled from adaptive ASR preview cadence via `VadChunkedASR.activeSpeechSpan`), the latest 1.5 s pre-AGC raw window is embedded so known speakers appear before segment closure.
- **Sliding-window finalization**: On segment close, overlapping 1.5 s windows (0.75 s hop) detect mid-segment turn changes without pauses (`EmbeddingMath.splitByVoice`), assign embeddings with tuned thresholds (`newSpeakerThreshold = 0.38`, `updateThreshold = 0.55`, `confirmSeconds = 5.0`, continuity margin `0.1`, configurable `maxSpeakers`), retroactively relabeling earlier segments once a candidate voice confirms as `S1`, `S2`, ….

## 5. `SentenceTracker`, acoustic paragraphing & 3-stage `TranslationScheduler`

- [`SentenceTracker`](../Sources/Engine/SentenceTracker.swift) closes a sentence when a committed word ends with `. ? !` (excluding abbreviations/initials) AND either a following committed word exists or the segment closes, enforcing `maxWords = 40` at clause boundaries. On a Pass-2 `isUpgradedFinal` update, it splits the contextual transcript cleanly and upgrades the segment's existing sentence IDs in-place (retracting any excess Pass-1 IDs).
- [`CaptionParagraphLayout`](../Sources/Meeting/CaptionParagraph.swift) groups sentences into acoustic paragraphs from ordered sentences + authoritative segment timestamps (`segmentTimes[segmentID]`). Across physical channels (`.mine` <-> `.remote`) it always starts a new paragraph; within remote audio it splits ONLY on distinct confirmed remote speaker labels (`Some(a) != Some(b)`) OR `prev.segmentID != curr.segmentID` with `currStart - prevEnd >= pauseSeconds` (default `1.2 s`).
- [`TranslationScheduler`](../Sources/Engine/TranslationScheduler.swift) runs three stages when **Translate to Chinese** is ON (when OFF, neither Opus-MT nor `llama-server` is loaded):
  1. **Draft (`OpusMTTranslator`)**: CPU INT8 Marian en-zh (`>>cmn_Hans<<`) via `CTranslate2Bridge.xcframework`, latest-wins, skipped once the LLM commits Chinese. Matched terms from [`GlossaryMatcher`](../Sources/Engine/GlossaryMatcher.swift) are protected with collision-free `QX<n>` placeholders and restored to `preferredTarget ?? canonicalTerm` (honoring `Term -> Preferred translation` vocabulary mappings!).
  2. **Incremental Commit (`LlamaServerManager` + [`LocalLLMTranslator`](../Sources/Engine/LocalLLMTranslator.swift))**: Bundled `llama-server` on `127.0.0.1` with `--poll 0 --reasoning off --cache-ram 2048` and `cache_prompt: true` running **Hy-MT3-7B** (default `>= 20 GB` RAM) or **Hy-MT3-1.8B** (`<= 16 GB` RAM / Power Saving). Uses Tencent's native static-prefix-first terminology layout (`Reference the following translations:`) so KV prompt caching stays hot across turns; mid-speech commits lock confirmed characters via `/apply-template` + `/completion` Assistant Prefill and character-level `LocalAgreement-2`. In default `refine` mode when `OpusMTTranslator` is active, Stage-2 mid-sentence LLM commits are skipped so fast CPU drafts serve live speech without wasted GPU calls; Stage-2 commits remain active in `continue` mode or whenever no draft translator is available.
  3. **Final (`refine` default / `continue` option)**: On sentence closure, `refine` mode (default, configurable in **Settings → Subtitles**) translates the full upgraded Pass-2 English sentence once via `/v1/chat/completions` (`cache_prompt: true`) for natural Chinese syntax; `continue` mode keeps the confirmed prefix locked.
- **Short-fragment isolation & Untranslated-English Echo Guard:** Pure spoken fillers (`um`, `uh`, `hmm`, `ah`, `oh`, etc.) resolve locally without LLM calls and never enter context history. Short fragments suppress context and retry on context repetition. Finalized English sentences with `>= 4` alphabetic words whose output contains `0` CJK characters trigger one explicit Chinese-only retry before failing cleanly so verbatim English echoes never enter captions.
- **Additive Live Auto-Refine (`LiveRollingRefiner`)**: When opted in, completed paragraph windows refine asynchronously in the background (online AI or optional local `Qwen3.5-9B` / `Gemma-4-26B-A4B`), attaching `refinedSource`/`refinedTarget` additively without altering raw originals or active speech.
- **Floating Subtitle Window (`FloatingSubtitlePanel`)**: Defaults to `sharingType = .none` (**Hide from Screen Sharing**, #48), toggleable live in Settings or the Appearance popover (automatically handling macOS 26's one-way `.none -> .readOnly` window latch while preserving exact frame and visibility).

## 6. Model management & lifecycle cleanup

- [`ModelManager`](../Sources/Engine/ModelManager.swift) verifies all v2 model groups by exact byte size under `~/Library/Application Support/SameWave/Models` (configurable), supports multi-repo Hugging Face & ModelScope speed probing and automatic mirror failover with resumable `.part` transfers, and adapts required groups to the active ASR, translation, Smart Turn, diarization, and rolling-refiner settings.
- On Pause, End, or app termination, `LocalSpeechPipeline` drains audio channels, flushes open segments, awaits pending translations, unloads MLX Metal models, cancels live rolling refinement, persists SwiftData lines (including additive refinements, speaker labels, and acoustic offsets), and terminates all `llama-server` processes cleanly.
