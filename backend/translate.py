"""Offline subtitle translation. One JSON request and response per line."""
import json
import re
import sys
from functools import lru_cache

from huggingface_hub import snapshot_download
from mlx_lm import generate, load

TARGETS = {
    "ja": "Japanese", "ko": "Korean", "en": "English",
    "zh-Hans": "Simplified Chinese", "es": "Spanish",
    "fr": "French", "de": "German",
}


def main():
    install = "--install" in sys.argv
    path = snapshot_download(
        "mlx-community/Hy-MT2-7B-4bit",
        revision="9b7204bdb161490a8ce49ce607c1310cc3fd03ad",
        allow_patterns=["*.safetensors", "*.json", "*.jinja", "*.model"],
        local_files_only=not install,
    )
    model, tokenizer = load(path)
    if install:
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
        source, target, text = json.loads(line)
        parts = re.split(r"(?<=[。！？!?])(?![。！？!?])|(?<=\.)\s+", text.strip())
        sentences = [s.strip() for s in parts if s.strip()]
        if source == "ja" and len(sentences) > 1 and re.fullmatch(r"[ぁ-んァ-ヶ]", sentences[-1]):
            sentences.pop()
        translated = " ".join(translate_sentence(target, s) for s in sentences)
        print(json.dumps(translated, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
