"""Host-side regression tests; no Blender process or media encoder is launched."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import expanded_v36_blender_review as review


class FinalReceiptRecoveryTests(unittest.TestCase):
    def test_recover_valid_promoted_final_without_reencoding(self):
        with tempfile.TemporaryDirectory(prefix="flashlights-render-test-") as directory:
            job = Path(directory)
            final = job / review.FINAL_NAME
            final.write_bytes(b"owned validated video stub")
            blend = job / "source.blend"
            blend.write_bytes(b"unchanged source")
            args = type("Args", (), {"blend": str(blend)})()
            contract = {"id": "test-contract", "blendSha256": review.sha(blend), "audioSha256": "exact-wave"}
            proof = {"sha256": review.sha(final), "probe": {"streams": [{"codec_type": "audio", "duration": "0.200000"}]}}
            with patch.object(review, "initialize", return_value=({"frameCount": 2, "durationSeconds": 0.2}, job, contract)), \
                    patch.object(review, "validate_video", return_value=proof) as validate, \
                    patch.object(review, "run") as encoder:
                review.finalize(args)
            validate.assert_called_once_with(final, 2, audio=True)
            encoder.assert_not_called()
            receipt = json.loads((job / "audit" / "final-validation.json").read_text())
            self.assertTrue(receipt["recoveredUnreceiptedFinal"])
            self.assertTrue(receipt["originalSceneUnchanged"])
            self.assertEqual(final.read_bytes(), b"owned validated video stub")

    def test_completed_receipt_resumes_without_work(self):
        with tempfile.TemporaryDirectory(prefix="flashlights-render-test-") as directory:
            job = Path(directory)
            final, blend = job / review.FINAL_NAME, job / "source.blend"
            final.write_bytes(b"complete")
            blend.write_bytes(b"source")
            contract = {"id": "test-contract", "blendSha256": review.sha(blend)}
            review.write_json(job / "audit" / "final-validation.json", {"contractId": contract["id"], "sha256": review.sha(final)})
            args = type("Args", (), {"blend": str(blend)})()
            with patch.object(review, "initialize", return_value=({}, job, contract)), \
                    patch.object(review, "validate_video") as validate:
                review.finalize(args)
            validate.assert_not_called()

    def test_corrupt_existing_frame_is_retained_for_inspection(self):
        with tempfile.TemporaryDirectory(prefix="flashlights-render-test-") as directory:
            frame = Path(directory) / "tick_000001.exr"
            frame.write_bytes(b"incomplete")
            with patch.object(review, "probe", return_value={"streams": [{"codec_type": "video", "width": 12}]}):
                self.assertFalse(review.usable_frame(frame))
            self.assertFalse(frame.exists())
            retained = list(Path(directory).glob("tick_000001.exr.interrupted-*"))
            self.assertEqual(len(retained), 1)
            self.assertEqual(retained[0].read_bytes(), b"incomplete")


if __name__ == "__main__":
    unittest.main()
