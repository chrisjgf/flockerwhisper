import unittest

from flockerwhisper.core.auto_paste import AutoPasteResult, AutoPasteService
from flockerwhisper.core.models import PasteShortcut


class AutoPasteServiceTests(unittest.TestCase):
    def test_returns_permission_required_when_unauthorized(self) -> None:
        posted: list[PasteShortcut] = []
        svc = AutoPasteService(
            key_poster=lambda sc: (posted.append(sc) or True),
            permission_checker=lambda: False,
            permission_requester=lambda: False,
        )
        res = svc.paste(PasteShortcut.SHIFT_INSERT, prompt_if_untrusted=True, settle_delay_sec=0.0)
        self.assertEqual(res, AutoPasteResult.PERMISSION_REQUIRED)
        self.assertEqual(posted, [])

    def test_pastes_when_authorized(self) -> None:
        posted: list[PasteShortcut] = []
        svc = AutoPasteService(
            key_poster=lambda sc: (posted.append(sc) or True),
            permission_checker=lambda: True,
        )
        res = svc.paste(PasteShortcut.CTRL_SHIFT_V, settle_delay_sec=0.0)
        self.assertEqual(res, AutoPasteResult.PASTED)
        self.assertEqual(posted, [PasteShortcut.CTRL_SHIFT_V])


if __name__ == "__main__":
    unittest.main()
