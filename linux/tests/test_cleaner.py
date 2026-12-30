import unittest

from flockerwhisper.core.cleaner import TranscriptTextCleaner


class TranscriptTextCleanerTests(unittest.TestCase):
    def test_removes_whisper_noise_tokens_and_collapses_whitespace(self) -> None:
        raw = "  [BLANK_AUDIO]  Hello   world <|endoftext|> (music)  \n  from Linux!  [SILENCE] "
        self.assertEqual(TranscriptTextCleaner.clean(raw), "Hello world from Linux!")

    def test_blank_only_becomes_empty(self) -> None:
        self.assertEqual(TranscriptTextCleaner.clean("[BLANK_AUDIO] (silence) <|en|>"), "")


if __name__ == "__main__":
    unittest.main()
