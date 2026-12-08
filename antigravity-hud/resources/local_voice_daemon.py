#!/usr/bin/env python3
"""
Local Apple Silicon Voice Daemon for Antigravity Walk-and-Talk Dispatcher.

Keeps flagship local STT (`mlx-community/whisper-large-v3-turbo` on Apple MLX Metal GPU)
and local neural TTS (`Kokoro-82M` for English + `Piper VITS ru_RU-dmitri` for Russian,
with macOS neural fallback) warm in RAM on loopback (`127.0.0.1:17391`) for sub-second
AirPods Walk-and-Talk turn-taking.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import shutil
import subprocess
import tempfile
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Optional, Tuple

import numpy as np

DEFAULT_STT_REPO = os.environ.get("AGY_STT_MODEL", "mlx-community/whisper-large-v3-turbo")
DEFAULT_STT_PROCESSOR = os.environ.get("AGY_STT_PROCESSOR", "openai/whisper-large-v3-turbo")
DEFAULT_EN_VOICE = os.environ.get("AGY_EN_TTS_VOICE", "af_heart")

MODELS_DIR = Path.home() / "Library/Application Support/AntigravityHUD/models/tts"
KOKORO_MODEL_PATH = MODELS_DIR / "kokoro-v1.0.int8.onnx"
KOKORO_VOICES_PATH = MODELS_DIR / "voices-v1.0.bin"
PIPER_RU_MODEL_PATH = MODELS_DIR / "ru_RU-dmitri-medium.onnx"


def resolve_binary(name: str, extra_paths: Tuple[str, ...] = ()) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    home = str(Path.home())
    candidates = list(extra_paths) + [
        f"{home}/.local/bin/{name}",
        f"/opt/homebrew/bin/{name}",
        f"/usr/local/bin/{name}",
        f"/usr/bin/{name}",
    ]
    for path in candidates:
        if os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    return None


FFMPEG_BIN = resolve_binary("ffmpeg")
AFCONVERT_BIN = resolve_binary("afconvert")
SAY_BIN = resolve_binary("say")


def decode_audio_to_16k_float32(audio_path: str) -> np.ndarray:
    """Decode any .m4a/.wav/.mp3/.caf file into 16kHz mono float32 PCM without requiring ffprobe."""
    if FFMPEG_BIN:
        pcm_bytes = subprocess.check_output(
            [
                FFMPEG_BIN,
                "-nostdin",
                "-i",
                audio_path,
                "-f",
                "f32le",
                "-ac",
                "1",
                "-ar",
                "16000",
                "-loglevel",
                "error",
                "-",
            ],
            timeout=20,
        )
        return np.frombuffer(pcm_bytes, dtype=np.float32).copy()

    if AFCONVERT_BIN:
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
            wav_path = tmp.name
        try:
            subprocess.check_call(
                [AFCONVERT_BIN, "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", audio_path, wav_path],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
            )
            with wave.open(wav_path, "rb") as wf:
                raw = wf.readframes(wf.getnframes())
            pcm16 = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0
            return pcm16
        finally:
            try:
                os.remove(wav_path)
            except OSError:
                pass

    raise RuntimeError("Neither ffmpeg nor afconvert is available to decode audio")


def convert_wav_bytes_to_output(wav_bytes: bytes, fmt: str = "m4a") -> Tuple[bytes, str]:
    """Convert in-memory WAV bytes to compact AAC .m4a (~6 KB/s) for instant 5G AirPods delivery."""
    if fmt.lower() == "wav":
        return wav_bytes, "audio/wav"

    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as in_tmp:
        in_wav = in_tmp.name
        in_tmp.write(wav_bytes)
    out_m4a = in_wav[:-4] + ".m4a"

    try:
        if AFCONVERT_BIN:
            subprocess.check_call(
                [AFCONVERT_BIN, "-f", "m4af", "-d", "aac", "-b", "48000", in_wav, out_m4a],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=15,
            )
            if os.path.isfile(out_m4a) and os.path.getsize(out_m4a) > 0:
                return Path(out_m4a).read_bytes(), "audio/mp4"

        if FFMPEG_BIN:
            subprocess.check_call(
                [
                    FFMPEG_BIN,
                    "-nostdin",
                    "-y",
                    "-i",
                    in_wav,
                    "-c:a",
                    "aac",
                    "-b:a",
                    "48k",
                    "-loglevel",
                    "error",
                    out_m4a,
                ],
                timeout=15,
            )
            if os.path.isfile(out_m4a) and os.path.getsize(out_m4a) > 0:
                return Path(out_m4a).read_bytes(), "audio/mp4"
    except Exception:
        pass
    finally:
        for p in (in_wav, out_m4a):
            try:
                if os.path.exists(p):
                    os.remove(p)
            except OSError:
                pass

    return wav_bytes, "audio/wav"


def encode_pcm_to_audio_bytes(samples: np.ndarray, sample_rate: int, fmt: str = "m4a") -> Tuple[bytes, str]:
    clipped = np.clip(samples, -1.0, 1.0)
    pcm16 = (clipped * 32767.0).astype(np.int16)

    wav_buf = io.BytesIO()
    with wave.open(wav_buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(int(sample_rate))
        wf.writeframes(pcm16.tobytes())
    return convert_wav_bytes_to_output(wav_buf.getvalue(), fmt=fmt)


class LocalVoiceRuntime:
    def __init__(self) -> None:
        self.gpu_lock = threading.Lock()
        self.tts_lock = threading.Lock()
        self.stt_model: Any = None
        self.kokoro_tts: Any = None
        self.piper_ru_tts: Any = None
        self.stt_label = "Whisper Large-v3-Turbo (MLX)"
        self.tts_label = "Kokoro-82M + Piper RU"
        self.stt_error: Optional[str] = None
        self.tts_error: Optional[str] = None

    def ensure_stt_loaded(self) -> Any:
        if self.stt_model is not None:
            return self.stt_model
        from huggingface_hub import snapshot_download
        from mlx_audio.stt import utils as stt_utils
        from transformers import WhisperProcessor

        try:
            resolved_stt_path = snapshot_download(DEFAULT_STT_REPO, local_files_only=True)
        except Exception:
            resolved_stt_path = DEFAULT_STT_REPO

        model = stt_utils.load_model(resolved_stt_path)
        if getattr(model, "_processor", None) is None:
            try:
                model._processor = WhisperProcessor.from_pretrained(
                    DEFAULT_STT_PROCESSOR,
                    local_files_only=True,
                )
            except Exception:
                model._processor = WhisperProcessor.from_pretrained(DEFAULT_STT_PROCESSOR)
        self.stt_model = model
        self.stt_error = None
        return model

    def ensure_kokoro_loaded(self) -> Any:
        if self.kokoro_tts is not None:
            return self.kokoro_tts
        if not (KOKORO_MODEL_PATH.is_file() and KOKORO_VOICES_PATH.is_file()):
            return None
        from kokoro_onnx import Kokoro

        self.kokoro_tts = Kokoro(str(KOKORO_MODEL_PATH), str(KOKORO_VOICES_PATH))
        return self.kokoro_tts

    def ensure_piper_ru_loaded(self) -> Any:
        if self.piper_ru_tts is not None:
            return self.piper_ru_tts
        if not PIPER_RU_MODEL_PATH.is_file():
            return None
        try:
            from piper_tts.voice import PiperVoice
        except ImportError:
            from piper.voice import PiperVoice

        self.piper_ru_tts = PiperVoice.load(str(PIPER_RU_MODEL_PATH))
        return self.piper_ru_tts

    def refresh_tts_label(self) -> str:
        parts = []
        if self.kokoro_tts is not None or KOKORO_MODEL_PATH.is_file():
            parts.append("Kokoro-82M")
        if self.piper_ru_tts is not None or PIPER_RU_MODEL_PATH.is_file():
            parts.append("Piper-RU")
        self.tts_label = " + ".join(parts) if parts else "macOS Neural"
        return self.tts_label

    def warmup_background(self) -> None:
        def _run() -> None:
            with self.gpu_lock:
                try:
                    self.ensure_stt_loaded()
                except Exception as exc:
                    self.stt_error = str(exc)
            with self.tts_lock:
                try:
                    self.ensure_kokoro_loaded()
                    self.ensure_piper_ru_loaded()
                    self.refresh_tts_label()
                except Exception as exc:
                    self.tts_error = str(exc)

        threading.Thread(target=_run, daemon=True).start()

    def transcribe(
        self,
        audio_path: str,
        language: str = "auto",
        prompt_hint: str = "",
    ) -> dict[str, Any]:
        t0 = time.time()
        waveform = decode_audio_to_16k_float32(audio_path)
        if waveform.size < 1600:
            return {
                "ok": True,
                "text": "",
                "language": "en",
                "model": self.stt_label,
                "elapsedMs": int((time.time() - t0) * 1000),
            }

        lang_arg: Optional[str] = None
        if language and language.lower() not in ("auto", ""):
            lang_arg = "ru" if language.lower().startswith("ru") else "en"

        with self.gpu_lock:
            model = self.ensure_stt_loaded()
            kwargs: dict[str, Any] = {
                "condition_on_previous_text": False,
                "return_timestamps": False,
            }
            if lang_arg:
                kwargs["language"] = lang_arg
            if prompt_hint.strip():
                kwargs["initial_prompt"] = prompt_hint.strip()

            result = model.generate(waveform, **kwargs)

        text = (getattr(result, "text", None) or str(result)).strip()
        detected_lang = getattr(result, "language", None) or lang_arg or self._guess_lang(text)
        return {
            "ok": True,
            "text": text,
            "language": detected_lang,
            "model": self.stt_label,
            "elapsedMs": int((time.time() - t0) * 1000),
        }

    def synthesize(
        self,
        text: str,
        language: str = "auto",
        fmt: str = "m4a",
        voice: str = "",
    ) -> Tuple[bytes, str, str, int]:
        t0 = time.time()
        lang_is_ru = language.lower().startswith("ru") or self._guess_lang(text) == "ru"

        try:
            with self.tts_lock:
                if lang_is_ru:
                    piper_voice = self.ensure_piper_ru_loaded()
                    if piper_voice is not None:
                        spoken_ru = text.replace("-", " ").replace("_", " ")
                        wav_buf = io.BytesIO()
                        with wave.open(wav_buf, "wb") as wf:
                            piper_voice.synthesize_wav(spoken_ru, wf)
                        audio_bytes, mime = convert_wav_bytes_to_output(wav_buf.getvalue(), fmt=fmt)
                        elapsed_ms = int((time.time() - t0) * 1000)
                        return audio_bytes, mime, "Piper Neural RU (dmitri)", elapsed_ms
                else:
                    kokoro = self.ensure_kokoro_loaded()
                    if kokoro is not None:
                        chosen_voice = voice if (voice and "_" in voice) else DEFAULT_EN_VOICE
                        samples, sr = kokoro.create(
                            text,
                            voice=chosen_voice,
                            speed=1.08,
                            lang="en-us",
                        )
                        audio_bytes, mime = encode_pcm_to_audio_bytes(
                            np.asarray(samples, dtype=np.float32),
                            int(sr),
                            fmt=fmt,
                        )
                        elapsed_ms = int((time.time() - t0) * 1000)
                        return audio_bytes, mime, f"Kokoro-82M ({chosen_voice})", elapsed_ms
        except Exception as exc:
            self.tts_error = str(exc)

        audio_bytes = self._fallback_say(text=text, lang_is_ru=lang_is_ru)
        elapsed_ms = int((time.time() - t0) * 1000)
        fallback_name = "macOS Neural (Milena)" if lang_is_ru else "macOS Neural (Samantha)"
        return audio_bytes, "audio/mp4", fallback_name, elapsed_ms

    @staticmethod
    def _fallback_say(text: str, lang_is_ru: bool) -> bytes:
        if not SAY_BIN:
            raise RuntimeError("No TTS backend available")
        with tempfile.NamedTemporaryFile(suffix=".m4a", delete=False) as tmp:
            out_path = tmp.name
        try:
            voice = "Milena" if lang_is_ru else "Samantha"
            subprocess.check_call(
                [SAY_BIN, "-v", voice, "-r", "194", "-o", out_path, "--data-format=aac", text],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=15,
            )
            return Path(out_path).read_bytes()
        finally:
            try:
                if os.path.exists(out_path):
                    os.remove(out_path)
            except OSError:
                pass

    @staticmethod
    def _guess_lang(text: str) -> str:
        cyr = sum(1 for ch in text if "\u0400" <= ch <= "\u04ff")
        lat = sum(1 for ch in text if ("a" <= ch.lower() <= "z"))
        return "ru" if (cyr >= 3 and cyr * 2 >= lat) else "en"


RUNTIME = LocalVoiceRuntime()


class VoiceDaemonHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: Any) -> None:
        return

    def _send_json(self, payload: dict[str, Any], status: int = 200) -> None:
        raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self) -> None:
        if self.path.startswith("/health"):
            self._send_json(
                {
                    "ok": True,
                    "sttLoaded": RUNTIME.stt_model is not None,
                    "ttsLoaded": (RUNTIME.kokoro_tts is not None or RUNTIME.piper_ru_tts is not None),
                    "sttModel": RUNTIME.stt_label,
                    "ttsModel": RUNTIME.refresh_tts_label(),
                    "sttError": RUNTIME.stt_error,
                    "ttsError": RUNTIME.tts_error,
                }
            )
            return
        self._send_json({"ok": False, "error": "Not found"}, status=404)

    def do_POST(self) -> None:
        length = int(self.headers.get("Content-Length", "0") or "0")
        raw_body = self.rfile.read(length) if length > 0 else b"{}"
        try:
            body = json.loads(raw_body.decode("utf-8"))
        except Exception:
            self._send_json({"ok": False, "error": "Invalid JSON"}, status=400)
            return

        if self.path.startswith("/transcribe"):
            audio_path = str(body.get("audioPath", "")).strip()
            if not audio_path or not os.path.isfile(audio_path):
                self._send_json({"ok": False, "error": "Audio file not found"}, status=400)
                return
            language = str(body.get("language", "auto"))
            prompt_hint = str(body.get("promptHint", ""))
            try:
                res = RUNTIME.transcribe(audio_path=audio_path, language=language, prompt_hint=prompt_hint)
                self._send_json(res)
            except Exception as exc:
                self._send_json({"ok": False, "error": str(exc)}, status=500)
            return

        if self.path.startswith("/synthesize"):
            text = str(body.get("text", "")).strip()
            if not text:
                self._send_json({"ok": False, "error": "Empty text"}, status=400)
                return
            language = str(body.get("language", "auto"))
            fmt = str(body.get("format", "m4a"))
            voice = str(body.get("voice", ""))
            try:
                audio_bytes, mime, model_used, elapsed_ms = RUNTIME.synthesize(
                    text=text,
                    language=language,
                    fmt=fmt,
                    voice=voice,
                )
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(audio_bytes)))
                self.send_header("X-TTS-Model", model_used)
                self.send_header("X-TTS-Elapsed-Ms", str(elapsed_ms))
                self.end_headers()
                self.wfile.write(audio_bytes)
            except Exception as exc:
                self._send_json({"ok": False, "error": str(exc)}, status=500)
            return

        self._send_json({"ok": False, "error": "Not found"}, status=404)


def main() -> None:
    parser = argparse.ArgumentParser(description="Antigravity Local Voice Daemon")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=17391)
    args = parser.parse_args()

    RUNTIME.warmup_background()
    server = ThreadingHTTPServer((args.host, args.port), VoiceDaemonHandler)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
