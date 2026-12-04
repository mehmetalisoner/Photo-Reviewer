"""Real stdio protocol with deterministic inference for Mac integration tests."""
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "PhotoReviewWorker"))
from worker import serve


class FixtureModels:
    selected = None
    counter = 0

    def device(self):
        return "Test GPU"

    def prepare(self, model):
        assert model in ("siglip", "qwen")
        self.selected = model

    def embeddings(self, photos):
        return [self.infer("siglip", photo, None)["vector"] for photo in photos]

    def infer(self, model, preview, phrase):
        assert preview.startswith(b"\xff\xd8") and preview.endswith(b"\xff\xd9")
        if model == "siglip":
            assert phrase is None
            return {"vector": [1.0] + [0.0] * 767}
        assert isinstance(phrase, str) and phrase
        self.counter += 1
        return {"score": self.counter / 100}


serve(FixtureModels(), sys.stdin.buffer, sys.stdout.buffer)
