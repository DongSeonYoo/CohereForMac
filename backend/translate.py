"""Offline subtitle translation. One JSON request and response per line."""
import argparse
import json
import os
import re
import sys
import threading
import time
from functools import lru_cache

from huggingface_hub import snapshot_download
from mlx_lm import generate, load

TARGETS = {
    "ja": "Japanese", "ko": "Korean", "en": "English",
    "zh-Hans": "Simplified Chinese", "es": "Spanish",
    "fr": "French", "de": "German",
}


def _start_parent_watchdog(parent_pid: int) -> None:
    if parent_pid <= 0:
        return

    def _watch() -> None:
        while True:
            time.sleep(2.0)
            if os.getppid() != parent_pid:
                os._exit(0)
            try:
                os.kill(parent_pid, 0)
            except OSError:
                os._exit(0)

    threading.Thread(target=_watch, daemon=True).start()


def main():
    parser = argparse.ArgumentParser(description="Offline subtitle translation worker")
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--parent-pid", type=int, default=0)
    args = parser.parse_args()

    _start_parent_watchdog(args.parent_pid)

    # Reserve original stdout exclusively for JSON-line responses so library logs cannot corrupt it.
    protocol_out = sys.stdout
    if not args.install:
        sys.stdout = sys.stderr

    path = snapshot_download(
        "mlx-community/Hy-MT2-7B-4bit",
        revision="9b7204bdb161490a8ce49ce607c1310cc3fd03ad",
        allow_patterns=["*.safetensors", "*.json", "*.jinja", "*.model"],
        local_files_only=not args.install,
    )
    model, tokenizer = load(path)
    if args.install:
        return

    # Rolling captions repeat complete sentences while the last one grows.
    @lru_cache(maxsize=16)
    def translate_sentence(target, text):
        instruction = (
            f"Translate the following text into {TARGETS[target]}. "
            "Note that you should only output the translated result without any additional explanation:\n\n"
        )
        prompt = tokenizer.apply_chat_template(
            [{"role": "user", "content": instruction + text}],
            add_generation_prompt=True, tokenize=False,
        )
        return generate(model, tokenizer, prompt=prompt, max_tokens=256, verbose=False).strip()

    translate_sentence("ko", "こんにちは。")
    for line in sys.stdin:
        translated = ""
        try:
            source, target, text = json.loads(line)
            if target in TARGETS and isinstance(text, str) and text.strip():
                parts = re.split(r"(?<=[。！？!?])(?![。！？!?])|(?<=\.)\s+", text.strip())
                sentences = [s.strip() for s in parts if s.strip()]
                if source == "ja" and len(sentences) > 1 and re.fullmatch(r"[ぁ-んァ-ヶ]", sentences[-1]):
                    sentences.pop()
                translated = " ".join(translate_sentence(target, s) for s in sentences)
        except Exception as exc:
            print(f"[translate] error: {exc}", file=sys.stderr, flush=True)
        print(json.dumps(translated, ensure_ascii=False), file=protocol_out, flush=True)


if __name__ == "__main__":
    main()
