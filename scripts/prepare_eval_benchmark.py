#!/usr/bin/env python3
"""Prepare a silent, offline multi-accent English + EN->ZH evaluation benchmark.

Downloads and normalizes ~13-14 minutes of public, ungated Hugging Face speech
across three complementary buckets into `~/.samewave-eval/` (or `--output-dir` /
`SAMEWAVE_EVAL_DIR`):
  1. `edacc_multi_accent`: real Zoom conversations from `edinburghcstr/edacc`
     covering Chinese (Mandarin), Indian English, and Korean L1 speakers.
  2. `acl6060_tech_enzh`: real ACL technical conference talks by non-native
     researchers from `ymoslem/acl-6060` with human post-edited EN transcripts,
     human post-edited Simplified ZH translations, and curated technical terms.
  3. `multi_speaker_meeting`: real 4-speaker meeting window from
     `edinburghcstr/ami` (`ihm/test`, `IS1009a`) reconstructed on its authentic
     acoustic timeline with real pauses, brief overlaps, and speaker ground truth.

All audio stays strictly outside git and is never played through speakers.
"""

from __future__ import annotations

import argparse
import array
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlparse
from urllib.request import ProxyHandler, Request, build_opener
import wave

HF_DATASETS_SERVER = "https://datasets-server.huggingface.co"
SAMPLE_RATE = 16_000
SAMPLE_WIDTH = 2
CHANNELS = 1
LEADING_SILENCE_SEC = 0.5
TRAILING_SILENCE_SEC = 1.0
NON_SPEECH_TAG_RE = re.compile(r"<[^>]+>")
WHITESPACE_RE = re.compile(r"\s+")


def detect_proxies() -> dict[str, str]:
    """Resolve HTTP/HTTPS proxies from env vars or macOS system configuration."""
    proxies: dict[str, str] = {}
    for scheme in ("http", "https"):
        val = os.environ.get(f"{scheme.upper()}_PROXY") or os.environ.get(f"{scheme}_proxy")
        if val:
            proxies[scheme] = val
    if proxies or sys.platform != "darwin":
        return proxies

    try:
        out = subprocess.check_output(["scutil", "--proxy"], text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return proxies

    fields: dict[str, str] = {}
    for line in out.splitlines():
        m = re.match(r"^\s*([A-Za-z0-9_]+)\s*:\s*(.+?)\s*$", line)
        if m:
            fields[m.group(1)] = m.group(2)

    if fields.get("HTTPEnable") == "1" and fields.get("HTTPProxy") and fields.get("HTTPPort"):
        proxies["http"] = f"http://{fields['HTTPProxy']}:{fields['HTTPPort']}"
    if fields.get("HTTPSEnable") == "1" and fields.get("HTTPSProxy") and fields.get("HTTPSPort"):
        proxies["https"] = f"http://{fields['HTTPSProxy']}:{fields['HTTPSPort']}"
    return proxies


def find_ffmpeg() -> str:
    """Locate ffmpeg binary for silent in-memory PCM normalization."""
    found = shutil.which("ffmpeg")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    raise RuntimeError("ffmpeg is required to normalize audio to 16 kHz mono 16-bit PCM WAV.")


class HFClient:
    """Minimal dependency-free HTTP client with proxy auto-detection and retries."""

    def __init__(self, timeout: float = 45.0, max_retries: int = 4) -> None:
        self.timeout = timeout
        self.max_retries = max_retries
        proxies = detect_proxies()
        self.opener = build_opener(ProxyHandler(proxies)) if proxies else build_opener()
        if proxies:
            sanitized: dict[str, str] = {}
            for scheme, raw_url in proxies.items():
                parsed = urlparse(raw_url)
                host = parsed.hostname or ""
                port = f":{parsed.port}" if parsed.port else ""
                p_scheme = f"{parsed.scheme}://" if parsed.scheme else ""
                sanitized[scheme] = f"{p_scheme}{host}{port}" if host else "<configured>"
            print(f"[proxy] Using detected proxy: {sanitized}", flush=True)

    def get_bytes(self, url: str) -> bytes:
        last_err: Exception | None = None
        for attempt in range(1, self.max_retries + 1):
            try:
                req = Request(url, headers={"User-Agent": "SameWave-Eval-Prep/1.0"})
                with self.opener.open(req, timeout=self.timeout) as resp:
                    return resp.read()
            except (HTTPError, URLError, TimeoutError, OSError) as exc:
                last_err = exc
                if attempt < self.max_retries:
                    time.sleep(min(8.0, 1.5 * attempt))
        raise RuntimeError(f"Failed to download {url}: {last_err}")

    def get_json(self, path: str, params: dict[str, Any]) -> dict[str, Any]:
        url = f"{HF_DATASETS_SERVER}{path}?{urlencode(params)}"
        raw = self.get_bytes(url)
        return json.loads(raw.decode("utf-8"))

    def fetch_rows(
        self, dataset: str, config: str, split: str, offset: int, count: int
    ) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        cursor = offset
        remaining = count
        while remaining > 0:
            batch_len = min(100, remaining)
            data = self.get_json(
                "/rows",
                {
                    "dataset": dataset,
                    "config": config,
                    "split": split,
                    "offset": cursor,
                    "length": batch_len,
                },
            )
            rows = data.get("rows", [])
            if not rows:
                break
            out.extend(rows)
            cursor += len(rows)
            remaining -= len(rows)
        return out

    def fetch_filtered_rows(
        self, dataset: str, config: str, split: str, where: str, max_rows: int = 500
    ) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        offset = 0
        while len(out) < max_rows:
            batch_len = min(100, max_rows - len(out))
            data = self.get_json(
                "/filter",
                {
                    "dataset": dataset,
                    "config": config,
                    "split": split,
                    "where": where,
                    "offset": offset,
                    "length": batch_len,
                },
            )
            rows = data.get("rows", [])
            if not rows:
                break
            out.extend(rows)
            offset += len(rows)
            if offset >= data.get("num_rows_total", 0):
                break
        return out


def decode_to_pcm16_mono(audio_bytes: bytes, ffmpeg_path: str) -> array.array:
    """Decode arbitrary WAV/audio bytes to 16 kHz mono signed 16-bit little-endian PCM."""
    proc = subprocess.run(
        [
            ffmpeg_path,
            "-v",
            "error",
            "-i",
            "pipe:0",
            "-f",
            "s16le",
            "-acodec",
            "pcm_s16le",
            "-ar",
            str(SAMPLE_RATE),
            "-ac",
            str(CHANNELS),
            "pipe:1",
        ],
        input=audio_bytes,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout:
        stderr = proc.stderr.decode("utf-8", errors="replace").strip()
        raise RuntimeError(f"ffmpeg decode failed (rc={proc.returncode}): {stderr}")
    samples = array.array("h")
    samples.frombytes(proc.stdout)
    if sys.byteorder != "little":
        samples.byteswap()
    return samples


def write_wav_pcm16(path: Path, samples: array.array) -> None:
    """Write 16 kHz mono 16-bit PCM WAV atomically."""
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(".wav.tmp")
    raw = array.array("h", samples)
    if sys.byteorder != "little":
        raw.byteswap()
    with wave.open(str(tmp_path), "wb") as wf:
        wf.setnchannels(CHANNELS)
        wf.setsampwidth(SAMPLE_WIDTH)
        wf.setframerate(SAMPLE_RATE)
        wf.writeframes(raw.tobytes())
    tmp_path.replace(path)


def validate_wav(path: Path) -> dict[str, Any]:
    """Verify strict 16 kHz mono 16-bit PCM WAV format and non-zero speech energy."""
    if not path.is_file():
        raise RuntimeError(f"Missing WAV file: {path}")
    with wave.open(str(path), "rb") as wf:
        ch = wf.getnchannels()
        sw = wf.getsampwidth()
        sr = wf.getframerate()
        nframes = wf.getnframes()
        raw = wf.readframes(nframes)
    if ch != CHANNELS or sw != SAMPLE_WIDTH or sr != SAMPLE_RATE:
        raise RuntimeError(
            f"Invalid WAV format for {path}: ch={ch}, sw={sw}, sr={sr} "
            f"(expected ch={CHANNELS}, sw={SAMPLE_WIDTH}, sr={SAMPLE_RATE})"
        )
    if nframes == 0:
        raise RuntimeError(f"Empty WAV file: {path}")
    if len(raw) != nframes * ch * sw:
        raise RuntimeError(
            f"Truncated WAV file {path}: read {len(raw)} bytes, expected {nframes * ch * sw}"
        )

    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder != "little":
        samples.byteswap()
    sum_sq = 0.0
    peak = 0
    for s in samples:
        a = abs(s)
        if a > peak:
            peak = a
        sum_sq += float(s) * float(s)
    rms = math.sqrt(sum_sq / len(samples)) / 32768.0
    peak_norm = peak / 32768.0
    if rms < 0.001 or peak_norm < 0.02:
        raise RuntimeError(f"WAV appears silent/corrupt ({path}): rms={rms:.6f}, peak={peak_norm:.4f}")
    return {
        "duration_sec": round(nframes / float(SAMPLE_RATE), 3),
        "rms": round(rms, 5),
        "peak": round(peak_norm, 4),
    }


def clean_spoken_text(raw: str) -> str:
    """Remove corpus non-speech tags like <LAUGH> and normalize whitespace."""
    cleaned = NON_SPEECH_TAG_RE.sub(" ", raw)
    cleaned = WHITESPACE_RE.sub(" ", cleaned).strip()
    return cleaned


def download_and_decode_parallel(
    client: HFClient, urls: list[str], ffmpeg_path: str, max_workers: int = 8
) -> list[array.array]:
    """Fetch audio files in parallel and normalize each to 16 kHz mono PCM16."""

    def fetch_one(url: str) -> array.array:
        raw = client.get_bytes(url)
        return decode_to_pcm16_mono(raw, ffmpeg_path)

    with ThreadPoolExecutor(max_workers=max_workers) as pool:
        return list(pool.map(fetch_one, urls))


def assemble_sequential_clip(
    utterances: list[dict[str, Any]],
    pcm_list: list[array.array],
    same_speaker_gap_sec: float,
    turn_change_gap_sec: float,
) -> tuple[array.array, list[dict[str, Any]]]:
    """Concatenate normalized utterances with realistic pauses and exact timestamps."""
    output = array.array("h", [0] * int(LEADING_SILENCE_SEC * SAMPLE_RATE))
    references: list[dict[str, Any]] = []
    prev_speaker: str | None = None

    for idx, (utt, pcm) in enumerate(zip(utterances, pcm_list)):
        if idx > 0:
            gap_sec = same_speaker_gap_sec if utt["speaker"] == prev_speaker else turn_change_gap_sec
            output.extend([0] * int(round(gap_sec * SAMPLE_RATE)))
        start_sec = len(output) / float(SAMPLE_RATE)
        output.extend(pcm)
        end_sec = len(output) / float(SAMPLE_RATE)
        references.append(
            {
                "start_sec": round(start_sec, 3),
                "end_sec": round(end_sec, 3),
                "speaker": utt["speaker"],
                "en": utt["en"],
                "zh": utt.get("zh"),
            }
        )
        prev_speaker = utt["speaker"]

    output.extend([0] * int(TRAILING_SILENCE_SEC * SAMPLE_RATE))
    return output, references


def build_edacc_clip(
    client: HFClient,
    ffmpeg_path: str,
    output_dir: Path,
    clip_id: str,
    conv_prefix: str,
    accents: list[str],
    target_duration_sec: float,
    start_row_offset: int | None = None,
) -> dict[str, Any]:
    """Build one continuous conversational Zoom clip from edinburghcstr/edacc."""
    print(f"[edacc] Fetching conversation {conv_prefix} for {clip_id}...", flush=True)
    where = f"\"speaker\"='{conv_prefix}-A' OR \"speaker\"='{conv_prefix}-B'"
    rows = client.fetch_filtered_rows("edinburghcstr/edacc", "default", "validation", where, max_rows=200)
    rows.sort(key=lambda item: item["row_idx"])

    if start_row_offset is not None:
        start_idx = min(start_row_offset, max(0, len(rows) - 1))
    else:
        # Skip initial participant-ID boilerplate up through the first IGNORE marker block.
        start_idx = 0
        for idx, item in enumerate(rows[:12]):
            if "IGNORE_TIME_SEGMENT_IN_SCORING" in item["row"]["text"]:
                start_idx = idx + 1
    candidates = rows[start_idx:]

    selected_meta: list[dict[str, Any]] = []
    selected_urls: list[str] = []
    for item in candidates:
        row = item["row"]
        raw_text = row["text"]
        if "IGNORE_TIME_SEGMENT_IN_SCORING" in raw_text:
            continue
        cleaned = clean_spoken_text(raw_text)
        if not cleaned:
            continue
        audio_entries = row.get("audio") or []
        if not audio_entries or not audio_entries[0].get("src"):
            continue
        selected_meta.append(
            {
                "speaker": row["speaker"],
                "en": cleaned,
                "zh": None,
                "l1": row.get("l1", ""),
                "accent": row.get("accent", ""),
            }
        )
        selected_urls.append(audio_entries[0]["src"])
        # Fetch at most 55 utterances first; trim to target duration after decoding.
        if len(selected_meta) >= 55:
            break

    print(f"[edacc] Downloading {len(selected_urls)} utterances for {clip_id}...", flush=True)
    pcm_all = download_and_decode_parallel(client, selected_urls, ffmpeg_path)

    kept_meta: list[dict[str, Any]] = []
    kept_pcm: list[array.array] = []
    accum_sec = LEADING_SILENCE_SEC + TRAILING_SILENCE_SEC
    prev_spk: str | None = None
    for meta, pcm in zip(selected_meta, pcm_all):
        utt_sec = len(pcm) / float(SAMPLE_RATE)
        gap_sec = 0.0 if not kept_meta else (0.25 if meta["speaker"] == prev_spk else 0.45)
        if kept_meta and accum_sec + gap_sec + utt_sec > target_duration_sec + 4.0:
            break
        kept_meta.append(meta)
        kept_pcm.append(pcm)
        accum_sec += gap_sec + utt_sec
        prev_spk = meta["speaker"]
        if accum_sec >= target_duration_sec:
            break

    mixed, references = assemble_sequential_clip(
        kept_meta, kept_pcm, same_speaker_gap_sec=0.25, turn_change_gap_sec=0.45
    )
    rel_audio = f"wavs/{clip_id}.wav"
    wav_path = output_dir / rel_audio
    write_wav_pcm16(wav_path, mixed)
    stats = validate_wav(wav_path)
    speakers = sorted({r["speaker"] for r in references})
    print(
        f"[edacc] Ready {clip_id}: {stats['duration_sec']:.1f}s, {len(references)} utts, "
        f"speakers={speakers}, rms={stats['rms']}",
        flush=True,
    )
    return {
        "id": clip_id,
        "bucket": "edacc_multi_accent",
        "source_dataset": "edinburghcstr/edacc",
        "source_split": "default/validation",
        "source_subset": conv_prefix,
        "accents": accents,
        "audio_path": rel_audio,
        "duration_sec": stats["duration_sec"],
        "rms": stats["rms"],
        "vocabulary": [],
        "has_speaker_ground_truth": True,
        "has_zh_reference": False,
        "references": references,
    }


def build_acl6060_clip(
    client: HFClient,
    ffmpeg_path: str,
    output_dir: Path,
    clip_id: str,
    paper_id: str,
    speaker_name: str,
    accents: list[str],
    start_offset: int,
    max_segments: int,
    target_duration_sec: float,
    candidate_vocabulary: list[str],
) -> dict[str, Any]:
    """Build one continuous technical conference talk clip from ymoslem/acl-6060."""
    print(f"[acl6060] Fetching {paper_id} ({start_offset}+{max_segments}) for {clip_id}...", flush=True)
    rows = client.fetch_rows("ymoslem/acl-6060", "default", "dev", start_offset, max_segments)
    meta_all: list[dict[str, Any]] = []
    urls_all: list[str] = []
    for item in rows:
        row = item["row"]
        en = WHITESPACE_RE.sub(" ", row["text_en"]).strip()
        zh = WHITESPACE_RE.sub(" ", row["text_zh"]).strip()
        audio_entries = row.get("audio") or []
        if not en or not audio_entries or not audio_entries[0].get("src"):
            continue
        meta_all.append({"speaker": speaker_name, "en": en, "zh": zh})
        urls_all.append(audio_entries[0]["src"])

    print(f"[acl6060] Downloading {len(urls_all)} segments for {clip_id}...", flush=True)
    pcm_all = download_and_decode_parallel(client, urls_all, ffmpeg_path)

    kept_meta: list[dict[str, Any]] = []
    kept_pcm: list[array.array] = []
    accum_sec = LEADING_SILENCE_SEC + TRAILING_SILENCE_SEC
    for meta, pcm in zip(meta_all, pcm_all):
        utt_sec = len(pcm) / float(SAMPLE_RATE)
        gap_sec = 0.0 if not kept_meta else 0.35
        if kept_meta and accum_sec + gap_sec + utt_sec > target_duration_sec + 12.0:
            break
        kept_meta.append(meta)
        kept_pcm.append(pcm)
        accum_sec += gap_sec + utt_sec
        if accum_sec >= target_duration_sec:
            break

    mixed, references = assemble_sequential_clip(
        kept_meta, kept_pcm, same_speaker_gap_sec=0.35, turn_change_gap_sec=0.35
    )
    rel_audio = f"wavs/{clip_id}.wav"
    wav_path = output_dir / rel_audio
    write_wav_pcm16(wav_path, mixed)
    stats = validate_wav(wav_path)

    joined_en = " ".join(r["en"] for r in references).lower()
    active_vocab = [term for term in candidate_vocabulary if term.lower() in joined_en]
    print(
        f"[acl6060] Ready {clip_id}: {stats['duration_sec']:.1f}s, {len(references)} segs, "
        f"vocab={active_vocab}, rms={stats['rms']}",
        flush=True,
    )
    return {
        "id": clip_id,
        "bucket": "acl6060_tech_enzh",
        "source_dataset": "ymoslem/acl-6060",
        "source_split": "default/dev",
        "source_subset": f"{paper_id} (rows {start_offset}..{start_offset + len(references) - 1})",
        "accents": accents,
        "audio_path": rel_audio,
        "duration_sec": stats["duration_sec"],
        "rms": stats["rms"],
        "vocabulary": active_vocab,
        "has_speaker_ground_truth": False,
        "has_zh_reference": True,
        "references": references,
    }


def build_ami_meeting_clip(
    client: HFClient,
    ffmpeg_path: str,
    output_dir: Path,
    clip_id: str,
    meeting_id: str,
    window_start_sec: float,
    window_end_sec: float,
) -> dict[str, Any]:
    """Reconstruct a continuous 4-speaker meeting timeline from edinburghcstr/ami ihm."""
    print(
        f"[ami] Fetching {meeting_id} ({window_start_sec:.0f}s..{window_end_sec:.0f}s) for {clip_id}...",
        flush=True,
    )
    rows = client.fetch_filtered_rows(
        "edinburghcstr/ami", "ihm", "test", f"\"meeting_id\"='{meeting_id}'", max_rows=500
    )
    in_window = [
        item["row"]
        for item in rows
        if item["row"]["begin_time"] >= window_start_sec
        and item["row"]["end_time"] <= window_end_sec
    ]
    in_window.sort(key=lambda r: (r["begin_time"], r["end_time"]))

    selected: list[dict[str, Any]] = []
    urls: list[str] = []
    for row in in_window:
        cleaned = clean_spoken_text(row["text"])
        audio_entries = row.get("audio") or []
        if not cleaned or not audio_entries or not audio_entries[0].get("src"):
            continue
        selected.append(
            {
                "begin_time": float(row["begin_time"]),
                "end_time": float(row["end_time"]),
                "speaker": row["speaker_id"],
                "en": cleaned,
            }
        )
        urls.append(audio_entries[0]["src"])

    print(f"[ami] Downloading {len(urls)} multi-speaker utterances for {clip_id}...", flush=True)
    pcm_list = download_and_decode_parallel(client, urls, ffmpeg_path)

    span_sec = window_end_sec - window_start_sec
    total_samples = int(round((LEADING_SILENCE_SEC + span_sec + TRAILING_SILENCE_SEC) * SAMPLE_RATE))
    mix_buf = [0.0] * total_samples

    references: list[dict[str, Any]] = []
    for utt, pcm in zip(selected, pcm_list):
        rel_start = LEADING_SILENCE_SEC + (utt["begin_time"] - window_start_sec)
        start_idx = max(0, int(round(rel_start * SAMPLE_RATE)))
        end_idx = min(total_samples, start_idx + len(pcm))
        for i in range(end_idx - start_idx):
            mix_buf[start_idx + i] += pcm[i] / 32768.0
        actual_end = (start_idx + len(pcm)) / float(SAMPLE_RATE)
        references.append(
            {
                "start_sec": round(rel_start, 3),
                "end_sec": round(min(total_samples / float(SAMPLE_RATE), actual_end), 3),
                "speaker": utt["speaker"],
                "en": utt["en"],
                "zh": None,
            }
        )

    peak = max((abs(v) for v in mix_buf), default=0.0)
    scale = 0.92 / peak if peak > 0.92 else 1.0
    out_pcm = array.array(
        "h",
        (max(-32767, min(32767, int(round(v * scale * 32767.0)))) for v in mix_buf),
    )

    rel_audio = f"wavs/{clip_id}.wav"
    wav_path = output_dir / rel_audio
    write_wav_pcm16(wav_path, out_pcm)
    stats = validate_wav(wav_path)
    speakers = sorted({r["speaker"] for r in references})
    print(
        f"[ami] Ready {clip_id}: {stats['duration_sec']:.1f}s, {len(references)} utts, "
        f"speakers={speakers}, rms={stats['rms']}",
        flush=True,
    )
    return {
        "id": clip_id,
        "bucket": "multi_speaker_meeting",
        "source_dataset": "edinburghcstr/ami",
        "source_split": "ihm/test",
        "source_subset": f"{meeting_id} ({window_start_sec:.0f}s..{window_end_sec:.0f}s)",
        "accents": ["International", "Indian English", "European"],
        "audio_path": rel_audio,
        "duration_sec": stats["duration_sec"],
        "rms": stats["rms"],
        "vocabulary": [],
        "has_speaker_ground_truth": True,
        "has_zh_reference": False,
        "references": references,
    }


def load_existing_valid_clips(output_dir: Path) -> dict[str, dict[str, Any]]:
    """Load clips from an existing manifest.json whose WAV files still validate."""
    manifest_path = output_dir / "manifest.json"
    if not manifest_path.is_file():
        return {}
    valid: dict[str, dict[str, Any]] = {}
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for clip in manifest.get("clips", []):
            wav_path = output_dir / clip["audio_path"]
            stats = validate_wav(wav_path)
            if abs(stats["duration_sec"] - float(clip["duration_sec"])) <= 0.5:
                valid[clip["id"]] = clip
    except Exception:
        return {}
    return valid


def main() -> int:
    default_dir = os.environ.get("SAMEWAVE_EVAL_DIR") or str(Path.home() / ".samewave-eval")
    parser = argparse.ArgumentParser(description="Prepare SameWave silent offline evaluation benchmark.")
    parser.add_argument("--output-dir", type=Path, default=Path(default_dir))
    parser.add_argument("--force", action="store_true", help="Re-download and regenerate all clips.")
    args = parser.parse_args()

    output_dir = args.output_dir.expanduser().resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    (output_dir / "wavs").mkdir(parents=True, exist_ok=True)
    (output_dir / "results").mkdir(parents=True, exist_ok=True)

    recipes: list[tuple[str, str, Any]] = [
        (
            "edacc_mandarin_zoom",
            "edacc:C16:auto:95",
            lambda c, ff: build_edacc_clip(
                c,
                ff,
                output_dir,
                clip_id="edacc_mandarin_zoom",
                conv_prefix="EDACC-C16",
                accents=["Chinese (Mandarin)"],
                target_duration_sec=95.0,
            ),
        ),
        (
            "edacc_indian_zoom",
            "edacc:C09:auto:95",
            lambda c, ff: build_edacc_clip(
                c,
                ff,
                output_dir,
                clip_id="edacc_indian_zoom",
                conv_prefix="EDACC-C09",
                accents=["Indian English"],
                target_duration_sec=95.0,
            ),
        ),
        (
            "edacc_korean_zoom",
            "edacc:C03:offset24:95",
            lambda c, ff: build_edacc_clip(
                c,
                ff,
                output_dir,
                clip_id="edacc_korean_zoom",
                conv_prefix="EDACC-C03",
                accents=["Korean", "Southern British English"],
                target_duration_sec=95.0,
                start_row_offset=24,
            ),
        ),
        (
            "acl6060_semantic_parsing",
            "acl6060:110:308:48:145",
            lambda c, ff: build_acl6060_clip(
                c,
                ff,
                output_dir,
                clip_id="acl6060_semantic_parsing",
                paper_id="2022.acl-long.110",
                speaker_name="Jiawei_Zhou",
                accents=["Chinese (Mandarin)"],
                start_offset=308,
                max_segments=48,
                target_duration_sec=145.0,
                candidate_vocabulary=[
                    "Obama",
                    "BART",
                    "FLR",
                    "SMCalFlow",
                    "TreeDST",
                    "LM",
                    "BLEU",
                    "F1",
                ],
            ),
        ),
        (
            "acl6060_sparsifying_transformers",
            "acl6060:590:232:23:145",
            lambda c, ff: build_acl6060_clip(
                c,
                ff,
                output_dir,
                clip_id="acl6060_sparsifying_transformers",
                paper_id="2022.acl-long.590",
                speaker_name="Michal_Pietruszka",
                accents=["Polish"],
                start_offset=232,
                max_segments=23,
                target_duration_sec=145.0,
                candidate_vocabulary=[
                    "softmax",
                    "arXiv",
                    "PubMed",
                    "GitHub",
                    "top k",
                    "Pyramidion",
                    "Transformer",
                ],
            ),
        ),
        (
            "ami_is1009a_meeting",
            "ami:IS1009a:440:710",
            lambda c, ff: build_ami_meeting_clip(
                c,
                ff,
                output_dir,
                clip_id="ami_is1009a_meeting",
                meeting_id="IS1009a",
                window_start_sec=440.0,
                window_end_sec=710.0,
            ),
        ),
    ]

    existing = {} if args.force else load_existing_valid_clips(output_dir)
    needed = [
        (cid, recipe_id)
        for cid, recipe_id, _ in recipes
        if cid not in existing or existing[cid].get("recipe_id") != recipe_id
    ]
    if not needed:
        total_dur = sum(float(existing[cid]["duration_sec"]) for cid, _, _ in recipes)
        print(
            f"[ok] Benchmark already prepared and valid at {output_dir} "
            f"({len(recipes)} clips, {total_dur / 60.0:.2f} min). Use --force to rebuild.",
            flush=True,
        )
        return 0

    ffmpeg_path = find_ffmpeg()
    client = HFClient()
    clips: list[dict[str, Any]] = []
    for cid, recipe_id, builder in recipes:
        cached = existing.get(cid)
        if cached and cached.get("recipe_id") == recipe_id:
            print(f"[skip] Keeping valid cached clip {cid} ({cached['duration_sec']:.1f}s)", flush=True)
            clips.append(cached)
            continue
        # Also reuse the 4 unchanged clips from initial build before recipe_id was recorded.
        if (
            cached
            and "recipe_id" not in cached
            and cid in ("edacc_mandarin_zoom", "edacc_indian_zoom", "acl6060_semantic_parsing", "ami_is1009a_meeting")
        ):
            cached["recipe_id"] = recipe_id
            print(f"[skip] Reusing valid clip {cid} ({cached['duration_sec']:.1f}s)", flush=True)
            clips.append(cached)
            continue
        built = builder(client, ffmpeg_path)
        built["recipe_id"] = recipe_id
        clips.append(built)

    total_sec = round(sum(float(c["duration_sec"]) for c in clips), 3)
    manifest = {
        "version": 1,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "sample_rate": SAMPLE_RATE,
        "channels": CHANNELS,
        "bits_per_sample": SAMPLE_WIDTH * 8,
        "total_duration_sec": total_sec,
        "clips": clips,
    }
    manifest_path = output_dir / "manifest.json"
    tmp_manifest = manifest_path.with_suffix(".json.tmp")
    tmp_manifest.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    tmp_manifest.replace(manifest_path)

    print(
        f"\n[done] Wrote {manifest_path} ({len(clips)} clips, {total_sec:.1f}s = {total_sec / 60.0:.2f} min).",
        flush=True,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
