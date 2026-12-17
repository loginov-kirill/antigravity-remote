#!/usr/bin/env python3
"""Multilingual (EN + RU + VI) Document OCR, Amount & Expiry Extractor for 24/7 Cloud Stack.

Watches `/var/lib/antigravity-cloud/docs-inbox/` for PDFs and images (invoices, receipts,
bank statements, visas, leases, tax notices):
  1. Extracts embedded text via `pdftotext`; automatically falls back to `pdftoppm` + `tesseract`
     (`eng+rus+vie`) for scanned PDFs and photos.
  2. Parses total amounts (`USD`, `EUR`, `VND`, `RUB`) and expiration / due dates.
  3. Writes clean Markdown with YAML metadata into `/var/lib/antigravity-cloud/docs-vault/`
     so Cognee nightly RAG indexes every document automatically.
  4. Moves processed originals to `docs-inbox/processed/` and sends a signal-only Lifelog
     notification whenever an upcoming expiration/due date (within 180 days) is detected.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import urllib.request
from pathlib import Path
from typing import Any

INBOX_DIR = Path(os.environ.get("DOCS_INBOX_DIR", "/var/lib/antigravity-cloud/docs-inbox"))
VAULT_DIR = Path(os.environ.get("DOCS_VAULT_DIR", "/var/lib/antigravity-cloud/docs-vault"))
LIFELOG_API_URL = os.environ.get("LIFELOG_API_URL", "http://127.0.0.1:17420").rstrip("/")
LIFELOG_AUTH_TOKEN = os.environ.get("LIFELOG_AUTH_TOKEN", os.environ.get("BRIDGE_AUTH_TOKEN", "")).strip()
OCR_LANGS = os.environ.get("DOCS_OCR_LANGS", "eng+rus+vie")

SUPPORTED_EXTS = {".pdf", ".png", ".jpg", ".jpeg", ".webp", ".tif", ".tiff"}

AMOUNT_RE = re.compile(
    r"(?:(?P<sym>[\$\u20ac\u20ab\u20bd])\s*(?P<val1>\d{1,3}(?:[.,\s]\d{3})*(?:[.,]\d{2})?))"
    r"|(?:(?P<val2>\d{1,3}(?:[.,\s]\d{3})*(?:[.,]\d{2})?)\s*(?P<cur>USD|EUR|VND|RUB|USDT)\b)",
    re.IGNORECASE,
)

DEADLINE_CONTEXT_RE = re.compile(
    r"(?:valid\s+until|expires?(?:\s+on)?|expiry(?:\s+date)?|due\s+date|renewal\s+date"
    r"|действителен\s+до|срок\s+действия|оплатить\s+до|h\u1ea1n\s+ch\u00f3t|c\u00f3\s+gi\u00e1\s+tr\u1ecb\s+\u0111\u1ebfn)"
    r"[^\n\d]{0,28}(?P<date>\d{4}-\d{2}-\d{2}|\d{2}[./]\d{2}[./]\d{4})",
    re.IGNORECASE,
)


def slugify(name: str) -> str:
    clean = re.sub(r"[^a-zA-Z0-9_-]+", "-", name.strip()).strip("-").lower()
    return clean[:64] or "document"


def extract_text_from_image(img_path: Path, langs: str = OCR_LANGS) -> str:
    proc = subprocess.run(
        ["tesseract", str(img_path), "stdout", "-l", langs, "--oem", "1", "--psm", "3"],
        capture_output=True,
        text=True,
        timeout=90,
        check=False,
    )
    return (proc.stdout or "").strip()


def extract_text_from_pdf(pdf_path: Path, langs: str = OCR_LANGS, max_ocr_pages: int = 15) -> tuple[str, str]:
    proc = subprocess.run(
        ["pdftotext", "-layout", str(pdf_path), "-"],
        capture_output=True,
        text=True,
        timeout=45,
        check=False,
    )
    direct = (proc.stdout or "").strip()
    non_ws = len(re.sub(r"\s+", "", direct))
    if non_ws >= 80:
        return direct, "pdftotext"

    pages_text: list[str] = []
    with tempfile.TemporaryDirectory(prefix="agy_ocr_") as tmp:
        prefix = Path(tmp) / "page"
        subprocess.run(
            ["pdftoppm", "-png", "-r", "220", "-l", str(max_ocr_pages), str(pdf_path), str(prefix)],
            capture_output=True,
            timeout=120,
            check=False,
        )
        for png in sorted(Path(tmp).glob("page*.png")):
            chunk = extract_text_from_image(png, langs=langs)
            if chunk:
                pages_text.append(chunk)
    combined = "\n\n".join(pages_text).strip()
    return (combined or direct), "tesseract-pdf"


def parse_IsoDate(raw: str) -> dt.date | None:
    raw = raw.strip()
    for fmt in ("%Y-%m-%d", "%d.%m.%Y", "%d/%m/%Y"):
        try:
            return dt.datetime.strptime(raw, fmt).date()
        except ValueError:
            continue
    return None


def extract_structured_metadata(text: str) -> dict[str, Any]:
    sym_map = {"$": "USD", "\u20ac": "EUR", "\u20ab": "VND", "\u20bd": "RUB"}
    amounts: list[str] = []
    for m in AMOUNT_RE.finditer(text):
        if m.group("sym") and m.group("val1"):
            cur = sym_map.get(m.group("sym"), "USD")
            val = m.group("val1").strip()
        else:
            cur = (m.group("cur") or "USD").upper()
            val = (m.group("val2") or "").strip()
        entry = f"{val} {cur}"
        if val and entry not in amounts:
            amounts.append(entry)
        if len(amounts) >= 5:
            break

    deadlines: list[str] = []
    for m in DEADLINE_CONTEXT_RE.finditer(text):
        parsed = parse_IsoDate(m.group("date"))
        if parsed:
            iso = parsed.isoformat()
            if iso not in deadlines:
                deadlines.append(iso)

    return {"amounts": amounts, "deadlines": deadlines}


def notify_lifelog_deadline(doc_name: str, deadline_iso: str, amounts: list[str]) -> None:
    amt_suffix = f" ({amounts[0]})" if amounts else ""
    body = f"Document {doc_name}{amt_suffix} has due or expiry date {deadline_iso}. Archived to cloud vault."
    body = body.replace("\u2014", ",").replace("\u2013", ",")[:360]
    req = urllib.request.Request(
        f"{LIFELOG_API_URL}/api/v1/notify",
        data=json.dumps(
            {
                "title": f"Document Deadline: {deadline_iso}",
                "body": body,
                "advisor_key": "ops",
                "severity": "info",
            }
        ).encode("utf-8"),
        method="POST",
        headers={"Content-Type": "application/json; charset=utf-8"},
    )
    if LIFELOG_AUTH_TOKEN:
        req.add_header("Authorization", f"Bearer {LIFELOG_AUTH_TOKEN}")
    try:
        with urllib.request.urlopen(req, timeout=4.5):
            pass
    except Exception:
        pass


def process_document(file_path: Path, vault_dir: Path = VAULT_DIR, notify: bool = True) -> dict[str, Any]:
    raw_bytes = file_path.read_bytes()
    sha12 = hashlib.sha256(raw_bytes).hexdigest()[:12]
    ext = file_path.suffix.lower()

    if ext == ".pdf":
        text, engine = extract_text_from_pdf(file_path)
    else:
        text, engine = extract_text_from_image(file_path), "tesseract-image"

    meta = extract_structured_metadata(text)
    now = dt.datetime.now(dt.timezone.utc)
    month_dir = vault_dir / now.strftime("%Y-%m")
    month_dir.mkdir(parents=True, exist_ok=True)

    out_md = month_dir / f"{now.strftime('%Y-%m-%d')}_{slugify(file_path.stem)}_{sha12}.md"
    frontmatter = [
        "---",
        f"source_file: {json.dumps(file_path.name)}",
        f"sha256_12: {sha12}",
        f"ocr_engine: {engine}",
        f"ingested_at: {now.isoformat()}",
        f"detected_amounts: {json.dumps(meta['amounts'], ensure_ascii=False)}",
        f"detected_deadlines: {json.dumps(meta['deadlines'])}",
        "---",
        "",
        f"# {file_path.name}",
        "",
        text or "_No readable text extracted._",
        "",
    ]
    out_md.write_text("\n".join(frontmatter), encoding="utf-8")

    today = now.date()
    if notify:
        for d_iso in meta["deadlines"]:
            d_obj = dt.date.fromisoformat(d_iso)
            days_left = (d_obj - today).days
            if -3 <= days_left <= 180:
                notify_lifelog_deadline(file_path.name, d_iso, meta["amounts"])
                break

    return {
        "ok": True,
        "source": str(file_path),
        "markdown": str(out_md),
        "engine": engine,
        "chars": len(text),
        "amounts": meta["amounts"],
        "deadlines": meta["deadlines"],
    }


def sweep_inbox(inbox_dir: Path = INBOX_DIR, vault_dir: Path = VAULT_DIR) -> list[dict[str, Any]]:
    inbox_dir.mkdir(parents=True, exist_ok=True)
    processed_dir = inbox_dir / "processed"
    processed_dir.mkdir(parents=True, exist_ok=True)
    results: list[dict[str, Any]] = []

    for item in sorted(inbox_dir.iterdir()):
        if not item.is_file() or item.name.startswith("."):
            continue
        if item.suffix.lower() not in SUPPORTED_EXTS:
            continue
        res = process_document(item, vault_dir=vault_dir)
        dest = processed_dir / item.name
        if dest.exists():
            dest = processed_dir / f"{item.stem}_{int(dt.datetime.now().timestamp())}{item.suffix}"
        shutil.move(str(item), str(dest))
        results.append(res)
    return results


def main() -> None:
    parser = argparse.ArgumentParser(description="Multilingual Cloud Document OCR & Deadline Extractor.")
    parser.add_argument("--file", help="Process a single PDF/image without moving it")
    parser.add_argument("--inbox", default=str(INBOX_DIR), help="Inbox directory to sweep")
    parser.add_argument("--vault", default=str(VAULT_DIR), help="Output Markdown vault directory")
    args = parser.parse_args()

    if args.file:
        res = process_document(Path(args.file), vault_dir=Path(args.vault))
        print(json.dumps(res, ensure_ascii=False, indent=2))
    else:
        out = sweep_inbox(inbox_dir=Path(args.inbox), vault_dir=Path(args.vault))
        print(json.dumps({"ok": True, "processed": len(out), "items": out}, ensure_ascii=False))


if __name__ == "__main__":
    main()
