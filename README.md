# SameWave

A native macOS app for live English meeting captions, English-to-Simplified-Chinese simultaneous translation, multi-speaker identification, floating subtitles, and meeting notes. All local speech, turn-detection, diarization, and translation models run on Apple Silicon; no API key is needed for captions or live translation.

The interface supports English and Simplified Chinese. Open **SameWave → Settings… → General → App Language** to choose **Follow System** (the default), **English**, or **Chinese**. Your choice is saved automatically; quit and reopen SameWave to apply it. New AI Insights, including automatic updates and meeting summaries, use the active app language. Regenerate an insight after switching languages to create a version in the new language; saved versions retain their original text. English Markdown export templates and prompt source text remain in English.

![SameWave with a bilingual conversation and AI insights from a saved meeting](doc/images/samewave-overview.png)

- **Pure Swift 6 + Apple Metal v2 simultaneous interpretation engine.** Frame-causal speech AGC (`CausalSpeechAGC`) + frame-level Silero VAD (`SherpaOnnx.xcframework`) + lossless 20 s soft-split + Smart Turn v3.2 prosodic turn detection (`MLXAudioVAD`), memory-aware native Apple Metal ASR (`MLXAudioSTT`: Two-Pass **Parakeet-TDT 0.6B v3** live preview + **Qwen3-ASR 1.7B-8bit** contextual final on `>= 20 GB` Macs, or Lightweight **Qwen3-ASR 0.6B-8bit** on `<= 16 GB` Macs), pre-AGC **TitaNet-small** remote speaker diarization (`S1`, `S2`, …), **Opus-MT** CPU INT8 sub-30 ms instant drafts (`CTranslate2Bridge.xcframework`), and **Hy-MT3** (`Hy-MT3-7B` / `Hy-MT3-1.8B`) dedicated local translation via bundled `llama-server` with `--cache-ram 2048` KV prompt caching, sentence-final `Refine` mode, untranslated-English echo guard, and `Term -> Preferred translation` vocabulary mappings.
- **Dual-channel clarity.** Switch between **System Audio**, **Microphone**, or **Both** before starting, while recording, or while paused using the control dock, floating subtitle controls, or Settings > General. Live changes preserve warm recognition/translation models and finalize the removed input's last words. A failed device start keeps the previous source working. Your microphone is labeled **You**; system audio uses pre-AGC TitaNet (`newSpeakerThreshold = 0.38`, `updateThreshold = 0.55`) for remote speakers (**S1**, **S2**, …). Microphone-only meetings load TitaNet on demand when adding system audio; if it is missing, capture continues with a speaker-label notice.
- **Non-shrinking simultaneous translation & Live Auto-Refine.** Toggle **Translate to Chinese** (`ON` = English → Simplified Chinese, `OFF` = English-only subtitles with no Opus-MT or `llama-server` loaded). Opus-MT shows fast vocabulary-protected drafts until Hy-MT3 confirms stable Chinese; sentence-final `Refine` mode (default, switchable to `Continue`) delivers natural Chinese syntax without prefix-lock translationese. Optionally turn on **Live Auto-Refine** (using your configured online AI service with zero extra local RAM, or an optional offline local `Qwen3.5-9B` / `Gemma-4-26B-A4B` refiner) to polish completed paragraphs in the background additively while keeping raw originals 100% intact.
- **Flagship native floating subtitle window & macOS 26 UI.** Full adaptive Light & Dark appearance across the three-column workspace (with collapsible AI Insights Inspector, translucent floating control dock, and interactive live Subtitle Preview in Settings). Toggle a translucent dark-glass always-on-top `NSPanel` (`⌘⇧F`) that is **hidden from screen sharing and recordings by default** (`sharingType = .none`, toggleable live in Settings or the Appearance popover), with hover-reveal controls, Stacked and Side-by-Side layouts, 0%–100% opacity, Chinese/English font sizes, Show English, Show Speaker Labels, All Spaces, floating **Latest** pill, and click-through lock (`⌘⇧L` or menu bar to unlock).
- **Keep your notes & optional AI.** Prepare meetings, add personal/meeting vocabulary (`Term` or `Term -> Preferred translation`), pause and resume, revisit automatically saved SwiftData transcripts, export to Markdown, and optionally generate custom insights, summaries, and refined transcripts.

<details>
<summary>See meeting preparation and review</summary>

Screenshots from the Frontend Engineer Interview demo.

![Meeting preparation with vocabulary and a custom insight prompt](doc/images/meeting-preparation.png)

![Meeting review showing action items, decisions, and open questions](doc/images/meeting-review.png)

</details>

## Build and run

Requires **macOS 26+** on Apple Silicon (`arm64`), **Xcode 26+**, **CMake**, and [XcodeGen](https://github.com/yonaskolb/XcodeGen). No Rust toolchain is required.

Set `SIGN_ID` in [`build.sh`](build.sh) to an Apple Development certificate available on your Mac, then run from the repository root:

```sh
./build.sh
```

`build.sh` prepares `Vendor/SherpaOnnx.xcframework`, `Vendor/CTranslate2Bridge.xcframework`, and `Vendor/llama.cpp/` (via the scripts in `scripts/`), runs `xcodegen generate`, builds SameWave, signs every embedded dylib/helper and the `.app` bundle, verifies `codesign --verify --deep --strict`, replaces `~/Desktop/SameWave.app`, and launches it. For unsigned builds, tests, and signing details, see the [development guide](doc/06-development-and-validation.md).

On first use, grant **Microphone** and **Screen & System Audio Recording** permissions when prompted (macOS Speech Recognition permission is no longer required), and download the recommended local models for your Mac's memory tier (auto-selecting the faster of Hugging Face and ModelScope with resumable downloads and automatic failover) in **Settings → Models**.

## Your first meeting

1. Open **Settings → Models** and download the required local models for your chosen tier (or skip Opus-MT/Hy-MT3 if running English-only).
2. Click **New Meeting**. Optionally add a title, Markdown documents, or vocabulary (`Term` to keep in English, or `Term -> Preferred translation` for Chinese target overrides — applied live across Qwen3-ASR context, Opus-MT drafts, Hy-MT3 translation, and rolling/post-meeting refinement).
3. Toggle **Translate to Chinese** if desired, pick your audio source (**System Audio**, **Microphone**, or **Both**), and click **Start**.
4. Change Audio Source anytime from the dock, floating controls, or Settings > General without ending the meeting. Selecting Microphone/Both from System Audio unmutes the microphone; switching between Microphone and Both preserves mute. System Audio hides the mute button.
5. Toggle the floating subtitle window (`⌘⇧F`) anytime, pause/resume as needed, and click **End** to review or export your transcript.

The sidebar's permanent **Settings** button remains available with no meeting selected, with the AI Insights panel hidden, and with AI turned off.

For optional cloud/self-hosted AI features, turn on **Settings → General → Enable AI Services**, then configure your provider, API key, and model context window in **Settings → AI Services**. Preferences save automatically as you edit. Turning AI off stops AI tasks and hides workspace AI actions, including refinement, generation, refresh, extraction, and AI configuration shortcuts. Saved insights, summaries, and Original/Refined transcripts remain readable; manual vocabulary and preparation still work. General retains the master toggle, and AI Services retains the saved configuration read-only. Enabled but unconfigured AI still offers configuration guidance. See the [AI guide](doc/04-ai-insights-and-refinement.md).

To reuse a whole setup, right-click a meeting and choose **New Meeting with This Setup**, or use **Inherit Setup…** in draft preparation. Documents are independent local copies, vocabulary is merged without case-insensitive duplicates, and ordered insight definitions are copied without transcripts or AI results. In an existing draft, untouched defaults are replaced; customized insights are retained and nonduplicate definitions are appended. Deleting the original meeting cannot affect the new setup. The ordinary **New Meeting** button still creates a fresh draft immediately.

To reuse default insights, open **Settings → Insights**, click **Add Insight**, edit its instructions, focus, and automatic-generation preference, then **Save**. Drag the handles or use Move Up/Move Down in Settings or Meeting Preparation to persist their order. New meetings receive independent ordered copies. Remove always asks for confirmation: removing a default affects future meetings only, while removing a meeting insight retains its saved results in history.

## Privacy

Audio is neither saved nor uploaded. Speech recognition, speaker diarization, live translation, attached documents, and meeting history all run locally on your Mac.

Optional AI features send text to your configured service: transcript content, prompts, and applicable vocabulary. Vocabulary extraction sends Markdown content; attaching a document alone makes no AI request. See the [AI guide](doc/04-ai-insights-and-refinement.md) for details on what each feature sends.

## Explore further

- [Documentation index](doc/README.md) — architecture, 5-model pipeline, history, and AI.
- [Development guide](doc/06-development-and-validation.md) — dependency scripts, build, tests, permissions, and validation.
- [Contributing instructions](AGENTS.md) — project conventions and required checks.
