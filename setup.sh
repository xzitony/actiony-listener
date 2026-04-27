#!/usr/bin/env bash
# setup.sh — first-run setup for the listener daemon on Apple Silicon.
set -euo pipefail

cd "$(dirname "$0")"

echo "==> Checking for Homebrew..."
if ! command -v brew >/dev/null 2>&1; then
  echo "Homebrew not found. Install from https://brew.sh first."
  exit 1
fi

echo "==> Installing portaudio (sounddevice dependency)..."
brew list portaudio >/dev/null 2>&1 || brew install portaudio

echo "==> Installing Ollama..."
if ! command -v ollama >/dev/null 2>&1; then
  brew install ollama
fi

echo "==> Starting Ollama service (background)..."
brew services start ollama 2>/dev/null || true
# Give it a moment to come up
sleep 2

echo "==> Pulling Qwen 2.5 14B (this will take a while the first time)..."
ollama pull qwen2.5:14b

echo "==> Creating Python virtualenv..."
if [ ! -d ".venv" ]; then
  python3 -m venv .venv
fi
# shellcheck disable=SC1091
source .venv/bin/activate

echo "==> Installing Python dependencies..."
pip install --upgrade pip
pip install -r requirements.txt

echo
echo "Setup complete."
echo
echo "Next steps:"
echo "  1. List your audio devices to confirm the UMC404HD shows up:"
echo "     source .venv/bin/activate && python src/listener.py --list-devices"
echo
echo "  2. Run the listener:"
echo "     python src/listener.py --config config.toml"
echo
echo "  3. The first run will download the Whisper model (~3GB for large-v3)."
