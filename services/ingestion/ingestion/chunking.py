"""Text extraction and chunking. Pure functions: no AWS, easy to unit-test."""

from __future__ import annotations

import io
import re

SUPPORTED_SUFFIXES = (".txt", ".md", ".markdown", ".pdf", ".html", ".htm")

_TAG = re.compile(r"<[^>]+>")
_SCRIPT = re.compile(r"<(script|style)[^>]*>.*?</\1>", re.S | re.I)
_SENTENCE = re.compile(r"(?<=[.!?])\s+")


def is_supported(key: str) -> bool:
    return key.lower().endswith(SUPPORTED_SUFFIXES)


def extract_text(key: str, data: bytes) -> str:
    """Plain text from a txt/md/html/pdf object."""
    lower = key.lower()
    if lower.endswith(".pdf"):
        from pypdf import PdfReader

        reader = PdfReader(io.BytesIO(data))
        return "\n\n".join((page.extract_text() or "") for page in reader.pages)
    text = data.decode("utf-8", errors="replace")
    if lower.endswith((".html", ".htm")):
        text = _TAG.sub(" ", _SCRIPT.sub(" ", text))
    return text


def _normalise(text: str) -> str:
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    text = re.sub(r"[ \t]+", " ", text)
    return re.sub(r"\n{3,}", "\n\n", text).strip()


def _pieces(text: str, max_chars: int) -> list[str]:
    """Split into units no longer than max_chars: paragraphs, then sentences, then hard cuts."""
    out: list[str] = []
    for para in text.split("\n\n"):
        para = para.strip()
        if not para:
            continue
        if len(para) <= max_chars:
            out.append(para)
            continue
        for sentence in _SENTENCE.split(para):
            while len(sentence) > max_chars:
                out.append(sentence[:max_chars])
                sentence = sentence[max_chars:]
            if sentence.strip():
                out.append(sentence.strip())
    return out


def chunk_text(text: str, max_chars: int = 2000, overlap_chars: int = 200) -> list[str]:
    """Greedy packing of paragraphs/sentences into chunks of at most max_chars.

    Each chunk after the first starts with the tail (up to overlap_chars) of the previous one, so a fact
    split across a boundary is still retrievable. ~2000 characters is roughly 400-500 tokens: small
    enough to keep retrieval precise, far below Titan v2's 8,192-token input limit.
    """
    if overlap_chars >= max_chars:
        raise ValueError("overlap_chars must be smaller than max_chars")
    text = _normalise(text)
    if not text:
        return []

    chunks: list[str] = []
    current = ""
    for piece in _pieces(text, max_chars - overlap_chars - 2):  # -2: the "\n\n" joining tail and piece
        candidate = f"{current}\n\n{piece}" if current else piece
        if len(candidate) <= max_chars:
            current = candidate
            continue
        chunks.append(current)
        tail = current[-overlap_chars:] if overlap_chars else ""
        # start the overlap on a word boundary
        if tail and " " in tail:
            tail = tail[tail.index(" ") + 1 :]
        current = f"{tail}\n\n{piece}" if tail else piece
    if current:
        chunks.append(current)
    return chunks
