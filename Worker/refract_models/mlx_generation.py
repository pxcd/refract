"""Text-to-image and instruction editing from verified local MLX packages."""

from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

from .image_input import input_image

KLEIN = "flux2-klein-9b"
QWEN_EDIT = "qwen-image-edit-2511"


class MLXGeneration:
    operation = "generate"
    model_names = {
        "flux1-krea-dev": "krea-dev",
        KLEIN: "black-forest-labs/FLUX.2-klein-9B",
        "qwen-image-2512": "Qwen/Qwen-Image-2512",
        QWEN_EDIT: "Qwen/Qwen-Image-Edit-2511",
        "z-image-turbo": "z-image-turbo",
    }
    variants = tuple(model_names)

    @classmethod
    def prepare(cls, path, request):
        if not path.is_dir():
            raise ValueError("MLX generation requires a complete model package folder")
        variant = request["modelVariant"]
        editing = bool(request.get("inputPath"))
        if request.get("loras") or (editing and variant not in (KLEIN, QWEN_EDIT)):
            raise ValueError("Unsupported reference image or LoRA for this MLX route")
        if variant == QWEN_EDIT and not editing:
            raise ValueError("Qwen Image Edit 2511 requires a source image")
        width, height = request["width"], request["height"]
        if any(edge < 64 or edge % 16 for edge in (width, height)):
            raise ValueError("Enter dimensions of at least 64 pixels, in multiples of 16")
        return (cls.model_names[variant], editing), partial(cls, path, variant, editing)

    def __init__(self, path, variant, editing):
        from mlxgen import load_generation_model
        from mflux.models.common.config.config import Config

        Config.set_progress_enabled(False)

        if variant == "flux1-krea-dev":
            from mflux.models.common.config import ModelConfig
            from mflux.models.flux.variants.txt2img.flux import Flux1

            # The unified API excludes FLUX.1, which has a dedicated runtime in the same package.
            self.model = Flux1(model_path=str(path), model_config=ModelConfig.krea_dev())
        else:
            self.model = load_generation_model(
                model=self.model_names[variant], model_path=str(path),
                task="image-to-image" if editing else "text-to-image",
                image_count=int(editing), i2i_mode="edit" if editing else "auto",
            ).model

    def run(self, request, progress):
        from PIL import Image

        def report(event):
            if event.phase == "denoise" and event.total_steps:
                progress(f"Denoising {event.step}/{event.total_steps}", event.step_progress)

        options = {}
        if request["modelVariant"] != "z-image-turbo":
            options["guidance"] = request["guidance"]
        if request["modelVariant"] in ("qwen-image-2512", QWEN_EDIT):
            options["negative_prompt"] = request.get("negativePrompt") or None

        unsubscribe = self.model.callbacks.subscribe_progress(report)
        try:
            options.update(
                seed=request["seed"], prompt=request["prompt"],
                width=request["width"], height=request["height"],
                num_inference_steps=request["steps"],
            )
            if request.get("inputPath"):
                with TemporaryDirectory(dir=Path(request["outputPath"]).parent) as directory:
                    source = Path(directory) / "source.png"
                    input_image(request["inputPath"]).save(source, icc_profile=None, exif=b"")
                    image = self.model.generate_image(
                        image_paths=[str(source)], canvas_policy="exact-resize", **options,
                    )
            else:
                image = self.model.generate_image(**options)
        finally:
            unsubscribe()
        if not isinstance(image, Image.Image):
            image = image.image
        return image.convert("RGB"), {}
