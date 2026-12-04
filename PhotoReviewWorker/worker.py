"""Photo Review's SSH stdio worker. Model weights are fetched only on prepare."""
import base64
import gc
import io
import json
import math
import os
import sys

os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
MAX_LINE = 4 * 1024 * 1024
GOOGLE = ("google/siglip2-base-patch16-384", "f775b65a79762255128c981547af89addcfe0f88")
QWEN = ("Qwen/Qwen3-VL-Reranker-2B", "4bd860ac4f15ad1897a214615cccc700f8f71818")


class Models:
    def __init__(self):
        self.selected = None
        self.network = self.processor = self.template = None

    def device(self):
        import torch
        if not torch.cuda.is_available():
            raise ValueError("CUDA is unavailable. Check the NVIDIA driver and the CUDA build of PyTorch.")
        # Run a CUDA kernel as well as enumerating the card.
        torch.ones(1, device="cuda").sum().item()
        return torch.cuda.get_device_name(0)

    def prepare(self, choice):
        import torch
        if choice not in ("siglip", "qwen"):
            raise ValueError("Unknown model")
        if self.selected == choice:
            return
        self.selected = self.network = self.processor = self.template = None
        gc.collect()
        torch.cuda.empty_cache()
        if choice == "siglip":
            from transformers import SiglipModel
            name, revision = GOOGLE
            # Keep only the vision tower. Text search uses the Mac's paired encoder.
            model = SiglipModel.from_pretrained(name, revision=revision, use_safetensors=True)
            self.network = model.vision_model.eval().to(device="cuda", dtype=torch.float32)
        else:
            from huggingface_hub import hf_hub_download
            from transformers import AutoProcessor, Qwen3VLForConditionalGeneration
            from pathlib import Path
            name, revision = QWEN
            template = hf_hub_download(name, "additional_chat_templates/reranker.jinja", revision=revision)
            self.template = Path(template).read_text(encoding="utf-8")
            self.processor = AutoProcessor.from_pretrained(name, revision=revision)
            self.network = Qwen3VLForConditionalGeneration.from_pretrained(
                name, revision=revision, dtype=torch.bfloat16, use_safetensors=True
            ).eval().to("cuda")
        # Verify this exact model can do an inference on the PC before reporting ready.
        from PIL import Image
        buffer = io.BytesIO()
        Image.new("RGB", (384, 384), "white").save(buffer, format="JPEG")
        self.infer(choice, buffer.getvalue(), "a white square")
        self.selected = choice

    @staticmethod
    def preview(photo):
        from PIL import Image
        with Image.open(io.BytesIO(photo), formats=["JPEG"]) as source:
            if max(source.size) > 1024 or min(source.size) <= 0:
                raise ValueError("Unexpected preview dimensions")
            return source.convert("RGB")

    def embeddings(self, photos):
        import torch
        import numpy as np
        images = [self.preview(photo) for photo in photos]
        if any(image.size != (384, 384) for image in images):
            raise ValueError("Expected 384-pixel square previews")
        pixels = torch.from_numpy(np.stack(images)).permute(0, 3, 1, 2)
        with torch.inference_mode():
            pixels = pixels.to(device="cuda", dtype=torch.float32) / 127.5 - 1
            output = self.network(pixel_values=pixels).pooler_output
            vectors = torch.nn.functional.normalize(output, dim=-1).float().cpu().tolist()
        if any(len(v) != 768 or not all(map(math.isfinite, v)) for v in vectors):
            raise ValueError("Invalid image embedding")
        return vectors

    def infer(self, choice, photo, phrase):
        import torch
        if choice == "siglip":
            return {"vector": self.embeddings([photo])[0]}
        image = self.preview(photo)
        with torch.inference_mode():
            if not isinstance(phrase, str) or not 0 < len(phrase) <= 2000:
                raise ValueError("Enter a query of up to 2,000 characters")
            messages = [{"role": "query", "content": phrase},
                        {"role": "document", "content": [{"type": "image"}]}]
            prompt = self.processor.apply_chat_template(messages, chat_template=self.template,
                                                        tokenize=False, add_generation_prompt=True)
            inputs = self.processor(text=[prompt], images=[image], return_tensors="pt").to("cuda")
            logits = self.network(**inputs, logits_to_keep=1, use_cache=False).logits[0, -1].float()
            vocab = self.processor.tokenizer.get_vocab()
            score = torch.sigmoid(logits[vocab["yes"]] - logits[vocab["no"]]).item()
            if not math.isfinite(score):
                raise ValueError("Invalid relevance score")
            return {"score": score}


def dispatch(models, request):
    op = request["op"]
    if op == "hello":
        return {"version": 2, "device": models.device()}
    if op == "probe":
        return {"bytes": len(base64.b64decode(request["payload"], validate=True))}
    choice = request["model"]
    if op == "prepare":
        models.prepare(choice)
        return {"model": choice}
    if op == "embed" and choice == models.selected == "siglip":
        previews = request["images"]
        if not isinstance(previews, list) or not 1 <= len(previews) <= 8:
            raise ValueError("Expected 1 to 8 previews")
        return {"vectors": models.embeddings([base64.b64decode(p, validate=True) for p in previews])}
    if op != "infer" or choice != models.selected or choice not in ("siglip", "qwen"):
        raise ValueError("Prepare the selected model first")
    blob = base64.b64decode(request["payload"], validate=True)
    return models.infer(choice, blob, request.get("phrase"))


def serve(models, reader, writer):
    while line := reader.readline(MAX_LINE + 1):
        if len(line) > MAX_LINE or not line.endswith(b"\n"):
            return
        try:
            response = dispatch(models, json.loads(line))
        except Exception as error:
            response = {"error": str(error)[:1500] or type(error).__name__}
        writer.write(json.dumps(response, allow_nan=False).encode() + b"\n")
        writer.flush()


if __name__ == "__main__":
    # Reserve stdout for replies, even if a model library prints a diagnostic.
    wire = sys.stdout.buffer
    sys.stdout = sys.stderr
    serve(Models(), sys.stdin.buffer, wire)
