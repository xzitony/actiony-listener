#!/usr/bin/env python3
"""
listener.py — Local-only action item capture daemon.

Pipeline:
  UMC404HD channel  ->  VAD  ->  faster-whisper  ->  Ollama  ->  Reminders / SQLite

Everything runs locally. No network calls except localhost Ollama.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import queue
import signal
import sqlite3
import subprocess
import sys
import threading
import time
import tomllib
import uuid
from dataclasses import dataclass, asdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

import numpy as np
import requests
import sounddevice as sd
import torch
from faster_whisper import WhisperModel

# ---------- logging ----------

log = logging.getLogger("listener")


def setup_logging(level: str = "INFO") -> None:
    logging.basicConfig(
        level=getattr(logging, level.upper(), logging.INFO),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        datefmt="%H:%M:%S",
    )


# ---------- config ----------

@dataclass
class Config:
    # audio
    device_name: str = "UMC404HD"
    channel: int = 0  # 0-indexed; channel 1 on the device is index 0
    sample_rate: int = 16000  # Whisper expects 16kHz
    block_seconds: float = 0.5  # how often the audio callback fires

    # vad
    vad_threshold: float = 0.5  # 0.0-1.0; higher = stricter speech detection
    min_speech_seconds: float = 0.5
    max_segment_seconds: float = 45.0  # force-flush after this much speech
    silence_seconds: float = 1.2  # silence required to close a segment

    # whisper
    whisper_model: str = "large-v3"  # or "large-v3-turbo", "medium", etc.
    whisper_device: str = "auto"  # "cpu", "cuda", "auto"
    whisper_compute_type: str = "auto"  # "int8", "float16", "auto"
    whisper_language: str = "en"

    # ollama / extraction
    ollama_url: str = "http://localhost:11434"
    ollama_model: str = "qwen2.5:14b"
    extraction_prompt_path: str = "prompts/extract.txt"

    # output
    db_path: str = "~/.listener/items.db"
    write_to_reminders: bool = True
    reminders_list_name: str = "Listener"

    # logging
    log_level: str = "INFO"
    heartbeat_seconds: float = 30.0  # 0 to disable

    @classmethod
    def load(cls, path: Path) -> "Config":
        if not path.exists():
            log.warning("Config %s not found; using defaults.", path)
            return cls()
        with path.open("rb") as f:
            data = tomllib.load(f)
        return cls(**data)


# ---------- audio capture ----------

class AudioCapture:
    """Pulls a single channel off the configured input device into a queue of float32 frames."""

    def __init__(self, cfg: Config, out_queue: "queue.Queue[np.ndarray]"):
        self.cfg = cfg
        self.q = out_queue
        self.stream: Optional[sd.InputStream] = None

    def _resolve_device(self) -> int:
        devices = sd.query_devices()
        for idx, dev in enumerate(devices):
            name = dev.get("name", "")
            if self.cfg.device_name.lower() in name.lower() and dev.get("max_input_channels", 0) > 0:
                log.info("Audio device matched: [%d] %s (%d in)", idx, name, dev["max_input_channels"])
                return idx
        # fall back to default
        log.warning("Device '%s' not found; using default input.", self.cfg.device_name)
        return sd.default.device[0]

    def _callback(self, indata, frames, time_info, status):
        if status:
            log.debug("Audio status: %s", status)
        # indata shape: (frames, channels). Pull out the configured channel.
        if indata.shape[1] <= self.cfg.channel:
            log.error("Channel %d out of range for %d-channel input.", self.cfg.channel, indata.shape[1])
            return
        mono = indata[:, self.cfg.channel].astype(np.float32).copy()
        try:
            self.q.put_nowait(mono)
        except queue.Full:
            log.warning("Audio queue full; dropping frame.")

    def start(self) -> None:
        device = self._resolve_device()
        info = sd.query_devices(device)
        channels = info["max_input_channels"]
        if channels < self.cfg.channel + 1:
            raise RuntimeError(f"Device has {channels} input channels; channel {self.cfg.channel} unavailable.")

        block = int(self.cfg.sample_rate * self.cfg.block_seconds)
        self.stream = sd.InputStream(
            device=device,
            channels=channels,
            samplerate=self.cfg.sample_rate,
            blocksize=block,
            dtype="float32",
            callback=self._callback,
        )
        self.stream.start()
        log.info("Audio capture started on channel %d @ %d Hz.", self.cfg.channel, self.cfg.sample_rate)

    def stop(self) -> None:
        if self.stream is not None:
            self.stream.stop()
            self.stream.close()
            self.stream = None
            log.info("Audio capture stopped.")


# ---------- VAD + segmenter ----------

class Segmenter:
    """Wraps Silero VAD. Accepts mono float32 frames at 16kHz, emits segment audio when a
    speech burst ends (silence threshold) or hits the max length."""

    def __init__(self, cfg: Config):
        self.cfg = cfg
        log.info("Loading Silero VAD...")
        self.model, _ = torch.hub.load(
            repo_or_dir="snakers4/silero-vad",
            model="silero_vad",
            trust_repo=True,
            verbose=False,
        )
        # Silero VAD wants 512-sample windows at 16k for streaming
        self.window = 512
        self.buf = np.zeros(0, dtype=np.float32)
        self.segment = []  # list of np arrays comprising the current speech segment
        self.silence_run = 0.0  # seconds of trailing silence
        self.speech_run = 0.0  # seconds of speech in the current segment
        self.in_speech = False

        # heartbeat / liveness tracking
        self.peak_rms_since_heartbeat = 0.0
        self.peak_score_since_heartbeat = 0.0
        self.windows_since_heartbeat = 0
        self.speech_windows_since_heartbeat = 0

    def _vad_score(self, window: np.ndarray) -> float:
        with torch.no_grad():
            t = torch.from_numpy(window)
            return float(self.model(t, self.cfg.sample_rate).item())

    def push(self, frame: np.ndarray) -> Optional[np.ndarray]:
        """Push a frame, return a completed segment (np.float32) when one ends, else None."""
        self.buf = np.concatenate([self.buf, frame])
        completed: Optional[np.ndarray] = None

        while len(self.buf) >= self.window:
            window = self.buf[: self.window]
            self.buf = self.buf[self.window :]
            score = self._vad_score(window)
            window_seconds = self.window / self.cfg.sample_rate

            # heartbeat tracking — RMS as a quick "is the mic hearing anything" signal
            rms = float(np.sqrt(np.mean(window * window)))
            self.peak_rms_since_heartbeat = max(self.peak_rms_since_heartbeat, rms)
            self.peak_score_since_heartbeat = max(self.peak_score_since_heartbeat, score)
            self.windows_since_heartbeat += 1
            if score >= self.cfg.vad_threshold:
                self.speech_windows_since_heartbeat += 1

            if score >= self.cfg.vad_threshold:
                self.in_speech = True
                self.silence_run = 0.0
                self.speech_run += window_seconds
                self.segment.append(window)
            else:
                if self.in_speech:
                    # trailing silence — keep collecting briefly so we don't clip the tail
                    self.segment.append(window)
                    self.silence_run += window_seconds
                    if self.silence_run >= self.cfg.silence_seconds:
                        completed = self._flush()

            if self.speech_run >= self.cfg.max_segment_seconds:
                completed = self._flush()

        return completed

    def _flush(self) -> Optional[np.ndarray]:
        if not self.segment or self.speech_run < self.cfg.min_speech_seconds:
            self._reset()
            return None
        seg = np.concatenate(self.segment).astype(np.float32)
        self._reset()
        return seg

    def _reset(self) -> None:
        self.segment = []
        self.silence_run = 0.0
        self.speech_run = 0.0
        self.in_speech = False

    def heartbeat(self) -> dict:
        """Return rolling audio stats since last call and reset counters."""
        windows = self.windows_since_heartbeat
        speech_windows = self.speech_windows_since_heartbeat
        peak_rms = self.peak_rms_since_heartbeat
        peak_score = self.peak_score_since_heartbeat
        # reset
        self.windows_since_heartbeat = 0
        self.speech_windows_since_heartbeat = 0
        self.peak_rms_since_heartbeat = 0.0
        self.peak_score_since_heartbeat = 0.0
        return {
            "windows": windows,
            "speech_pct": (speech_windows / windows * 100.0) if windows else 0.0,
            "peak_rms": peak_rms,
            "peak_rms_db": (20 * np.log10(peak_rms)) if peak_rms > 0 else -120.0,
            "peak_vad_score": peak_score,
        }


# ---------- transcription ----------

class Transcriber:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        log.info("Loading faster-whisper model: %s", cfg.whisper_model)
        self.model = WhisperModel(
            cfg.whisper_model,
            device=cfg.whisper_device,
            compute_type=cfg.whisper_compute_type,
        )

    def transcribe(self, audio: np.ndarray) -> str:
        segments, _info = self.model.transcribe(
            audio,
            language=self.cfg.whisper_language,
            vad_filter=False,  # we already VAD'd
            condition_on_previous_text=False,
            beam_size=1,
        )
        text = " ".join(s.text.strip() for s in segments).strip()
        return text


# ---------- extraction (Ollama) ----------

@dataclass
class ActionItem:
    id: str
    task: str
    context: str
    due_hint: Optional[str]
    confidence: float
    transcript: str
    captured_at: str


class Extractor:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        prompt_path = Path(cfg.extraction_prompt_path)
        if not prompt_path.exists():
            # support running from project root
            alt = Path(__file__).resolve().parent.parent / cfg.extraction_prompt_path
            if alt.exists():
                prompt_path = alt
        self.system_prompt = prompt_path.read_text(encoding="utf-8")
        log.info("Loaded extraction prompt from %s", prompt_path)

    def extract(self, transcript: str) -> list[ActionItem]:
        if not transcript.strip():
            return []
        url = f"{self.cfg.ollama_url}/api/chat"
        payload = {
            "model": self.cfg.ollama_model,
            "stream": False,
            "format": "json",
            "options": {"temperature": 0.1},
            "messages": [
                {"role": "system", "content": self.system_prompt},
                {"role": "user", "content": transcript},
            ],
        }
        try:
            r = requests.post(url, json=payload, timeout=60)
            r.raise_for_status()
        except requests.RequestException as e:
            log.error("Ollama request failed: %s", e)
            return []

        try:
            content = r.json()["message"]["content"]
            data = json.loads(content)
        except (KeyError, ValueError) as e:
            log.error("Bad extraction response: %s", e)
            return []

        items_raw = data.get("items", []) if isinstance(data, dict) else []
        now = datetime.now(timezone.utc).isoformat()
        items: list[ActionItem] = []
        for it in items_raw:
            if not isinstance(it, dict):
                continue
            task = (it.get("task") or "").strip()
            if not task:
                continue
            try:
                conf = float(it.get("confidence", 0.5))
            except (TypeError, ValueError):
                conf = 0.5
            items.append(
                ActionItem(
                    id=str(uuid.uuid4()),
                    task=task,
                    context=(it.get("context") or "").strip(),
                    due_hint=(it.get("due_hint") or None),
                    confidence=max(0.0, min(1.0, conf)),
                    transcript=transcript,
                    captured_at=now,
                )
            )
        return items


# ---------- output: SQLite + Reminders ----------

class Store:
    def __init__(self, cfg: Config):
        self.path = Path(os.path.expanduser(cfg.db_path))
        self.path.parent.mkdir(parents=True, exist_ok=True)
        # check_same_thread=False lets the worker thread reuse the connection;
        # we serialize writes with a lock since the daemon only writes one item at a time.
        self.conn = sqlite3.connect(str(self.path), check_same_thread=False)
        self._lock = threading.Lock()
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY,
                task TEXT NOT NULL,
                context TEXT,
                due_hint TEXT,
                confidence REAL,
                transcript TEXT,
                captured_at TEXT,
                routed_to_reminders INTEGER DEFAULT 0
            )
            """
        )
        self.conn.commit()
        log.info("SQLite store at %s", self.path)

    def save(self, item: ActionItem, routed: bool) -> None:
        with self._lock:
            self.conn.execute(
                "INSERT OR REPLACE INTO items VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    item.id,
                    item.task,
                    item.context,
                    item.due_hint,
                    item.confidence,
                    item.transcript,
                    item.captured_at,
                    1 if routed else 0,
                ),
            )
            self.conn.commit()


class RemindersRouter:
    """Pushes items to macOS Reminders via osascript. No-op on non-mac."""

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.enabled = cfg.write_to_reminders and sys.platform == "darwin"

    def push(self, item: ActionItem) -> bool:
        if not self.enabled:
            return False
        body_parts = [item.context]
        if item.due_hint:
            body_parts.append(f"Due hint: {item.due_hint}")
        body_parts.append(f"Confidence: {item.confidence:.2f}")
        body = "\n".join(p for p in body_parts if p)
        # AppleScript with proper string escaping
        script = f'''
        tell application "Reminders"
          if not (exists list "{_escape(self.cfg.reminders_list_name)}") then
            make new list with properties {{name:"{_escape(self.cfg.reminders_list_name)}"}}
          end if
          tell list "{_escape(self.cfg.reminders_list_name)}"
            make new reminder with properties {{name:"{_escape(item.task)}", body:"{_escape(body)}"}}
          end tell
        end tell
        '''
        try:
            subprocess.run(
                ["osascript", "-e", script],
                check=True,
                capture_output=True,
                text=True,
                timeout=10,
            )
            return True
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
            log.error("Reminders push failed: %s", e)
            return False


def _escape(s: str) -> str:
    return s.replace("\\", "\\\\").replace('"', '\\"')


# ---------- worker thread ----------

def processing_worker(
    cfg: Config,
    seg_queue: "queue.Queue[np.ndarray]",
    transcriber: Transcriber,
    extractor: Extractor,
    store: Store,
    reminders: RemindersRouter,
    stop_event: threading.Event,
) -> None:
    while not stop_event.is_set():
        try:
            seg = seg_queue.get(timeout=0.5)
        except queue.Empty:
            continue
        try:
            t0 = time.time()
            transcript = transcriber.transcribe(seg)
            t_trans = time.time() - t0
            if not transcript:
                log.debug("Empty transcript, skipping.")
                continue
            log.info("Transcribed (%.1fs): %s", t_trans, transcript)

            t1 = time.time()
            items = extractor.extract(transcript)
            t_ext = time.time() - t1
            if items:
                log.info("Extracted %d item(s) in %.1fs.", len(items), t_ext)
            else:
                log.info(
                    "No action items extracted from this segment (%.1fs). "
                    "Edit prompts/extract.txt to loosen rules if expected.",
                    t_ext,
                )

            for item in items:
                routed = reminders.push(item)
                store.save(item, routed)
                marker = "→reminders" if routed else "→db only"
                log.info("  • [%s] %s (conf %.2f)", marker, item.task, item.confidence)
        except Exception:
            log.exception("Worker error; continuing.")


# ---------- main ----------

def list_devices() -> None:
    print(sd.query_devices())


def main() -> None:
    ap = argparse.ArgumentParser(description="Local action-item listener.")
    ap.add_argument("--config", default="config.toml", help="Path to config TOML.")
    ap.add_argument("--list-devices", action="store_true", help="List audio devices and exit.")
    args = ap.parse_args()

    if args.list_devices:
        list_devices()
        return

    cfg = Config.load(Path(args.config))
    setup_logging(cfg.log_level)

    audio_q: "queue.Queue[np.ndarray]" = queue.Queue(maxsize=200)
    seg_q: "queue.Queue[np.ndarray]" = queue.Queue(maxsize=20)

    capture = AudioCapture(cfg, audio_q)
    segmenter = Segmenter(cfg)
    transcriber = Transcriber(cfg)
    extractor = Extractor(cfg)
    store = Store(cfg)
    reminders = RemindersRouter(cfg)

    stop_event = threading.Event()

    def handle_sig(signum, frame):
        log.info("Signal %d received, shutting down...", signum)
        stop_event.set()

    signal.signal(signal.SIGINT, handle_sig)
    signal.signal(signal.SIGTERM, handle_sig)

    worker = threading.Thread(
        target=processing_worker,
        args=(cfg, seg_q, transcriber, extractor, store, reminders, stop_event),
        daemon=True,
    )
    worker.start()

    capture.start()
    log.info("Listener running. Ctrl-C to stop.")

    try:
        last_heartbeat = time.time()
        while not stop_event.is_set():
            try:
                frame = audio_q.get(timeout=0.5)
            except queue.Empty:
                pass
            else:
                seg = segmenter.push(frame)
                if seg is not None:
                    seg_rms = float(np.sqrt(np.mean(seg * seg)))
                    seg_db = (20 * np.log10(seg_rms)) if seg_rms > 0 else -120.0
                    log.info(
                        "Segment closed: %.1fs of speech (peak %.1f dBFS).",
                        len(seg) / cfg.sample_rate,
                        seg_db,
                    )
                    try:
                        seg_q.put_nowait(seg)
                    except queue.Full:
                        log.warning("Segment queue full; dropping segment.")

            # heartbeat — periodic liveness signal even when nothing's happening
            if cfg.heartbeat_seconds > 0:
                now = time.time()
                if now - last_heartbeat >= cfg.heartbeat_seconds:
                    last_heartbeat = now
                    hb = segmenter.heartbeat()
                    if hb["windows"] == 0:
                        log.info("Heartbeat: no audio frames received in last %.0fs.", cfg.heartbeat_seconds)
                    else:
                        log.info(
                            "Heartbeat: %.0fs window — peak %.1f dBFS, peak VAD %.2f, %.1f%% speech "
                            "(threshold %.2f).",
                            cfg.heartbeat_seconds,
                            hb["peak_rms_db"],
                            hb["peak_vad_score"],
                            hb["speech_pct"],
                            cfg.vad_threshold,
                        )
                        if hb["peak_rms_db"] < -75:
                            log.info(
                                "  ↳ No audio detected. Check that the mic is plugged in, "
                                "phantom power is on (if needed), and channel %d is correct.",
                                cfg.channel,
                            )
                        elif hb["peak_vad_score"] < cfg.vad_threshold and hb["peak_rms_db"] > -45:
                            log.info(
                                "  ↳ Audio detected but VAD never tripped. Try lowering "
                                "vad_threshold (currently %.2f).",
                                cfg.vad_threshold,
                            )
    finally:
        capture.stop()
        stop_event.set()
        worker.join(timeout=5)
        log.info("Bye.")


if __name__ == "__main__":
    main()
