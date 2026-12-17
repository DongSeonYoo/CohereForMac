import unittest
from types import SimpleNamespace

import numpy as np

from transcriber import SAMPLE_RATE, CohereStreamingTranscriber


class CaptionTests(unittest.TestCase):
    def setUp(self):
        self.stream = CohereStreamingTranscriber()

    def feed(self, seconds, text, words):
        timed = [{"word": word, "end": i} for i, word in enumerate(words, 1)]
        result = SimpleNamespace(text=text, segments=[{"words": timed}])
        self.stream.model = SimpleNamespace(generate=lambda *a, **kw: result)
        return self.stream.push_audio(np.ones(seconds * SAMPLE_RATE, dtype=np.float32))

    def test_live_caption_preserves_missing_word_and_punctuation(self):
        self.feed(1, "本当?傘を", ["本当", "を"])
        update = self.feed(1, "本当?傘を持って。", ["本当", "を", "持って"])
        self.assertEqual((update.stable, update.interim), ("本当?傘を", "持って。"))

    def test_sentence_cut_preserves_all_text_and_audio_tail(self):
        update = self.feed(10, "傘を持った?持ったよ。次は", ["を", "持った", "持った", "よ", "次は"])
        self.assertEqual((update.finalized_append, update.interim), ("傘を持った?持ったよ。", "次は"))
        self.assertEqual(self.stream._active_samples, 6 * SAMPLE_RATE)

    def test_english_caption_uses_original_spacing(self):
        self.feed(1, "Wait, are", ["Wait", "are"])
        update = self.feed(1, "Wait, are you sure?", ["Wait", "are", "you", "sure"])
        self.assertEqual(update.stable + update.interim, "Wait, are you sure?")

    def test_ambiguous_audio_cut_flushes_at_hard_limit(self):
        update = self.feed(14, "はい。はい。はい。はい。", ["はい", "はい", "はい"])
        self.assertEqual(update.finalized_append, "はい。はい。はい。はい。")
        self.assertFalse(self.stream.is_in_speech)

    def test_empty_result_preserves_previous_caption_and_untranscribed_tail(self):
        self.feed(13, "雨が降る。", [])
        update = self.feed(1, "", [])
        self.assertEqual(update.finalized_append, "雨が降る。")
        self.assertEqual(self.stream._active_samples, SAMPLE_RATE)
