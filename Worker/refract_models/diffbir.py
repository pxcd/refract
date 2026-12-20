"""Offline DiffBIR v2.1 still-image restoration over PyTorch MPS."""

from functools import partial
from pathlib import Path

from .image_input import input_image


class DiffBIR:
    operation = "enhance"
    variants = ("diffbir-v2.1",)

    @classmethod
    def prepare(cls, path, request):
        if not path.is_dir() or not request.get("inputPath"):
            raise ValueError("DiffBIR requires a verified model folder and a source image")
        return None, partial(cls, path)

    def __init__(self, package):
        import torch
        import yaml

        from ._diffbir.model import ControlLDM, Diffusion, SwinIR

        if not torch.backends.mps.is_available():
            raise RuntimeError("Apple Metal (MPS) is unavailable to DiffBIR")
        configs = Path(__file__).with_name("_diffbir") / "configs"

        def parameters(name):
            with (configs / name).open() as stream:
                return yaml.safe_load(stream)["params"]

        self.cleaner = SwinIR(**parameters("swinir.yaml"))
        self.cleaner.load_state_dict(self._weights(package / "realesrgan_s4_swinir_100k.pth"))
        self.cleaner.eval().to("mps")
        self.model = ControlLDM(**parameters("cldm.yaml"))
        _, missing = self.model.load_pretrained_sd(self._weights(package / "sd2.1-base-zsnr-laionaes5.ckpt"))
        if missing:
            raise ValueError(f"DiffBIR base checkpoint is missing required tensors: {sorted(missing)}")
        self.model.load_controlnet_from_ckpt(self._weights(package / "DiffBIR_v2.1.pt"))
        self.model.eval().to("mps")
        self.diffusion = Diffusion(**parameters("diffusion_v2.1.yaml"))

    @staticmethod
    def _weights(path):
        import torch

        # Swift has already verified the exact catalog digest. Never enable arbitrary pickle objects.
        weights = torch.load(path, map_location="cpu", weights_only=True)
        if "state_dict" in weights:
            weights = weights["state_dict"]
        return {name.removeprefix("module."): tensor for name, tensor in weights.items()}

    def run(self, request, progress):
        import numpy as np
        import torch
        from PIL import Image
        from torch.nn import functional as F

        from ._diffbir.sampler.spaced_sampler import SpacedSampler
        from ._diffbir.utils.common import make_tiled_fn, wavelet_reconstruction

        target = (request["width"], request["height"])
        source = input_image(request["inputPath"])
        # Limit the untiled VAE working canvas. Small outputs still get a full restoration pass.
        scale = max(512 / max(target), min(1, 1024 / max(target)))
        width, height = (max(1, round(edge * scale)) for edge in target)
        image = source.resize((width, height), Image.Resampling.BICUBIC)
        pixels = torch.from_numpy(np.asarray(image).copy()).to("mps", dtype=torch.float32)
        pixels = pixels.permute(2, 0, 1).unsqueeze(0).contiguous().div_(255)
        padded_width = max(512, ((width + 63) // 64) * 64)
        padded_height = max(512, ((height + 63) // 64) * 64)
        pixels = F.pad(pixels, (0, padded_width - width, 0, padded_height - height), mode="replicate")

        torch.manual_seed(int(request["seed"]))
        torch.mps.manual_seed(int(request["seed"]))
        steps = 20
        with torch.inference_mode():
            progress("Cleaning source image")
            cleaner = make_tiled_fn(self.cleaner, size=512, stride=256, progress=False)
            clean = cleaner(pixels).clamp(0, 1)
            progress("Encoding restoration")
            condition = self.model.prepare_condition(clean, [""])
            negative = dict(c_img=condition["c_img"], c_txt=self.model.clip.encode(
                ["low quality, blurry, low-resolution, noisy, unsharp, weird textures"]
            ))
            sampler = SpacedSampler(self.diffusion.betas, self.diffusion.parameterization, False)
            latents = sampler.sample(
                model=self.model, device="mps", steps=steps, x_size=tuple(condition["c_img"].shape),
                cond=condition, uncond=negative, cfg_scale=4.0, tiled=max(padded_width, padded_height) > 512,
                tile_size=64, tile_stride=32,
                progress=lambda step, total: progress(f"Restoring {step}/{total}", (step - 1) / (total + 1)),
            )
            progress("Decoding restored image", steps / (steps + 1))
            restored = wavelet_reconstruction((self.model.vae_decode(latents) + 1) / 2, clean)
            if not torch.isfinite(restored).all().item():
                raise RuntimeError("DiffBIR returned non-finite pixels")
            pixels = restored[0, :, :height, :width].permute(1, 2, 0)
            result = Image.fromarray(pixels.mul(255).round().clamp(0, 255).byte().cpu().numpy())
        if result.size != target:
            result = result.resize(target, Image.Resampling.LANCZOS)
        return result, {"processingWidth": width, "processingHeight": height}
