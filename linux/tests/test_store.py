from pathlib import Path
import tempfile
import unittest

from flockerwhisper.core.store import TranscriptStore


class TranscriptStoreTests(unittest.TestCase):
    def test_add_persist_search_delete_and_cap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "history.json"
            store = TranscriptStore(storage_path=path, max_items=3)

            self.assertIsNone(store.add("[BLANK_AUDIO]", 1.0, "base.en"))
            a = store.add("First transcript", 1.2, "base.en")
            b = store.add("Second hello world", 2.3, "large-v3-turbo-q5_0")
            c = store.add("Third note", 0.8, "base.en")
            d = store.add("Fourth item", 1.5, "base.en")

            assert a and b and c and d
            self.assertEqual(len(store.items), 3)
            self.assertEqual(store.items[0].text, "Fourth item")
            self.assertEqual(len(store.filtered("HELLO")), 1)

            # Reload from disk
            reloaded = TranscriptStore(storage_path=path, max_items=3)
            self.assertEqual([i.text for i in reloaded.items], ["Fourth item", "Third note", "Second hello world"])

            reloaded.delete(b.id)
            self.assertEqual(len(reloaded.items), 2)
            reloaded.clear_all()
            self.assertEqual(len(reloaded.items), 0)


if __name__ == "__main__":
    unittest.main()
