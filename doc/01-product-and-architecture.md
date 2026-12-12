# Product and Architecture

## 1. Product goals

SameWave aims to make one-on-one cross-language meetings a continuous workflow with little manual effort:

1. Listen simultaneously to the other participant's system playback and your microphone.
2. Recognize both streams locally in real time.
3. Choose English or Simplified Chinese independently for source and target; translate between different languages or display same-language recognition directly.
4. Produce a readable conversation organized by turns, rather than two unrelated caption streams.
5. Save meeting preparation before capture and save continuously during recording, supporting pause, switching, and crash recovery.
6. Support custom, timestamped, persistent AI insights and deliberate full summaries after configuring a provider. Local captions remain independent.

The app does not save audio. Its core data is a set of independently translated sentence or clause Sections carrying speaker, time, source, and translation. Live drafts translate before sentence completion; boundary confirmation proceeds separately. Each request translates the unit's own source, and rapid subsequent revisions are combined at a bounded dispatch cadence. Sealing unchanged source retains its identity and target; splitting an active unit at a late boundary invalidates translations covering the old combined text. Adjacent same-speaker Sections render as continuous paragraphs in live captions and history, with one speaker/time header per paragraph. Reading earlier captions suspends automatic scrolling.

## 2. Current stack

The app, executable, Swift module, project, and scheme are named `SameWave`; the test target is `SameWaveTests`, the bundle ID is `com.plus.samewave`, and the entry type is `SameWaveApp`. The interface supports English and Simplified Chinese. Settings opens on General, where App Language offers Follow System (the default), English, and Chinese. The choice saves immediately to the native per-app `AppleLanguages` preference; Follow System removes that override so future launches use the system preference. The app reads only its persistent domain when identifying an override, so inherited global languages never masquerade as an explicit selection. macOS per-app language settings use the same preference. English is the development language. Native string catalogs own UI and permission translations; SwiftUI localizes literal labels, while `String(localized:)` handles dynamic app-owned messages and errors. English plural rules belong in the catalog instead of concatenated words. Dates shown in meeting titles and version menus use native locale-aware formatting. System/framework errors and provider diagnostics retain their supplied details.

App identity, persisted IDs, recognition/translation language values, prompt source text, export templates, and generated meeting titles remain independent of interface language. New AI Insights use the active app language for conclusions, points, and summary items; all request paths share this language contract and context preflight counts the actual system prompt. Saved insight versions retain their original text; regeneration after a language change appends a new version. Editable meeting/insight titles, documents, vocabulary, transcripts, and saved results render verbatim. The initial default overview title is initialized in the current app language. Saved default titles are editable content; new meetings copy their exact text. The fixed full-summary title and section headings are localized only for presentation. Markdown export keeps English metadata, including its explicit date format. Language changes take effect when the app reopens, as explained beside the picker. Existing sessions continue in their launch language; changing the preference never restarts capture or rewrites saved content. `AppLanguageSettings` owns this preference independently of AI settings and the vocabulary editor; native bundles still resolve all translations at launch.

| Area | Technology | Purpose |
|---|---|---|
| UI | SwiftUI + Observation | Three-column window, native Settings forms, and floating subtitle `NSPanel` |
| macOS integration | AppKit | Lifecycle, floating `NSPanel` (click-through & all Spaces), save panels, menu bar |
| System audio | ScreenCaptureKit `SCStream` | All system output except this process (16 kHz mono Float32) |
| Microphone | AVFoundation `AVAudioEngine` + CoreAudio | System default or user-selected input device with hot switching |
| Speech recognition, AGC & turn detection | `SherpaOnnx.xcframework` (frame-level Silero VAD) + `MLXAudioSTT`/`MLXAudioVAD` (`ParakeetModel` v3 + `Qwen3ASRModel` 1.7B/0.6B + `SmartTurnModel` v3.2) | Frame-causal speech AGC (`CausalSpeechAGC`), lossless 20 s soft-split, Smart Turn v3.2 (`0.40 s` probe / `1.40 s` patience), and serialized Apple Silicon Metal two-pass (or lightweight single-pass) contextual ASR with `< 0.8 s` echo guard |
| Speaker diarization | `SherpaOnnx.xcframework` (NeMo TitaNet-small) | Online remote speaker clustering (`S1`, `S2`, …) on pre-AGC raw audio (`newSpeakerThreshold = 0.38`, `updateThreshold = 0.55`) with 1.5 s provisional peek and sliding-window finalization |
| Live translation | `CTranslate2Bridge.xcframework` (Opus-MT INT8) + bundled `llama-server` (`Hy-MT3-7B` / `Hy-MT3-1.8B`) | 3-stage draft / incremental commit / sentence-final `Refine` (or `Continue`) English → Simplified Chinese translation with `--cache-ram 2048` KV caching, `term -> target` glossary mappings, and untranslated-English echo guard; skipped when translation is off |
| Persistence | SwiftData | Isolated `SameWave/MeetingHistory.store` with foreign-model preflight guard |
| Cloud AI | `URLSession` + OpenAI `/chat/completions` | Optional insights, refinement, titles, Markdown vocabulary extraction |
| Secrets | Security / Keychain | API key storage |
| Project generation | XcodeGen | Generate Xcode projects from `project.yml` |
| Tests | XCTest | Pure pipeline logic, SwiftData safety, rendering, localization, and real 5-model smoke validation |

Local binary dependencies (`Vendor/SherpaOnnx.xcframework`, `Vendor/CTranslate2Bridge.xcframework`, `Vendor/llama.cpp/`) are built/fetched reproducibly by scripts in `scripts/` and excluded from git. No Rust toolchain is required.

## 3. Repository structure

| Path | Responsibility |
|---|---|
| [`Sources/`](../Sources/) | App source and resources |
| [`Sources/Resources/`](../Sources/Resources/) | Asset Catalog, Info.plist, entitlements |
| [`doc/`](./) | Domain references, requirements, decisions |
| [`project.yml`](../project.yml) | XcodeGen declaration; target and build-setting source of truth |
| [`build.sh`](../build.sh) | Local build, stable signing, installation, launch |
| [`README.md`](../README.md) | Product, usage, privacy, getting started |
| [`AGENTS.md`](../AGENTS.md) | Collaboration, change, and validation rules |

`SameWave.xcodeproj` is generated locally from `project.yml`. It is neither versioned nor maintained manually.

## 4. Component relationships

```mermaid
flowchart LR
    SYS[System output audio] --> SCK[SystemAudioCaptureSCK]
    MIC[Microphone] --> MC[MicrophoneCapture]
    VS[SpeechVocabularySettings\nUserDefaults] --> CO
    MW[Meeting workspace / documents / terms / definitions] --> CO
    MW --> IE
    VS --> TR
    MD[Selected Markdown content] --> VI[VocabularyImportController]
    VI --> VG[VocabularyGenerator]
    VG --> VI
    VI --> VE[VocabularyEditorStore\nExplicit vocabulary commits]
    VE --> VS
    SCK --> PIPE[LocalSpeechPipeline actor\nMLXAudioRuntime + Silero VAD + TitaNet]
    MC --> PIPE
    PIPE --> TS[TranslationScheduler actor\nOpus-MT draft + Hy-MT3 llama-server]
    TS --> CS[CaptionStore\nBoard snapshots + acoustic paragraphs]
    CS --> CV[CaptionsView & FloatingSubtitleView]
    CO --> PIPE
    CO --> HS[MeetingHistoryStore\nSwiftData]
    HS --> SIDE[History sidebar / details / export]
    CO --> IE[InsightEngine]
    HS --> TR[TranscriptRefiner]
    HS --> TG[MeetingTitleGenerator]
    IE --> OP[OpenAICompatibleProvider]
    TR --> OP
    TG --> OP
    VG --> OP
    AI[AISettings\nShared app AI configuration] --> IE
    AI --> TR
    AI --> TG
    AI --> VI
    OP --> CLOUD[User-selected AI service]
    IE --> HS
    HS --> INS[AI Insights Inspector / saved timeline]
```

Turning off AI synchronously asks app assembly to cancel the coordinator’s insight, refinement/title, and meeting vocabulary owners, plus personal vocabulary extraction and settings service checks. Cancellation preserves local work and retained results. `AISettings.isAvailable` combines the master switch with connection validity; `isConfigured` includes connection, context-window, and credential-storage validity.

Workspace presentation checks `isEnabled` separately: explicitly disabled AI has no Refine, Generate, Refresh, extraction, or enable-AI launcher. Saved insight versions, summaries, and Original/Refined display remain available offline. Enabled but unconfigured AI keeps configuration guidance. Settings lives exclusively at the far-right end of the center stage header and `⌘,` (always reachable regardless of AI state, sidebar/inspector visibility, or meeting selection); General always retains the master toggle.

`CaptureCoordinator` orchestrates runtime work; `CaptionStore` is the only write boundary for the live conversation model. SwiftUI views primarily read observable state and invoke coordinator actions.

The main control dock, floating subtitle hover bar, and Settings > General all route Audio Source changes through `CaptureCoordinator.setAudioSource(_:)`. Draft and paused changes update preferences without opening devices. Recording changes open the replacement before draining removed inputs, retain the shared local model stack, and commit the source/mute state only after capture starts successfully. Source and mute transitions share a lifecycle gate; Pause, End, and Quit wait before tearing down capture. Transient lifecycle states disable source controls.

## 5. Layers and responsibilities

### 5.1 App assembly

[`Sources/App/SameWaveApp.swift`](../Sources/App/SameWaveApp.swift):

- Creates the main window, Settings sheets/menu command, and menu-bar entry. Personal vocabulary editing lives inside Settings.
- `AppDelegate` creates and connects `CaptureCoordinator`, `MeetingHistoryStore`, `AISettings`, `InsightEngine`, `TranscriptRefiner`, `MeetingTitleGenerator`, `VocabularyEditorStore`, and its `VocabularyImportController`.
- Requests speech/microphone permissions at launch and restores the last selected meeting. Interrupted recordings become paused and drafts remain drafts; no valid selection chooses the most recently created meeting, or the empty state when none exist.
- Shows a blocking error if SwiftData cannot open, without starting a nonpersistent alternative.

### 5.2 Capture and local 5-model engine

- [`SystemAudioCaptureSCK.swift`](../Sources/Capture/SystemAudioCaptureSCK.swift): system audio → mono 16 kHz Float32 samples.
- [`MicrophoneCapture.swift`](../Sources/Capture/MicrophoneCapture.swift): CoreAudio input device enumeration + `AVAudioEngine` capture with explicit device selection and hot switching.
- [`SpeechVocabularySettings.swift`](../Sources/Capture/SpeechVocabularySettings.swift): English defaults, normalization, and UserDefaults persistence.
- [`SherpaOnnxWrappers.swift`](../Sources/Engine/SherpaOnnxWrappers.swift): actor-isolated frame-level `SileroVADEngine` (`min_silence_duration = 0.001`, `min_speech_duration = 0.001`) and `TitaNetEmbedder`, each pinned to a QoS-configured `DispatchSerialQueue` executor.
- [`CausalSpeechAGC.swift`](../Sources/Engine/CausalSpeechAGC.swift), [`SmartTurnDetector.swift`](../Sources/Engine/SmartTurnDetector.swift), & [`MLXAudioASR.swift`](../Sources/Engine/MLXAudioASR.swift): pure-Swift `vDSP` causal speech AGC, `TurnEndDetector` / `MLXSmartTurnDetector`, `Qwen3ASRContextBuilder` (enforcing `< 0.8 s` short-segment echo guard), and the single serialized `MLXAudioRuntime` actor owning `ParakeetModel`, `Qwen3ASRModel`, and `SmartTurnModel` on Apple Metal.
- [`GlossaryMatcher.swift`](../Sources/Engine/GlossaryMatcher.swift): shared deterministic longest-span matcher supporting exact terms, `term -> target` preferred translations, plurals/possessives/inflections, dotted/Title-case acronym drift, and 2–4 word whitespace/hyphen joins with zero everyday-English false positives.
- [`OpusMTTranslator.swift`](../Sources/Engine/OpusMTTranslator.swift): actor-isolated CTranslate2 INT8 CPU Opus-MT en-zh draft translator with `QX<n>` glossary placeholder protection honoring optional preferred target overrides and automatic raw fallback.
- [`LlamaServerManager.swift`](../Sources/Engine/LlamaServerManager.swift) & [`LocalLLMTranslator.swift`](../Sources/Engine/LocalLLMTranslator.swift): bundled `llama-server` lifecycle management, `--help` flag probing (`--poll 0`, `--reasoning off`, `--cache-ram 2048`), `Hy-MT3` native KV-cached terminology prompt, `/apply-template` + `/completion` Assistant Prefill, and untranslated-English echo guard.
- [`LiveRollingRefiner.swift`](../Sources/Insights/LiveRollingRefiner.swift): opt-in background rolling paragraph refinement (`RollingWindowGrouper`, online `LLMProvider` or local `llama-server` strict JSON Schema backend with `cache_prompt: true`, bounded max-2 concurrency, additive persistence).
- [`DesignTokens.swift`](../Sources/Shared/DesignTokens.swift): dynamic Light & Dark macOS 26 color tokens shared across SwiftUI views and `HistoryTranscriptView`'s AppKit `NSTextView`.
- [`VadChunkedASR.swift`](../Sources/Engine/VadChunkedASR.swift), [`LocalAgreement.swift`](../Sources/Engine/LocalAgreement.swift), [`SentenceTracker.swift`](../Sources/Engine/SentenceTracker.swift), [`SpeakerDiarizer.swift`](../Sources/Engine/SpeakerDiarizer.swift), [`TranslationScheduler.swift`](../Sources/Engine/TranslationScheduler.swift), [`LocalSpeechPipeline.swift`](../Sources/Engine/LocalSpeechPipeline.swift): pure Swift 6 streaming pipeline.
- [`ModelManager.swift`](../Sources/Engine/ModelManager.swift) & [`EngineSettings.swift`](../Sources/Engine/EngineSettings.swift): model manifest verification, HF/ModelScope speed probe and resumable failover downloads, and persisted engine/overlay preferences.

### 5.3 Live domain

- [`CaptureCoordinator.swift`](../Sources/Meeting/CaptureCoordinator.swift): lifecycle, audio source selection, hot microphone switching, local pipeline orchestration, and persistence scheduling.
- [`MeetingModels.swift`](../Sources/Meeting/MeetingModels.swift): multi-speaker `Speaker` (`.mine` / `.remote(label:)`), lifecycle, and `Section` state including committed/pending Chinese spans and acoustic offsets.
- [`CaptionStore.swift`](../Sources/Meeting/CaptionStore.swift): throttled board snapshots, chronological sections, acoustic paragraph layout, and restore.
- [`CaptionParagraph.swift`](../Sources/Meeting/CaptionParagraph.swift): acoustic silence-gap and speaker-change paragraph grouping shared by live captions, floating subtitles, and history.

### 5.4 Data and output

- [`MeetingHistory.swift`](../Sources/History/MeetingHistory.swift): SwiftData models, incremental upsert, recovery, deletion; `MeetingWorkspace.swift` owns preparation models and `InsightSnapshot.swift` owns append-only results.
- Setup inheritance is a local workspace transaction, not AI work. It copies documents into independent per-meeting ownership, merges vocabulary, and copies ordered definitions without transcript or generated results. An initial-default snapshot distinguishes untouched defaults from user customization. One persisted `orderedDefinitions` sequence drives preparation, inspector reading, automatic tie-breaking, batch dispatch, and export.
- [`TranscriptExporter.swift`](../Sources/History/TranscriptExporter.swift): live or saved meeting Markdown export.
- [`Support.swift`](../Sources/Shared/Support.swift): text validity and shared date formats.

### 5.5 AI infrastructure and use cases

- [`InsightModels.swift`](../Sources/Insights/InsightModels.swift): the structured response, exact request evidence, and conservative full-input budget.
- [`InsightEngine.swift`](../Sources/Insights/InsightEngine.swift): interval/content scheduling, manual priority, cancellation, immediate snapshot persistence, and local save retry.
- [`MeetingRefinementController.swift`](../Sources/Insights/MeetingRefinementController.swift): one coordinator-retained owner per meeting for refinement/title tasks, progress, and errors across navigation; results save through history to the original meeting.
- [`TranscriptRefiner.swift`](../Sources/Insights/TranscriptRefiner.swift): independent post-meeting proofreading, retranslation, glossary merging in batches.
- [`MeetingTitleGenerator.swift`](../Sources/Insights/MeetingTitleGenerator.swift): one-shot title requests parallel to refinement, input budgets, output validation.
- [`LLMProvider.swift`](../Sources/AI/LLMProvider.swift): minimal provider protocol, errors, provider configuration.
- [`OpenAICompatibleProvider.swift`](../Sources/AI/OpenAICompatibleProvider.swift): the sole HTTP implementation.
- [`AISettings.swift`](../Sources/AI/AISettings.swift): app-wide UserDefaults + Keychain configuration, immediate master switch, and availability validation.
- [`AISettingsController.swift`](../Sources/AI/AISettingsController.swift): direct bindings to persisted preferences and cancellable connection-test/model-discovery state. Settings dismissal invalidates checks; preferences are already saved.
- [`JSONResponseParser.swift`](../Sources/AI/JSONResponseParser.swift): shared strict JSON decoding boundary.
- [`VocabularyImportController.swift`](../Sources/Capture/VocabularyImportController.swift): app-owned import state, per-request results, current progress, stop/retry, selective saving.
- [`VocabularyEditorView.swift`](../Sources/Capture/VocabularyEditorView.swift): shared native grouped-form sections for manual editing and extraction in meeting sheets and the embedded Settings tab. Closing either presenter preserves unfinished app-session work; Stop and Discard are explicit actions.

### 5.6 Presentation

- [`MainView.swift`](../Sources/App/MainView.swift): three-column container, draggable Inspector width, and long-lived translation-session attachment.
  The inspector seam reserves one layout point at rest, hover, and drag. Its raised ten-point grab strip extends three points into the meeting pane and seven into the inspector, above adjacent native scrollbars; the wider hover highlight is an overlay and never reflows either pane.
- [`WorkspaceUIState.swift`](../Sources/Shared/WorkspaceUIState.swift): observable workspace UI state coordinating sidebar visibility, menu commands, contextual sheets, transcript display preference, and inline `⌘F` search.
- [`MeetingSidebar.swift`](../Sources/App/MeetingSidebar.swift): SwiftData history query, quick filter, optimistic undoable deletion, hover/context-menu actions, clean `+ New Meeting` footer, and per-meeting background AI activity.
- [`MeetingStage.swift`](../Sources/App/MeetingStage.swift): context-aware preparation/live/history stage, uniform whisper-quiet `StageHeader` (`[◧]` + title/status on the left and `[⚙] [◫]` on the far right across every state), inline [`TranscriptSearch.swift`](../Sources/History/TranscriptSearch.swift) (`⌘F`) bar below the header divider, floating [`UndoToastCenter.swift`](../Sources/Shared/UndoToastCenter.swift) undo banner anchored above the bottom dock, bottom-center floating glass `EndedMeetingDock` (`[Refined | Original]`, icon-only `Refine`, `Find`, `Setup`, `Export`), and bottom-center `MeetingControlDock` (translation toggle, icon-only audio source selector, mic mute, floating subtitle toggle, live session tools, and circular transport buttons); `MeetingPreparationView.swift` edits owned preparation.
- [`InsightInspector.swift`](../Sources/App/InsightInspector.swift): intent-driven ungenerated launch card (`Generate Insights`), clipped scroll content below an opaque header, inline `+ Add Insight` management, peer insight cards with hover-disclosed secondary actions, live/history generation, independent saved versions, offline reading, and save retry.
- [`CaptionsView.swift`](../Sources/Meeting/CaptionsView.swift): live paragraph list with dedicated Chinese and English blocks at natural height (no height reservation) and reader-controlled scroll-follow.
- [`HistoryDetailView.swift`](../Sources/History/HistoryDetailView.swift): observed saved-line snapshot, one Section index, and original-source paragraph grouping. [`HistoryTranscriptView.swift`](../Sources/History/HistoryTranscriptView.swift) presents a single selectable AppKit text document, measuring its complete extent when text or width changes.
- [`InsightResultCard.swift`](../Sources/Insights/InsightResultCard.swift): concise results with independent reading state, history, and local save retry. [`MeetingSummaryCards.swift`](../Sources/Insights/MeetingSummaryCards.swift) renders the expanded named sections.
- [`MeetingPreparationView.swift`](../Sources/Meeting/MeetingPreparationView.swift): four preparation cards and retained-result archive. `MeetingContextView.swift` owns attachment controls; `MeetingVocabularyView.swift` hosts the shared vocabulary editor; `InsightDefinitionEditor.swift` owns definition edits.
- [`SettingsView.swift`](../Sources/App/SettingsView.swift): General, AI Services, Vocabulary, and Insights tabs with native sheet routing over the current main/preparation surface; AI configuration actions select General when AI is off and AI Services when it is on. One shared Done footer dismisses every tab. Preference editing saves automatically, independently of dismissal.
- [`GeneralSettingsView.swift`](../Sources/App/GeneralSettingsView.swift): language picker and AI master switch, both with native title/subtitle labels. [`AppLanguageSettings.swift`](../Sources/App/AppLanguageSettings.swift) owns the native per-app language preference.
- [`DefaultInsightSettings.swift`](../Sources/Insights/DefaultInsightSettings.swift): locally persisted reusable insight content shared by Settings and the coordinator. New drafts copy value templates into independently owned definitions; existing meetings never resync. The shared insight editor commits complete items explicitly.
- [`AISettingsView.swift`](../Sources/AI/AISettingsView.swift): renders automatically saved AI preferences, inline validation, model discovery, and connection testing.
- [`TrafficLightConfigurator.swift`](../Sources/App/TrafficLightConfigurator.swift): macOS window button positioning after hiding the title bar.

### 5.7 Resources

- [`Assets.xcassets`](../Sources/Resources/Assets.xcassets/): app icon and assets.
- [`Info.plist`](../Sources/Resources/Info.plist): generated app properties.
- [`SameWave.entitlements`](../Sources/Resources/SameWave.entitlements): microphone and runtime permission declarations.

### 5.8 Tests and concurrency

- [`CaptionStoreTests.swift`](../Tests/CaptionStoreTests.swift): board snapshot ingestion, non-shrinking display, acoustic paragraph recalculation, restore.
- [`FiveModelPipelineTests.swift`](../Tests/FiveModelPipelineTests.swift) & [`ProInterpreterV2Tests.swift`](../Tests/ProInterpreterV2Tests.swift): `LocalAgreement`, `HypothesisStabilizer`, `AudioResampler`, `CausalSpeechAGC`, `VadChunkedASR` (20 s soft-split, Smart Turn v3.2, pre-AGC raw routing), `SentenceTracker` (Pass-2 in-place upgrades), `SpeakerTracker`, `SpeakerDiarizer`, `MLXAudioASR` context echo guard, 3-stage `TranslationScheduler`, `LocalLLMTranslator` (`Hy-MT3` cached prompt, echo guard, `term -> target`), `LiveRollingRefiner`, `ModelManager`, `LlamaServerManager`, and floating subtitle screen-share hiding (`sharingType`).
- [`AccuracyBenchmarkTests.swift`](../Tests/AccuracyBenchmarkTests.swift): opt-in 100% silent multi-accent offline evaluation harness running the production v2 pipeline against `~/.samewave-eval/manifest.json` and scored by [`scripts/score_eval.py`](../scripts/score_eval.py).
- [`RealFiveModelSmokeTests.swift`](../Tests/RealFiveModelSmokeTests.swift): opt-in real 5-model end-to-end audio smoke test (`SAMEWAVE_RUN_REAL_SMOKE=1`).
- [`MeetingHistoryStoreTests.swift`](../Tests/MeetingHistoryStoreTests.swift): in-memory upsert, multi-speaker & acoustic timing persistence, foreign-model guard, and empty-workspace retention. `MeetingWorkspaceTests.swift` also verifies on-disk reopen and artifact ownership.
- [`HistoryPerformanceTests.swift`](../Tests/HistoryPerformanceTests.swift): native opening and Original/Refined latency with complete 500-Section content and layout checks. [`HistoryTranscriptTests.swift`](../Tests/HistoryTranscriptTests.swift) verifies observed changes, selection/copy, and record replacement; `CaptionPresentationTests.swift` covers stable history geometry and live caption positions.
- [`InsightEngineTests.swift`](../Tests/InsightEngineTests.swift): full input, scheduling, priority, cancellation, versioned persistence, failures, and strict result parsing.
- [`OpenAICompatibleProviderTests.swift`](../Tests/OpenAICompatibleProviderTests.swift): Structured Outputs request contracts and built-in models.
- [`TranscriptRefinerTests.swift`](../Tests/TranscriptRefinerTests.swift): line/character batch boundaries, English-only vs English→Chinese prompts, multi-speaker prefix stripping. [`MeetingRefinementControllerTests.swift`](../Tests/MeetingRefinementControllerTests.swift) verifies retained progress, concurrent owners, background saves/titles, failure/retry, partial success, deletion, and scoped persistence recovery.
- [`MeetingTitleGeneratorTests.swift`](../Tests/MeetingTitleGeneratorTests.swift): title requests, context, output bounds.
- [`SpeechVocabularySettingsTests.swift`](../Tests/SpeechVocabularySettingsTests.swift): defaults, normalization, persistence.
- Both targets use `SWIFT_STRICT_CONCURRENCY: complete`; C/C++ inference handles are wrapped in actors with QoS-configured `DispatchSerialQueue` executors and RAII owner boxes — zero `@unchecked Sendable` or `nonisolated(unsafe)`.

## 6. UI information architecture

```text
┌────────────────┬────────────────────────────────────────┬────────────────────┐
│ Meetings       │ Live captions / History details        │ AI Insights        │
│                │                                        │                    │
│ Draft meetings │ Preparation / Speaker 14:32             │ Custom insight     │
│ Recording…     │ Target text (primary)                  │ Generate / History │
│ Paused         │ Source text (secondary if translated)  │ Saved result times │
│ Ended meetings │                                        │ Topics / Actions   │
│                │ [Source → Target][Mic][Pause][End]      │ Full summary       │
└────────────────┴────────────────────────────────────────┴────────────────────┘
```

- The center owns transcripts and draft preparation; insight cards belong to the right Inspector. Definitions follow the persisted preparation order, with newest-first creation/UUID tie-breaking for existing zero-index records and meeting-wide sections last after End. Structured overviews and full summaries display Topics, Suggestions, Action Items, Decisions, and Open Questions directly as cards, with shared generation/history controls and no enclosing summary card. Each insight owns its history. All result content is read on the cards or in export, without a Details screen or generated supporting quotes. Preparation contains four concise cards, a draft Inherit Setup menu, and shared accessible insight reorder/removal controls. Vocabulary previews up to twelve terms in wrapping chips; its management sheet shows the complete read-only Context file list.
- History, live captions, and preparation share the main window; optional floating subtitles use a separate native `NSPanel`.
- The control dock occupies a centered floating glass capsule at the bottom of the stage across Draft, Recording, Paused, and Ended meetings, keeping `StageHeader` uniform with `[◧]` + title/status on the left and `[⚙] [◫]` on the far right. `HistoryTextScrollView` reserves `96 pt` of bottom clearance past the final line so long ended transcripts always scroll cleanly above `EndedMeetingDock`, and `UndoToastView` anchors safely above the dock.
- Inspector width is draggable and persists through `@AppStorage`.
- Settings is a native sheet with General, Subtitles, Models, AI Services, Vocabulary, and Insights tabs. General initially contains App Language and Enable AI Services with native title/subtitle labels. AI connection fields and compound controls use the same hierarchy. General preferences save immediately; only language changes require relaunch. When AI is off, AI Services retains its configuration read-only, with guidance to General; workspace AI launchers are hidden. The single global Settings button in the center stage header (`[⚙] [◫]`) remains available even with both sidebars collapsed or no selection. When AI is enabled, Configure AI Services selects its tab in the same 600×540 sheet. `AISettings` persists edits directly; `SettingsNavigation` owns presentation and service checks, not a connection draft. Native grouped forms retain fixed Done footers. Vocabulary directly embeds the shared editor without a second heading, landing page, window, or nested sheet. Choosing files is local; Extract explicitly sends text and is hidden when AI is off. Both vocabulary hosts preserve manual edits, suggestions, reading state, and background extraction across dismissal. Suggested Terms owns its review actions and feedback; vocabulary commits never submit another draft. Only uniform 36-point saved-term rows are lazy within the form's single scroll container, preserving reading position and bounded tab-switch work.

## 7. Platform and permissions

The deployment target is macOS 26.0. Required capabilities:

- Screen recording: ScreenCaptureKit system audio access.
- Microphone: input access when microphone captions are enabled.
- Speech recognition: SpeechAnalyzer.
- Translation language resources: prepared by the system on first use of a language pair.
- Network: local captions/translation need no persistent connection; AI requires an enabled master switch and a configured provider.

App Sandbox is disabled to reduce restrictions on capture and model resources. Hardened Runtime is enabled with the audio-input entitlement.

## 8. Privacy boundaries

“Local” applies to the live captioning pipeline: audio, ASR, Apple Translation, and SwiftData run on-device. AI insights, refinement, and titles send transcript text to the user's selected third-party endpoint. Refinement sends the complete personal vocabulary frozen at operation start; insights send the full current applicable meeting/personal vocabulary and retain an exact input snapshot; title requests send no vocabulary. README and the AI guide describe these boundaries; settings helper text focuses on the controls and their immediate effects.

## Phase 2 boundaries

Meeting workspaces own documents, confirmed vocabulary, custom definitions, and append-only insight snapshots. Markdown attachments supply vocabulary extraction; document retrieval, goals, templates, cross-meeting projects, and notifications remain candidate extensions. See [Phase 2](phase-2-spec.md) for adopted choices and [validation](phase-2-validation.md) for evidence. No new third-party dependency or generic project framework was added.
