#!/usr/bin/env python3
"""Score SameWave offline accuracy benchmark results (single run or A/B diff).

Dependency-free Python 3 scorecard covering four metric groups per bucket and overall:
  1. ASR Accuracy: Strict WER, Clean WER, CER, and Domain Term / Vocabulary Recall (KWR)
  2. Segmentation & Diarization: line count, avg words/line, fragment rate, mid-sentence
     cut rate, paragraph count, detected speaker count, and optimal 1:1 speaker accuracy
  3. Translation Quality (EN -> ZH): glossary retention rate, suspicious hallucination /
     context-repeat rate, failed/empty rate, reference Chinese chrF2, and concrete errors
  4. Performance & Resource Guardrails: ASR RTF, Opus-MT / Qwen / TitaNet p50/p90 ms,
     and Peak RSS MB

Usage:
  python3 scripts/score_eval.py manifest.json baseline-v0.json [--markdown-out report.md]
  python3 scripts/score_eval.py manifest.json baseline.json candidate.json [--markdown-out diff.md]
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
from itertools import permutations
import json
import math
from pathlib import Path
import re
import sys
from typing import Any
import unicodedata

CONTRACTIONS: dict[str, str] = {
    "i'm": "i am",
    "you're": "you are",
    "we're": "we are",
    "they're": "they are",
    "he's": "he is",
    "she's": "she is",
    "it's": "it is",
    "that's": "that is",
    "there's": "there is",
    "what's": "what is",
    "where's": "where is",
    "who's": "who is",
    "here's": "here is",
    "let's": "let us",
    "i've": "i have",
    "you've": "you have",
    "we've": "we have",
    "they've": "they have",
    "i'll": "i will",
    "you'll": "you will",
    "we'll": "we will",
    "they'll": "they will",
    "he'll": "he will",
    "she'll": "she will",
    "it'll": "it will",
    "i'd": "i would",
    "you'd": "you would",
    "we'd": "we would",
    "they'd": "they would",
    "he'd": "he would",
    "she'd": "she would",
    "don't": "do not",
    "doesn't": "does not",
    "didn't": "did not",
    "can't": "cannot",
    "won't": "will not",
    "wouldn't": "would not",
    "couldn't": "could not",
    "shouldn't": "should not",
    "isn't": "is not",
    "aren't": "are not",
    "wasn't": "was not",
    "weren't": "were not",
    "haven't": "have not",
    "hasn't": "has not",
    "hadn't": "had not",
    "ain't": "is not",
    "gonna": "going to",
    "wanna": "want to",
    "gotta": "got to",
    "kinda": "kind of",
    "sorta": "sort of",
    "cuz": "because",
    "'cause": "because",
    "cause": "because",
    "ok": "okay",
}

FILLER_TOKENS = {
    "um",
    "uh",
    "mm",
    "hmm",
    "hm",
    "mhm",
    "ah",
    "er",
    "erm",
    "uh-huh",
    "mm-hmm",
}

FILLER_BIGRAMS = {
    ("uh", "huh"),
    ("mm", "hmm"),
    ("um", "hum"),
}

CJK_RE = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
WHITESPACE_RE = re.compile(r"\s+")


def normalize_strict_words(text: str) -> list[str]:
    """Lowercase, normalize dashes/apostrophes, strip punctuation into word tokens."""
    t = text.lower().replace("\u2019", "'").replace("\u2018", "'")
    t = t.replace("-", " ").replace("\u2014", " ").replace("\u2013", " ")
    t = re.sub(r"[^a-z0-9'\s]", " ", t)
    tokens = []
    for raw in t.split():
        tok = raw.strip("'")
        if tok:
            tokens.append(tok)
    return tokens


def normalize_clean_words(text: str) -> list[str]:
    """Normalize contractions and strip hesitation fillers for content-word WER."""
    t = text.lower().replace("\u2019", "'").replace("\u2018", "'")
    t = re.sub(r"\b(?:uh|mm)[-\s]+(?:huh|hmm)\b", " ", t)
    t = t.replace("-", " ").replace("\u2014", " ").replace("\u2013", " ")
    t = re.sub(r"[^a-z0-9'\s]", " ", t)
    expanded: list[str] = []
    for raw in t.split():
        tok = raw.strip("'")
        if not tok:
            continue
        if tok in CONTRACTIONS:
            expanded.extend(CONTRACTIONS[tok].split())
        else:
            expanded.append(tok.replace("'", ""))
    # Strip hesitation fillers (unigrams and known bigrams).
    cleaned: list[str] = []
    i = 0
    while i < len(expanded):
        if i + 1 < len(expanded) and (expanded[i], expanded[i + 1]) in FILLER_BIGRAMS:
            i += 2
            continue
        if expanded[i] in FILLER_TOKENS:
            i += 1
            continue
        cleaned.append(expanded[i])
        i += 1
    return cleaned


def normalize_cer_chars(text: str) -> list[str]:
    words = normalize_strict_words(text)
    return list(" ".join(words))


def edit_distance(ref: list[str], hyp: list[str]) -> int:
    """Space-efficient O(min(N, M)) Levenshtein distance."""
    n, m = len(ref), len(hyp)
    if n == 0:
        return m
    if m == 0:
        return n
    if m > n:
        ref, hyp = hyp, ref
        n, m = m, n
    prev = list(range(m + 1))
    curr = [0] * (m + 1)
    for i in range(1, n + 1):
        curr[0] = i
        r_item = ref[i - 1]
        for j in range(1, m + 1):
            cost = 0 if r_item == hyp[j - 1] else 1
            del_cost = prev[j] + 1
            ins_cost = curr[j - 1] + 1
            sub_cost = prev[j - 1] + cost
            best = del_cost if del_cost < ins_cost else ins_cost
            if sub_cost < best:
                best = sub_cost
            curr[j] = best
        prev, curr = curr, prev
    return prev[m]


def compute_chrf2_corpus(
    pairs: list[tuple[str, str]], max_order: int = 6, beta: float = 2.0
) -> float:
    """Standard corpus chrF2 (Popovic 2015) accumulating per-clip n-gram hits/totals cleanly."""
    overlaps = [0] * max_order
    hyp_totals = [0] * max_order
    ref_totals = [0] * max_order
    for reference, hypothesis in pairs:
        ref_s = WHITESPACE_RE.sub("", reference)
        hyp_s = WHITESPACE_RE.sub("", hypothesis)
        for n in range(1, max_order + 1):
            ref_ok = len(ref_s) >= n
            hyp_ok = len(hyp_s) >= n
            if ref_ok:
                ref_ng = Counter(ref_s[i : i + n] for i in range(len(ref_s) - n + 1))
                ref_totals[n - 1] += sum(ref_ng.values())
            if hyp_ok:
                hyp_ng = Counter(hyp_s[i : i + n] for i in range(len(hyp_s) - n + 1))
                hyp_totals[n - 1] += sum(hyp_ng.values())
            if ref_ok and hyp_ok:
                overlaps[n - 1] += sum(min(cnt, ref_ng[g]) for g, cnt in hyp_ng.items())

    total_p = 0.0
    total_r = 0.0
    valid_orders = 0
    for idx in range(max_order):
        if ref_totals[idx] == 0 and hyp_totals[idx] == 0:
            continue
        total_p += (overlaps[idx] / hyp_totals[idx]) if hyp_totals[idx] > 0 else 0.0
        total_r += (overlaps[idx] / ref_totals[idx]) if ref_totals[idx] > 0 else 0.0
        valid_orders += 1
    if valid_orders == 0:
        return 0.0
    avg_p = total_p / valid_orders
    avg_r = total_r / valid_orders
    if avg_p + avg_r == 0.0:
        return 0.0
    beta_sq = beta * beta
    return 100.0 * (1.0 + beta_sq) * avg_p * avg_r / (beta_sq * avg_p + avg_r)


def compute_chrf2(reference: str, hypothesis: str, max_order: int = 6, beta: float = 2.0) -> float:
    """Standard segment chrF2 (Popovic 2015) over whitespace-stripped characters."""
    return compute_chrf2_corpus([(reference, hypothesis)], max_order=max_order, beta=beta)


def normalize_echo_text(text: str) -> str:
    """Trim leading/trailing Unicode punctuation & whitespace while preserving math symbols (e.g. 'C++')."""
    s = text.strip()
    start = 0
    end = len(s)
    while start < end and (s[start].isspace() or unicodedata.category(s[start])[0] in ("P", "Z")):
        start += 1
    while end > start and (s[end - 1].isspace() or unicodedata.category(s[end - 1])[0] in ("P", "Z")):
        end -= 1
    return s[start:end].lower()


def parse_vocabulary_entry(raw: str) -> tuple[str, str]:
    """Parse optional `Term -> target` / `Term → target` vocabulary mapping into `(term, target)`."""
    for sep in ("->", "→"):
        if sep in raw:
            left, right = raw.split(sep, 1)
            term = left.strip()
            target = right.strip()
            if not term:
                return "", ""
            return term, (target if target else term)
    term = raw.strip()
    return term, term


def count_term_occurrences(text: str, term: str, case_sensitive: bool = False) -> int:
    """Count word-boundary-aware occurrences of a vocabulary term in text."""
    if not text or not term:
        return 0
    flags = 0 if case_sensitive else re.IGNORECASE
    escaped = re.escape(term)
    # Apply ASCII word boundaries only when the term starts/ends with an ASCII alphanumeric char,
    # so CJK targets adjacent to ASCII (e.g. "存储层API") match cleanly.
    prefix = r"(?<![A-Za-z0-9])" if (term[0].isascii() and term[0].isalnum()) else ""
    suffix = r"(?![A-Za-z0-9])" if (term[-1].isascii() and term[-1].isalnum()) else ""
    return len(re.findall(prefix + escaped + suffix, text, flags=flags))


def percentile(values: list[float], p: float) -> float | None:
    if not values:
        return None
    s = sorted(values)
    idx = (len(s) - 1) * (p / 100.0)
    lo = int(math.floor(idx))
    hi = int(math.ceil(idx))
    if lo == hi:
        return s[lo]
    return s[lo] + (s[hi] - s[lo]) * (idx - lo)


def optimal_speaker_mapping_accuracy(
    references: list[dict[str, Any]], sections: list[dict[str, Any]]
) -> dict[str, Any]:
    """Compute time-overlap optimal 1:1 speaker mapping accuracy and speaker counts."""
    gt_speakers = sorted({r["speaker"] for r in references if r.get("speaker")})
    pred_confirmed = sorted(
        {
            s["speaker"]
            for s in sections
            if s.get("speaker") and s["speaker"] not in ("remote", "me")
        }
    )

    overlap_matrix: dict[str, dict[str, float]] = defaultdict(lambda: defaultdict(float))
    total_overlap = 0.0
    labeled_overlap = 0.0
    unassigned_overlap = 0.0

    for ref in references:
        r0, r1 = float(ref["start_sec"]), float(ref["end_sec"])
        gt_spk = ref.get("speaker")
        if not gt_spk or r1 <= r0:
            continue
        for sec in sections:
            s0 = sec.get("start_sec")
            s1 = sec.get("end_sec")
            if s0 is None or s1 is None:
                continue
            ov = min(r1, float(s1)) - max(r0, float(s0))
            if ov <= 0.0:
                continue
            total_overlap += ov
            pred_spk = sec.get("speaker") or "remote"
            if pred_spk in ("remote", "me"):
                unassigned_overlap += ov
            else:
                labeled_overlap += ov
                overlap_matrix[gt_spk][pred_spk] += ov

    # Solve optimal 1:1 assignment between gt_speakers and pred_confirmed.
    matched_overlap = 0.0
    best_map: dict[str, str] = {}
    if gt_speakers and pred_confirmed:
        if len(gt_speakers) <= 7 and len(pred_confirmed) <= 7:
            if len(gt_speakers) <= len(pred_confirmed):
                for perm in permutations(pred_confirmed, len(gt_speakers)):
                    score = sum(overlap_matrix[g][p] for g, p in zip(gt_speakers, perm))
                    if score > matched_overlap:
                        matched_overlap = score
                        best_map = dict(zip(gt_speakers, perm))
            else:
                for perm in permutations(gt_speakers, len(pred_confirmed)):
                    score = sum(overlap_matrix[g][p] for g, p in zip(perm, pred_confirmed))
                    if score > matched_overlap:
                        matched_overlap = score
                        best_map = dict(zip(perm, pred_confirmed))
        else:
            # Greedy fallback for >7 speakers.
            pairs = [
                (overlap_matrix[g][p], g, p)
                for g in gt_speakers
                for p in pred_confirmed
            ]
            pairs.sort(reverse=True)
            used_g: set[str] = set()
            used_p: set[str] = set()
            for score, g, p in pairs:
                if g not in used_g and p not in used_p and score > 0:
                    used_g.add(g)
                    used_p.add(p)
                    matched_overlap += score
                    best_map[g] = p

    return {
        "gt_speakers": len(gt_speakers),
        "pred_speakers": len(pred_confirmed),
        "total_overlap_sec": total_overlap,
        "labeled_overlap_sec": labeled_overlap,
        "unassigned_overlap_sec": unassigned_overlap,
        "matched_overlap_sec": matched_overlap,
        "acc_all": (matched_overlap / total_overlap) if total_overlap > 0 else None,
        "acc_labeled": (matched_overlap / labeled_overlap) if labeled_overlap > 0 else None,
        "unassigned_rate": (unassigned_overlap / total_overlap) if total_overlap > 0 else None,
        "mapping": best_map,
    }


def detect_suspicious_context_repeat(
    sections: list[dict[str, Any]],
) -> tuple[int, int, list[dict[str, Any]]]:
    """Detect short EN (<=3 words) producing >=12 ZH chars repeating recent lines."""
    suspicious = 0
    short_long = 0
    flagged: list[dict[str, Any]] = []
    for idx, sec in enumerate(sections):
        src = (sec.get("source_text") or "").strip()
        tgt = (sec.get("target_text") or "").strip()
        words = normalize_strict_words(src)
        zh_chars = "".join(CJK_RE.findall(tgt))
        if len(words) <= 3 and len(zh_chars) >= 12:
            short_long += 1
            prev_zh = [
                "".join(CJK_RE.findall(sections[j].get("target_text") or ""))
                for j in range(max(0, idx - 3), idx)
            ]
            repeats = False
            if len(zh_chars) >= 6:
                for start in range(len(zh_chars) - 5):
                    chunk = zh_chars[start : start + 6]
                    if any(chunk in pz for pz in prev_zh):
                        repeats = True
                        break
            if repeats:
                suspicious += 1
                flagged.append(
                    {
                        "id": sec.get("id"),
                        "source_text": src,
                        "target_text": tgt,
                    }
                )
    return suspicious, short_long, flagged


def align_words_backtrace(ref: list[str], hyp: list[str]) -> list[tuple[int | None, int | None]]:
    """Exact global Levenshtein alignment returning (ref_idx, hyp_idx) pairs."""
    n, m = len(ref), len(hyp)
    # 0 = diag (match/sub), 1 = up (del from ref), 2 = left (ins from hyp)
    back = [bytearray(m + 1) for _ in range(n + 1)]
    prev = list(range(m + 1))
    for j in range(1, m + 1):
        back[0][j] = 2
    for i in range(1, n + 1):
        curr = [i] + [0] * m
        back[i][0] = 1
        r_item = ref[i - 1]
        b_row = back[i]
        for j in range(1, m + 1):
            sub_cost = prev[j - 1] + (0 if r_item == hyp[j - 1] else 1)
            del_cost = prev[j] + 1
            ins_cost = curr[j - 1] + 1
            if sub_cost <= del_cost and sub_cost <= ins_cost:
                curr[j] = sub_cost
                b_row[j] = 0
            elif del_cost <= ins_cost:
                curr[j] = del_cost
                b_row[j] = 1
            else:
                curr[j] = ins_cost
                b_row[j] = 2
        prev = curr

    ops: list[tuple[int | None, int | None]] = []
    i, j = n, m
    while i > 0 or j > 0:
        move = back[i][j]
        if i > 0 and j > 0 and move == 0:
            ops.append((i - 1, j - 1))
            i -= 1
            j -= 1
        elif i > 0 and (j == 0 or move == 1):
            ops.append((i - 1, None))
            i -= 1
        else:
            ops.append((None, j - 1))
            j -= 1
    ops.reverse()
    return ops


def extract_error_samples(
    clip_ref: dict[str, Any], clip_res: dict[str, Any]
) -> list[dict[str, Any]]:
    """Align reference utterances to predicted sections via global word-level DP backtrace."""
    refs = clip_ref.get("references", [])
    sections = clip_res.get("sections", [])

    # Build flat clean word lists with back-pointers to source utterance / section indices.
    ref_words: list[str] = []
    ref_word_owner: list[int] = []
    ref_spans: list[tuple[int, int]] = []
    for r_idx, ref in enumerate(refs):
        words = normalize_clean_words(ref.get("en") or "")
        start = len(ref_words)
        ref_words.extend(words)
        ref_word_owner.extend([r_idx] * len(words))
        ref_spans.append((start, len(ref_words)))

    hyp_words: list[str] = []
    hyp_word_sec: list[int] = []
    for s_idx, sec in enumerate(sections):
        words = normalize_clean_words(sec.get("source_text") or "")
        hyp_words.extend(words)
        hyp_word_sec.extend([s_idx] * len(words))

    if not ref_words:
        return []

    ops = align_words_backtrace(ref_words, hyp_words)

    # Group aligned operations by reference utterance index.
    utt_edits: list[int] = [0] * len(refs)
    utt_hyp_indices: list[list[int]] = [[] for _ in range(len(refs))]
    utt_diffs: list[list[str]] = [[] for _ in range(len(refs))]
    last_owner = 0
    for r_pos, h_pos in ops:
        if r_pos is not None:
            owner = ref_word_owner[r_pos]
            last_owner = owner
            if h_pos is None:
                utt_edits[owner] += 1
                utt_diffs[owner].append(f"-{ref_words[r_pos]}")
            else:
                utt_hyp_indices[owner].append(h_pos)
                if ref_words[r_pos] != hyp_words[h_pos]:
                    utt_edits[owner] += 1
                    utt_diffs[owner].append(f"{ref_words[r_pos]}->{hyp_words[h_pos]}")
        elif h_pos is not None:
            owner = last_owner
            utt_edits[owner] += 1
            utt_hyp_indices[owner].append(h_pos)
            utt_diffs[owner].append(f"+{hyp_words[h_pos]}")

    samples: list[dict[str, Any]] = []
    for r_idx, ref in enumerate(refs):
        span_start, span_end = ref_spans[r_idx]
        n_ref = span_end - span_start
        if n_ref < 5:
            continue
        ref_en = (ref.get("en") or "").strip()
        h_indices = utt_hyp_indices[r_idx]
        if h_indices:
            hyp_en = " ".join(hyp_words[h] for h in h_indices)
            sec_ids = sorted({hyp_word_sec[h] for h in h_indices})
            hyp_en_raw = " ".join(
                (sections[si].get("source_text") or "").strip() for si in sec_ids
            ).strip()
            hyp_zh = "".join(
                (sections[si].get("target_text") or "").strip() for si in sec_ids
            ).strip()
        else:
            hyp_en = ""
            hyp_en_raw = ""
            hyp_zh = ""

        wer = utt_edits[r_idx] / n_ref
        ref_zh = (ref.get("zh") or "").strip() or None
        chrf = compute_chrf2(ref_zh, hyp_zh) if ref_zh and hyp_zh else (0.0 if ref_zh else None)
        samples.append(
            {
                "clip_id": clip_ref["id"],
                "bucket": clip_ref["bucket"],
                "accents": clip_ref.get("accents", []),
                "speaker": ref.get("speaker", ""),
                "start_sec": float(ref["start_sec"]),
                "end_sec": float(ref["end_sec"]),
                "ref_en": ref_en,
                "hyp_en": hyp_en,
                "hyp_en_raw": hyp_en_raw,
                "ref_zh": ref_zh,
                "hyp_zh": hyp_zh,
                "clean_wer": wer,
                "ref_words": n_ref,
                "diffs": utt_diffs[r_idx][:10],
                "chrf2": chrf,
            }
        )
    return samples


def score_clip(clip_ref: dict[str, Any], clip_res: dict[str, Any]) -> dict[str, Any]:
    """Compute all 4 metric groups for a single clip."""
    refs = clip_ref.get("references", [])
    sections = clip_res.get("sections", [])
    paragraphs = clip_res.get("paragraphs", {})

    ref_en_full = " ".join(r["en"] for r in refs if r.get("en"))
    hyp_en_full = " ".join(s["source_text"] for s in sections if s.get("source_text"))
    hyp_zh_full = "".join(s["target_text"] for s in sections if s.get("target_text"))

    ref_strict = normalize_strict_words(ref_en_full)
    hyp_strict = normalize_strict_words(hyp_en_full)
    strict_edits = edit_distance(ref_strict, hyp_strict)

    ref_clean = normalize_clean_words(ref_en_full)
    hyp_clean = normalize_clean_words(hyp_en_full)
    clean_edits = edit_distance(ref_clean, hyp_clean)

    ref_chars = normalize_cer_chars(ref_en_full)
    hyp_chars = normalize_cer_chars(hyp_en_full)
    cer_edits = edit_distance(ref_chars, hyp_chars)

    # Vocabulary KWR & Glossary Retention
    vocab = clip_ref.get("vocabulary") or []
    kwr_ref_total = 0
    kwr_hyp_hits = 0
    glossary_en_recognized = 0
    glossary_zh_retained = 0
    vocab_details: list[dict[str, Any]] = []
    for raw_entry in vocab:
        term, target = parse_vocabulary_entry(raw_entry)
        if not term:
            continue
        r_cnt = count_term_occurrences(ref_en_full, term, case_sensitive=False)
        h_en_cnt = count_term_occurrences(hyp_en_full, term, case_sensitive=False)
        h_zh_cnt = count_term_occurrences(hyp_zh_full, target, case_sensitive=False)
        matched_en = min(r_cnt, h_en_cnt)
        retained_zh = min(h_en_cnt, h_zh_cnt)
        kwr_ref_total += r_cnt
        kwr_hyp_hits += matched_en
        glossary_en_recognized += h_en_cnt
        glossary_zh_retained += retained_zh
        vocab_details.append(
            {
                "term": term,
                "target": target,
                "ref_en": r_cnt,
                "hyp_en": h_en_cnt,
                "hyp_zh": h_zh_cnt,
            }
        )

    # Segmentation
    sec_count = len(sections)
    sec_word_counts = [len(normalize_strict_words(s.get("source_text") or "")) for s in sections]
    total_hyp_words = sum(sec_word_counts)
    fragment_count = sum(1 for wc in sec_word_counts if wc <= 3)

    adj_pairs = 0
    mid_sentence_cuts = 0
    for i in range(1, sec_count):
        prev_s, curr_s = sections[i - 1], sections[i]
        adj_pairs += 1
        same_speaker = prev_s.get("speaker") == curr_s.get("speaker")
        prev_src = (prev_s.get("source_text") or "").rstrip()
        ends_sentence = bool(prev_src) and prev_src[-1] in ".?!"
        p_end = prev_s.get("end_sec")
        c_start = curr_s.get("start_sec")
        gap = (float(c_start) - float(p_end)) if (p_end is not None and c_start is not None) else 999.0
        if same_speaker and not ends_sentence and gap < 1.2:
            mid_sentence_cuts += 1

    # Diarization
    diar = (
        optimal_speaker_mapping_accuracy(refs, sections)
        if clip_ref.get("has_speaker_ground_truth")
        else None
    )

    # Translation quality
    suspicious_cnt, short_long_cnt, flagged_repeats = detect_suspicious_context_repeat(sections)
    non_empty_en_sections = [s for s in sections if (s.get("source_text") or "").strip()]
    failed_or_empty_zh = sum(
        1
        for s in non_empty_en_sections
        if s.get("translation_state") == "failed" or not (s.get("target_text") or "").strip()
    )
    applied_vocab = clip_res.get("vocabulary_applied")
    echo_vocab = vocab if applied_vocab is None else applied_vocab
    verbatim_vocab_pairs = {
        (normalize_echo_text(t), normalize_echo_text(tgt))
        for raw_entry in echo_vocab
        for t, tgt in [parse_vocabulary_entry(raw_entry)]
        if t and tgt
    }
    untranslated_echo_zh = sum(
        1
        for s in non_empty_en_sections
        if len(normalize_strict_words(s.get("source_text") or "")) >= 4
        and (s.get("target_text") or "").strip()
        and not CJK_RE.search(s.get("target_text") or "")
        and (
            normalize_echo_text(s.get("source_text") or ""),
            normalize_echo_text(s.get("target_text") or ""),
        )
        not in verbatim_vocab_pairs
    )

    ref_zh_full = "".join((r.get("zh") or "").strip() for r in refs) if clip_ref.get("has_zh_reference") else None
    chrf2 = compute_chrf2(ref_zh_full, hyp_zh_full) if ref_zh_full else None

    lat = clip_res.get("latencies", {})
    return {
        "id": clip_ref["id"],
        "bucket": clip_ref["bucket"],
        "accents": clip_ref.get("accents", []),
        "audio_duration_sec": float(clip_res.get("audio_duration_sec", clip_ref["duration_sec"])),
        "asr_compute_sec": float(clip_res.get("asr_compute_sec", 0.0)),
        "total_wall_sec": float(clip_res.get("total_wall_sec", 0.0)),
        "peak_rss_mb": float(clip_res.get("peak_rss_mb", 0.0)),
        "translations_drained": bool(clip_res.get("translations_drained", True)),
        "strict_edits": strict_edits,
        "strict_ref_words": len(ref_strict),
        "strict_wer": (100.0 * strict_edits / len(ref_strict)) if ref_strict else 0.0,
        "clean_edits": clean_edits,
        "clean_ref_words": len(ref_clean),
        "clean_wer": (100.0 * clean_edits / len(ref_clean)) if ref_clean else 0.0,
        "cer_edits": cer_edits,
        "cer_ref_chars": len(ref_chars),
        "cer": (100.0 * cer_edits / len(ref_chars)) if ref_chars else 0.0,
        "kwr_ref_total": kwr_ref_total,
        "kwr_hyp_hits": kwr_hyp_hits,
        "kwr": (100.0 * kwr_hyp_hits / kwr_ref_total) if kwr_ref_total > 0 else None,
        "glossary_en_recognized": glossary_en_recognized,
        "glossary_zh_retained": glossary_zh_retained,
        "glossary_retention": (
            (100.0 * glossary_zh_retained / glossary_en_recognized)
            if glossary_en_recognized > 0
            else None
        ),
        "vocab_details": vocab_details,
        "ref_utterances": len(refs),
        "pred_sections": sec_count,
        "total_hyp_words": total_hyp_words,
        "avg_words_per_line": (total_hyp_words / sec_count) if sec_count > 0 else 0.0,
        "fragment_count": fragment_count,
        "fragment_rate": (100.0 * fragment_count / sec_count) if sec_count > 0 else 0.0,
        "adj_pairs": adj_pairs,
        "mid_sentence_cuts": mid_sentence_cuts,
        "mid_sentence_cut_rate": (100.0 * mid_sentence_cuts / adj_pairs) if adj_pairs > 0 else 0.0,
        "paragraph_count": int(paragraphs.get("count", 0)),
        "diarization": diar,
        "suspicious_repeat_count": suspicious_cnt,
        "short_long_count": short_long_cnt,
        "suspicious_repeat_rate": (100.0 * suspicious_cnt / sec_count) if sec_count > 0 else 0.0,
        "flagged_repeats": flagged_repeats,
        "non_empty_en_sections": len(non_empty_en_sections),
        "failed_or_empty_zh": failed_or_empty_zh,
        "failed_zh_rate": (
            (100.0 * failed_or_empty_zh / len(non_empty_en_sections))
            if non_empty_en_sections
            else 0.0
        ),
        "untranslated_echo_zh": untranslated_echo_zh,
        "untranslated_echo_rate": (
            (100.0 * untranslated_echo_zh / len(non_empty_en_sections))
            if non_empty_en_sections
            else 0.0
        ),
        "ref_zh_full": ref_zh_full,
        "hyp_zh_full": hyp_zh_full,
        "chrf2": chrf2,
        "opus_ms": [float(x) for x in lat.get("opus_ms", [])],
        "qwen_ms": [float(x) for x in lat.get("qwen_ms", [])],
        "qwen_final_ms": [float(x) for x in lat.get("qwen_final_ms", [])],
        "titanet_ms": [float(x) for x in lat.get("titanet_ms", [])],
        "error_samples": extract_error_samples(clip_ref, clip_res),
    }


def aggregate_clips(scored: list[dict[str, Any]]) -> dict[str, Any]:
    """Micro-aggregate metrics across a list of scored clips (one bucket or overall)."""
    strict_edits = sum(c["strict_edits"] for c in scored)
    strict_ref = sum(c["strict_ref_words"] for c in scored)
    clean_edits = sum(c["clean_edits"] for c in scored)
    clean_ref = sum(c["clean_ref_words"] for c in scored)
    cer_edits = sum(c["cer_edits"] for c in scored)
    cer_ref = sum(c["cer_ref_chars"] for c in scored)

    kwr_ref = sum(c["kwr_ref_total"] for c in scored)
    kwr_hits = sum(c["kwr_hyp_hits"] for c in scored)
    glos_en = sum(c["glossary_en_recognized"] for c in scored)
    glos_zh = sum(c["glossary_zh_retained"] for c in scored)

    ref_utts = sum(c["ref_utterances"] for c in scored)
    pred_secs = sum(c["pred_sections"] for c in scored)
    hyp_words = sum(c["total_hyp_words"] for c in scored)
    frags = sum(c["fragment_count"] for c in scored)
    adj_pairs = sum(c["adj_pairs"] for c in scored)
    mid_cuts = sum(c["mid_sentence_cuts"] for c in scored)
    para_cnt = sum(c["paragraph_count"] for c in scored)

    diar_clips = [c["diarization"] for c in scored if c["diarization"] is not None]
    if diar_clips:
        d_total = sum(d["total_overlap_sec"] for d in diar_clips)
        d_labeled = sum(d["labeled_overlap_sec"] for d in diar_clips)
        d_matched = sum(d["matched_overlap_sec"] for d in diar_clips)
        d_unassigned = sum(d["unassigned_overlap_sec"] for d in diar_clips)
        diar_acc_all = (100.0 * d_matched / d_total) if d_total > 0 else None
        diar_acc_labeled = (100.0 * d_matched / d_labeled) if d_labeled > 0 else None
        diar_unassigned = (100.0 * d_unassigned / d_total) if d_total > 0 else None
        diar_gt_spks = sum(d["gt_speakers"] for d in diar_clips)
        diar_pred_spks = sum(d["pred_speakers"] for d in diar_clips)
    else:
        diar_acc_all = diar_acc_labeled = diar_unassigned = None
        diar_gt_spks = diar_pred_spks = None

    susp = sum(c["suspicious_repeat_count"] for c in scored)
    non_empty_en = sum(c["non_empty_en_sections"] for c in scored)
    failed_zh = sum(c["failed_or_empty_zh"] for c in scored)
    untranslated_echo = sum(c["untranslated_echo_zh"] for c in scored)

    zh_clips = [c for c in scored if c["ref_zh_full"]]
    chrf2_agg = (
        compute_chrf2_corpus([(c["ref_zh_full"], c["hyp_zh_full"]) for c in zh_clips])
        if zh_clips
        else None
    )

    audio_sec = sum(c["audio_duration_sec"] for c in scored)
    asr_sec = sum(c["asr_compute_sec"] for c in scored)
    opus_all = [x for c in scored for x in c["opus_ms"]]
    qwen_all = [x for c in scored for x in c["qwen_ms"]]
    titanet_all = [x for c in scored for x in c["titanet_ms"]]
    peak_rss = max((c["peak_rss_mb"] for c in scored), default=0.0)

    return {
        "audio_duration_sec": audio_sec,
        "strict_wer": (100.0 * strict_edits / strict_ref) if strict_ref else 0.0,
        "clean_wer": (100.0 * clean_edits / clean_ref) if clean_ref else 0.0,
        "cer": (100.0 * cer_edits / cer_ref) if cer_ref else 0.0,
        "kwr": (100.0 * kwr_hits / kwr_ref) if kwr_ref > 0 else None,
        "kwr_hits": kwr_hits,
        "kwr_ref": kwr_ref,
        "glossary_retention": (100.0 * glos_zh / glos_en) if glos_en > 0 else None,
        "glossary_zh_retained": glos_zh,
        "glossary_en_recognized": glos_en,
        "ref_utterances": ref_utts,
        "pred_sections": pred_secs,
        "avg_words_per_line": (hyp_words / pred_secs) if pred_secs > 0 else 0.0,
        "fragment_rate": (100.0 * frags / pred_secs) if pred_secs > 0 else 0.0,
        "mid_sentence_cut_rate": (100.0 * mid_cuts / adj_pairs) if adj_pairs > 0 else 0.0,
        "paragraph_count": para_cnt,
        "diar_gt_spks": diar_gt_spks,
        "diar_pred_spks": diar_pred_spks,
        "diar_acc_all": diar_acc_all,
        "diar_acc_labeled": diar_acc_labeled,
        "diar_unassigned": diar_unassigned,
        "suspicious_repeat_rate": (100.0 * susp / pred_secs) if pred_secs > 0 else 0.0,
        "suspicious_repeat_count": susp,
        "failed_zh_rate": (100.0 * failed_zh / non_empty_en) if non_empty_en > 0 else 0.0,
        "failed_zh_count": failed_zh,
        "untranslated_echo_rate": (100.0 * untranslated_echo / non_empty_en) if non_empty_en > 0 else 0.0,
        "untranslated_echo_count": untranslated_echo,
        "chrf2": chrf2_agg,
        "asr_rtf": (asr_sec / audio_sec) if audio_sec > 0 else 0.0,
        "opus_p50": percentile(opus_all, 50),
        "opus_p90": percentile(opus_all, 90),
        "qwen_p50": percentile(qwen_all, 50),
        "qwen_p90": percentile(qwen_all, 90),
        "titanet_p50": percentile(titanet_all, 50),
        "titanet_p90": percentile(titanet_all, 90),
        "peak_rss_mb": peak_rss,
    }


def evaluate_run(
    manifest: dict[str, Any], result: dict[str, Any], allowed_clip_ids: set[str] | None = None
) -> dict[str, Any]:
    ref_by_id = {c["id"]: c for c in manifest.get("clips", [])}
    scored_clips: list[dict[str, Any]] = []
    for clip_res in result.get("clips", []):
        cid = clip_res["id"]
        if cid not in ref_by_id:
            continue
        if allowed_clip_ids is not None and cid not in allowed_clip_ids:
            continue
        scored_clips.append(score_clip(ref_by_id[cid], clip_res))

    buckets: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for sc in scored_clips:
        buckets[sc["bucket"]].append(sc)

    bucket_order = [
        b
        for b in ("edacc_multi_accent", "acl6060_tech_enzh", "multi_speaker_meeting")
        if b in buckets
    ] + [b for b in sorted(buckets) if b not in ("edacc_multi_accent", "acl6060_tech_enzh", "multi_speaker_meeting")]

    return {
        "run_label": result.get("run_label", "unnamed"),
        "timestamp": result.get("timestamp", ""),
        "config": result.get("config", {}),
        "clips": scored_clips,
        "bucket_order": bucket_order,
        "by_bucket": {b: aggregate_clips(buckets[b]) for b in bucket_order},
        "overall": aggregate_clips(scored_clips),
    }


def fmt(val: float | None, suffix: str = "", digits: int = 1) -> str:
    if val is None:
        return "n/a"
    return f"{val:.{digits}f}{suffix}"


def fmt_delta(
    base: float | None, cand: float | None, lower_is_better: bool, suffix: str = "", digits: int = 1
) -> str:
    if base is None or cand is None:
        return "n/a"
    diff = cand - base
    if abs(diff) < (0.5 * (10 ** (-digits))):
        return f"0.0{suffix} ="
    arrow = "↑" if diff > 0 else "↓"
    better = (diff < 0) if lower_is_better else (diff > 0)
    tag = "good" if better else "reg"
    return f"{diff:+.{digits}f}{suffix} {arrow} ({tag})"


def select_representative_errors(scored_clips: list[dict[str, Any]], max_samples: int = 14) -> list[dict[str, Any]]:
    """Select representative worst-WER / translation-mismatch samples stratified across clips."""
    chosen: list[dict[str, Any]] = []
    per_clip_quota = max(2, max_samples // max(1, len(scored_clips)))
    for clip in scored_clips:
        cands = list(clip["error_samples"])
        # Prioritize high WER or low chrF2 on substantial utterances.
        cands.sort(
            key=lambda s: (
                s["clean_wer"] + (max(0.0, (55.0 - s["chrf2"]) / 100.0) if s["chrf2"] is not None else 0.0)
            ),
            reverse=True,
        )
        for item in cands[:per_clip_quota]:
            if item["clean_wer"] > 0.05 or (item["chrf2"] is not None and item["chrf2"] < 45.0):
                chosen.append(item)
    chosen.sort(key=lambda s: s["clean_wer"], reverse=True)
    return chosen[:max_samples]


def render_single_markdown(ev: dict[str, Any]) -> str:
    lines: list[str] = []
    cfg = ev["config"]
    lines.append(f"# SameWave Offline Accuracy Scorecard: `{ev['run_label']}`")
    lines.append("")
    lines.append(
        f"- **Timestamp**: `{ev['timestamp']}`  |  "
        f"**Audio**: {ev['overall']['audio_duration_sec'] / 60.0:.2f} min ({len(ev['clips'])} clips)"
    )
    lines.append(
        f"- **Config**: `asrTier={cfg.get('asr_tier')}`, `smartTurn={cfg.get('smart_turn_enabled')}`, "
        f"`minSilence={cfg.get('min_silence_seconds')}s`, "
        f"`vadThreshold={cfg.get('vad_threshold')}`, "
        f"`powerSaving={cfg.get('power_saving')}`, `disableVocab={cfg.get('disable_vocab')}`, "
        f"`finalMode={cfg.get('final_mode')}`, `mtModel={cfg.get('qwen_model')}`"
    )
    lines.append("")

    groups = [(b, ev["by_bucket"][b]) for b in ev["bucket_order"]] + [("OVERALL", ev["overall"])]

    # 1. ASR Accuracy
    lines.append("## 1. ASR Accuracy")
    lines.append("| Scope | Audio (s) | Strict WER | Clean WER | CER | Vocab KWR (hits/ref) |")
    lines.append("|---|---:|---:|---:|---:|---:|")
    for name, agg in groups:
        kwr_str = f"{fmt(agg['kwr'], '%')} ({agg['kwr_hits']}/{agg['kwr_ref']})" if agg["kwr"] is not None else "n/a"
        lines.append(
            f"| {name} | {agg['audio_duration_sec']:.1f} | {fmt(agg['strict_wer'], '%')} | "
            f"{fmt(agg['clean_wer'], '%')} | {fmt(agg['cer'], '%')} | {kwr_str} |"
        )
    lines.append("")

    # Per-clip ASR & Diarization detail
    lines.append("### Per-Clip Breakdown")
    lines.append(
        "| Clip | Accents | Dur (s) | Strict WER | Clean WER | CER | Lines (Ref) | "
        "Frag% | MidCut% | Spk (Pred/GT) | Spk Acc (All / Lbl) | chrF2 | Gloss% |"
    )
    lines.append("|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for c in ev["clips"]:
        d = c["diarization"]
        spk_cnt = f"{d['pred_speakers']}/{d['gt_speakers']}" if d else "n/a"
        spk_acc = (
            f"{fmt(d['acc_all'] * 100.0 if d['acc_all'] is not None else None, '%')} / "
            f"{fmt(d['acc_labeled'] * 100.0 if d['acc_labeled'] is not None else None, '%')}"
            if d
            else "n/a"
        )
        lines.append(
            f"| `{c['id']}` | {', '.join(c['accents'])} | {c['audio_duration_sec']:.1f} | "
            f"{fmt(c['strict_wer'], '%')} | {fmt(c['clean_wer'], '%')} | {fmt(c['cer'], '%')} | "
            f"{c['pred_sections']} ({c['ref_utterances']}) | {fmt(c['fragment_rate'], '%')} | "
            f"{fmt(c['mid_sentence_cut_rate'], '%')} | {spk_cnt} | {spk_acc} | "
            f"{fmt(c['chrf2'])} | {fmt(c['glossary_retention'], '%')} |"
        )
    lines.append("")

    # 2. Segmentation & Diarization
    lines.append("## 2. Segmentation & Diarization")
    lines.append(
        "| Scope | Pred/Ref Lines | Avg W/Line | Frag (<=3w) | Mid-Sent Cut | Paragraphs | "
        "Spk Pred/GT | Spk Acc (All) | Spk Acc (Labeled) | Unassigned |"
    )
    lines.append("|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for name, agg in groups:
        spk_ratio = (
            f"{agg['diar_pred_spks']}/{agg['diar_gt_spks']}"
            if agg["diar_gt_spks"] is not None
            else "n/a"
        )
        lines.append(
            f"| {name} | {agg['pred_sections']}/{agg['ref_utterances']} | {agg['avg_words_per_line']:.1f} | "
            f"{fmt(agg['fragment_rate'], '%')} | {fmt(agg['mid_sentence_cut_rate'], '%')} | "
            f"{agg['paragraph_count']} | {spk_ratio} | {fmt(agg['diar_acc_all'], '%')} | "
            f"{fmt(agg['diar_acc_labeled'], '%')} | {fmt(agg['diar_unassigned'], '%')} |"
        )
    lines.append("")

    # 3. Translation Quality
    lines.append("## 3. Translation Quality (EN -> ZH)")
    lines.append(
        "| Scope | chrF2 (vs Human ZH) | Glossary Retention | Context Repeat | Untranslated EN Echo | Failed/Empty ZH |"
    )
    lines.append("|---|---:|---:|---:|---:|---:|")
    for name, agg in groups:
        glos = (
            f"{fmt(agg['glossary_retention'], '%')} ({agg['glossary_zh_retained']}/{agg['glossary_en_recognized']})"
            if agg["glossary_retention"] is not None
            else "n/a"
        )
        lines.append(
            f"| {name} | {fmt(agg['chrf2'])} | {glos} | "
            f"{fmt(agg['suspicious_repeat_rate'], '%')} ({agg['suspicious_repeat_count']}) | "
            f"{fmt(agg['untranslated_echo_rate'], '%')} ({agg['untranslated_echo_count']}) | "
            f"{fmt(agg['failed_zh_rate'], '%')} ({agg['failed_zh_count']}) |"
        )
    lines.append("")

    # Vocabulary term breakdown if present
    vocab_clips = [c for c in ev["clips"] if c["vocab_details"]]
    if vocab_clips:
        lines.append("### Domain Vocabulary Breakdown")
        lines.append("| Clip | Term | Ref EN | SameWave EN | SameWave ZH Verbatim |")
        lines.append("|---|---|---:|---:|---:|")
        for c in vocab_clips:
            for item in c["vocab_details"]:
                lines.append(
                    f"| `{c['id']}` | `{item['term']}` | {item['ref_en']} | "
                    f"{item['hyp_en']} | {item['hyp_zh']} |"
                )
        lines.append("")

    # 4. Performance & Resource Guardrails
    lines.append("## 4. Performance & Resource Guardrails")
    lines.append(
        "| Scope | ASR RTF | Opus-MT p50/p90 (ms) | Qwen p50/p90 (ms) | TitaNet p50/p90 (ms) | Peak RSS (MB) |"
    )
    lines.append("|---|---:|---:|---:|---:|---:|")
    for name, agg in groups:
        opus_s = f"{fmt(agg['opus_p50'])} / {fmt(agg['opus_p90'])}"
        qwen_s = f"{fmt(agg['qwen_p50'])} / {fmt(agg['qwen_p90'])}"
        tit_s = f"{fmt(agg['titanet_p50'])} / {fmt(agg['titanet_p90'])}"
        lines.append(
            f"| {name} | {agg['asr_rtf']:.3f} | {opus_s} | {qwen_s} | {tit_s} | {agg['peak_rss_mb']:.1f} |"
        )
    lines.append("")

    # 5. Concrete Error Samples
    samples = select_representative_errors(ev["clips"], max_samples=14)
    if samples:
        lines.append("## 5. Representative Error Samples")
        for idx, s in enumerate(samples, 1):
            chrf_part = f" | chrF2={s['chrf2']:.1f}" if s["chrf2"] is not None else ""
            lines.append(
                f"**{idx}. `{s['clip_id']}` [{s['start_sec']:.1f}s–{s['end_sec']:.1f}s] "
                f"({', '.join(s['accents'])}; {s['speaker']}) — Clean WER={s['clean_wer'] * 100.0:.1f}%{chrf_part}**"
            )
            lines.append(f"- Ref EN: {s['ref_en']}")
            lines.append(f"- Hyp EN (aligned): {s['hyp_en'] or '(missed / empty)'}")
            if s.get("diffs"):
                lines.append(f"- Diffs: `{', '.join(s['diffs'])}`")
            if s["ref_zh"]:
                lines.append(f"- Ref ZH: {s['ref_zh']}")
            if s["hyp_zh"]:
                lines.append(f"- Hyp ZH (owning sections): {s['hyp_zh']}")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def render_ab_markdown(base_ev: dict[str, Any], cand_ev: dict[str, Any]) -> str:
    lines: list[str] = []
    lines.append(
        f"# SameWave A/B Benchmark Diff: `{base_ev['run_label']}` vs `{cand_ev['run_label']}`"
    )
    lines.append("")

    scopes = [
        b for b in base_ev["bucket_order"] if b in cand_ev["by_bucket"]
    ] + ["OVERALL"]

    def get_agg(ev: dict[str, Any], scope: str) -> dict[str, Any]:
        return ev["overall"] if scope == "OVERALL" else ev["by_bucket"][scope]

    metrics = [
        ("Strict WER (%)", "strict_wer", True, "%", 1),
        ("Clean WER (%)", "clean_wer", True, "%", 1),
        ("CER (%)", "cer", True, "%", 1),
        ("Vocab KWR (%)", "kwr", False, "%", 1),
        ("Fragment Rate (%)", "fragment_rate", True, "%", 1),
        ("Mid-Sent Cut (%)", "mid_sentence_cut_rate", True, "%", 1),
        ("Speaker Acc All (%)", "diar_acc_all", False, "%", 1),
        ("Speaker Acc Labeled (%)", "diar_acc_labeled", False, "%", 1),
        ("chrF2 (vs Human ZH)", "chrf2", False, "", 1),
        ("Glossary Retention (%)", "glossary_retention", False, "%", 1),
        ("Context Repeat (%)", "suspicious_repeat_rate", True, "%", 2),
        ("Untranslated EN Echo (%)", "untranslated_echo_rate", True, "%", 2),
        ("Failed/Empty ZH (%)", "failed_zh_rate", True, "%", 2),
        ("ASR RTF", "asr_rtf", True, "", 3),
        ("Opus-MT p50 (ms)", "opus_p50", True, "", 1),
        ("Qwen p50 (ms)", "qwen_p50", True, "", 1),
        ("TitaNet p50 (ms)", "titanet_p50", True, "", 1),
        ("Peak RSS (MB)", "peak_rss_mb", True, "", 1),
    ]

    for scope in scopes:
        b_agg = get_agg(base_ev, scope)
        c_agg = get_agg(cand_ev, scope)
        lines.append(f"## Scope: `{scope}`")
        lines.append(f"| Metric | {base_ev['run_label']} | {cand_ev['run_label']} | Delta |")
        lines.append("|---|---:|---:|---:|")
        for label, key, lower_better, suffix, digits in metrics:
            bv = b_agg.get(key)
            cv = c_agg.get(key)
            if bv is None and cv is None:
                continue
            lines.append(
                f"| {label} | {fmt(bv, suffix, digits)} | {fmt(cv, suffix, digits)} | "
                f"{fmt_delta(bv, cv, lower_better, suffix, digits)} |"
            )
        lines.append("")

    # Per-clip diff summary
    cand_by_id = {c["id"]: c for c in cand_ev["clips"]}
    lines.append("## Per-Clip Diff")
    lines.append(
        f"| Clip | Clean WER ({base_ev['run_label']} -> {cand_ev['run_label']}) | "
        f"Spk Acc All | chrF2 | ASR RTF |"
    )
    lines.append("|---|---|---|---|---|")
    for bc in base_ev["clips"]:
        cc = cand_by_id.get(bc["id"])
        if not cc:
            continue
        b_spk = bc["diarization"]["acc_all"] * 100.0 if (bc["diarization"] and bc["diarization"]["acc_all"] is not None) else None
        c_spk = cc["diarization"]["acc_all"] * 100.0 if (cc["diarization"] and cc["diarization"]["acc_all"] is not None) else None
        lines.append(
            f"| `{bc['id']}` | {bc['clean_wer']:.1f}% -> {cc['clean_wer']:.1f}% "
            f"({fmt_delta(bc['clean_wer'], cc['clean_wer'], True, '%', 1)}) | "
            f"{fmt(b_spk, '%')} -> {fmt(c_spk, '%')} | "
            f"{fmt(bc['chrf2'])} -> {fmt(cc['chrf2'])} | "
            f"{bc['asr_compute_sec'] / max(0.001, bc['audio_duration_sec']):.3f} -> "
            f"{cc['asr_compute_sec'] / max(0.001, cc['audio_duration_sec']):.3f} |"
        )
    lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Score SameWave offline evaluation benchmark results.")
    parser.add_argument("manifest", type=Path, help="Path to benchmark manifest.json")
    parser.add_argument("baseline", type=Path, help="Path to baseline result JSON")
    parser.add_argument("candidate", type=Path, nargs="?", default=None, help="Optional candidate result JSON for A/B diff")
    parser.add_argument("--markdown-out", type=Path, default=None, help="Optional output path for Markdown report")
    args = parser.parse_args()

    manifest = json.loads(args.manifest.read_text(encoding="utf-8"))
    baseline_res = json.loads(args.baseline.read_text(encoding="utf-8"))

    if args.candidate is not None:
        cand_res = json.loads(args.candidate.read_text(encoding="utf-8"))
        base_ids = {c["id"] for c in baseline_res.get("clips", [])}
        cand_ids = {c["id"] for c in cand_res.get("clips", [])}
        common_ids = base_ids & cand_ids
        base_ev = evaluate_run(manifest, baseline_res, allowed_clip_ids=common_ids)
        cand_ev = evaluate_run(manifest, cand_res, allowed_clip_ids=common_ids)
        report = render_ab_markdown(base_ev, cand_ev)
        if base_ids != cand_ids:
            note = (
                f"\n_Note: A/B comparison restricted to {len(common_ids)} common clips "
                f"(baseline had {len(base_ids)}, candidate had {len(cand_ids)})._\n"
            )
            report = report.replace("\n\n## ", f"\n{note}\n## ", 1)
    else:
        base_ev = evaluate_run(manifest, baseline_res)
        report = render_single_markdown(base_ev)

    print(report)
    if args.markdown_out is not None:
        args.markdown_out.parent.mkdir(parents=True, exist_ok=True)
        args.markdown_out.write_text(report, encoding="utf-8")
        print(f"[score] Wrote Markdown report to {args.markdown_out}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
