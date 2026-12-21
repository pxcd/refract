# Refract

A local media studio for Apple Silicon Macs running macOS 27 or later. Generate supports SDXL single-file checkpoints and weighted LoRAs, plus FLUX.1 Krea Dev, Qwen Image 2512, and Z-Image Turbo on MLX. Enhance restores and upscales stills with SeedVR2. Video restores clips with BasicVSR++, SeedVR2, or SwiftVR and upscales them with RelayVSR. The workspaces share a serial queue.

## Source and personal use

You may clone, build, and run Refract for personal use under the [Refract Personal Use License](LICENSE). Third-party files, runtimes, and models have their own terms. App downloads and pull requests are restricted to maintainers and collaborators.

## Build

Use Xcode’s Swift and Metal Toolchain components on an Apple Silicon Mac. Run these commands from the repository root.

```sh
scripts/runtime.sh
swift test
scripts/package.sh
open build/Refract.app
```

Runtime preparation checks the SHA-256 of the CPython archive and every pinned wheel. Packaging independently verifies the assembled runtime against the locked file tree. If an older local runtime fails verification, run `scripts/runtime.sh --rebuild`. The packaged app carries its own runtime and runs inference offline. Model downloads are explicit network operations. The package script ad-hoc signs the personal build and writes its source and artifact identity to `build/provenance.json`.

**Settings → Runtime version** lists stable MLX-Gen runtimes included in the signed build. The default is 0.40.2. To include the verified 0.40.1 image-runtime rollback, set `REFRACT_ROLLBACK_RUNTIME` to the existing 0.40.1 runtime directory when running `scripts/package.sh`. Refract applies a selection when its queue is idle. SeedVR2 and SwiftVR video restoration use 0.40.2. BasicVSR++ uses the bundled KinoVSR runtime. The CLI uses the bundled defaults.

## Models

Open **Models** to browse the catalog or import a local file. **Your Models** groups downloads and local imports at the top. Use the Generation, Enhancement, and LoRAs filters to narrow the list.

- **Installed** models are downloads managed by Refract. Use **Move to Trash** to remove their files. You can cancel a download to discard its partial files. Choose a storage folder whose contents only your account can change.
- **Linked** models stay in their original location. For inference, Refract prepares a private, verified snapshot of the files its worker can read. APFS normally clones local files without duplicating their data. Models on another volume may require temporary space on the startup disk. Use **Show in Finder** to locate them or **Unlink from Refract** to remove the catalog entry while keeping the files available to other apps.
- Import an SDXL checkpoint or compatible LoRA as a `.safetensors` file. Import a prepared MLX model as a folder matching a supported catalog package. SDXL uses the bundled loader configuration. Previously linked checkpoints with verified configuration fingerprints can retain their prediction type and zero-terminal-SNR defaults. Refract can discover cached Juggernaut XI checkpoints by reference.

| Model | Workflow | Recommended unified memory |
| --- | --- | ---: |
| SDXL and Juggernaut XI | Text-to-image and image-to-image with optional SDXL LoRAs | 32 GB |
| FLUX.1 Krea Dev | Text-to-image | 32 GB |
| Qwen Image 2512 | Text-to-image with an optional negative prompt | 48 GB |
| Z-Image Turbo | Text-to-image | 24 GB |
| SeedVR2 3B, 7B, and 7B Sharp | Image restoration and upscaling | 32 GB |

The catalog compares these recommendations with your Mac’s unified memory. The estimates come from measured runs at 832 × 1216 for generation and 1664 × 2432 for enhancement. The SDXL estimate uses Juggernaut XI as a reference. Larger outputs, different checkpoints, and other apps can change memory needs.

## Generate and Enhance

In **Generate**, choose a model and enter your prompt. With SDXL, use **Advanced → LoRA adapters** to apply imported LoRAs or add a reference image for image-to-image generation. Enable **Enhance after generation** to run SeedVR2 on each result.

In **Enhance**, drop in images or a folder. Choose **1×** to restore at the original output dimensions or choose a higher scale to upscale. Drag the divider to compare the original and enhanced image. For original-size restoration of images up to 256 pixels on the long edge, Refract runs one 2× restoration and downsamples to the original size to reduce changes to faces and lettering.

Open **Job Queue** to track progress, retry an unfinished job, or use **Cancel All Queued Jobs** to remove waiting jobs while the current job finishes. Refract saves originals and enhancements separately. Each has a small JSON receipt for interrupted-job recovery. New recovery receipts omit prompts and filesystem paths. **Save As** exports pixels, and **Include generation settings** adds a separate JSON file with the prompt, exact seed, model identifiers, and sampling settings. Choose PNG, JPEG, or TIFF in Settings.

Open **History** to search past renders by prompt, model, or date. Use a result’s **Use Settings** action, or right-click a generated thumbnail and choose **Use Settings from This Image**, to restore the prompts, exact seed, model, and LoRAs. History remains searchable after clearing the filmstrip. **Manage History → Clear History** hides those entries and keeps the job records. **Erase Finished Generation Jobs** removes the saved recipes and thumbnails for finished jobs from Refract. Previously saved image files, companion files, and exported settings stay on disk. Receipts created by older versions can contain prompts and local paths.

## Command-line automation

Call the packaged executable directly from Terminal or a script. Use `models` to get the IDs of models already registered with Refract, then substitute the appropriate IDs below.

```sh
refract="$PWD/build/Refract.app/Contents/MacOS/Refract"
"$refract" --cli models
"$refract" --cli enhance --model "$enhancer_id" --scale 1 --output ./restored -- ./scans
"$refract" --cli generate --model "$generator_id" --output ./renders \
  --prompt 'A red enamel coffee pot on an oak table' --seed 42 --count 2
"$refract" --cli video --operation restore --model "$seedvr2_id" \
  --input ./source.mp4 --output ./restored.mp4
"$refract" --cli video --operation restore-upscale --scale 2 \
  --input ./source.mp4 --output ./restored-2x.mp4
"$refract" --cli video --operation upscale --scale 4 \
  --input ./source.mp4 --output ./upscaled.mp4
```

These commands run without a window using the bundled worker and a read-only view of the local model catalog. Pass `--catalog-dir` to read a separate `model-index.json`. Image jobs write PNGs and their recovery receipts to the output directory and return a JSON summary. Video jobs take an explicit MP4 output filename and emit JSON Lines with progress and a final result. A cancelled video command exits 130. CLI jobs run separately from the desktop queue and history. Run jobs sequentially when they share the same GPU. Use `--cli --help` for options.

## Video

Open **Video**, select or drop an MP4 or MOV, and choose **Restore**, **Upscale**, or **Restore + Upscale**. Restore defaults to BasicVSR++ 1× with the bundled NTIRE compressed-video `decompress_track1` checkpoint. Choose SeedVR2 3B or SwiftVR in **Restore model** to use a separately installed alternative. **Upscale** runs Apple MetalFX by default at 2× or 4×. RelayVSR BF16 is available for compatible sources. **Restore + Upscale** runs the selected restorer first, then the selected upscaler, and exports one MP4. Choose a new destination, then queue the job. Select a finished job to switch between original and processed playback or reveal the export in Finder. The CLI uses the same model defaults. Pass `--upscale-model ID` to override the upscaler for a combined job.

The video routes accept progressive SDR video with constant frame timing, one video track, and up to one AAC audio track. **Restore** preserves the source pixel aspect ratio. RelayVSR upscaling requires a 1:1 pixel aspect ratio. Imports are capped at 120 seconds, 60 fps, and 1 GiB. SeedVR2 uses dimensions divisible by 16 and checks the available memory before loading the model. RelayVSR fits the output inside 1920×1080 or its portrait equivalent. Refract verifies frame count, timing, dimensions, and audio span before publishing. See [Video qualification](docs/video-qualification.md) for measured results and the codec and model terms.

The Video workspace adds `-restore`, `-upscale`, or `-restore-upscale` to the chosen filename. If the name is taken, it picks the next free numbered filename, such as `Match-upscale (1).mp4`.

MetalFX upscaling fits inside 3840×2160 or 2160×3840. At 2× that allows input up to 1920×1080 or 1080×1920. At 4× it allows up to 960×540 or 540×960. **Restore + Upscale** also applies the selected restoration model's input limits.

## Runtime and licenses

Exports use the model’s sRGB image output and preserve source files. Refract supports images up to 67,108,864 pixels and 65,535 pixels per side. Fit previews decode at display size. Zooming requests the full-resolution image within that budget.

The Swift app calls Diffusers/PyTorch MPS for SDXL and MLX-Gen/MLX for the other generation models and SeedVR2 over a private JSON-lines subprocess. The pinned wheels include their original package notices. See the SDXL configuration license and source information under `Worker/configs`. Juggernaut weights are user-provided. ByteDance publishes the original SeedVR2 3B and 7B weights under Apache-2.0. Model-specific terms apply separately from runtime code. In the pinned OpenCV wheel, FFmpeg reports GPLv3 or later. PyAV also includes codec libraries. A public release needs a redistribution review and the appropriate notices and source provisions.

- [Diffusers single-file loaders](https://huggingface.co/docs/diffusers/main/api/loaders/single_file)
- [MLX-Gen still-image restoration](https://github.com/lpalbou/mlx-gen/blob/main/docs/upscaling.md)
- [RunDiffusion Juggernaut XI](https://huggingface.co/RunDiffusion/Juggernaut-XI-v11)
- [ByteDance SeedVR2](https://github.com/ByteDance-Seed/SeedVR)

## Adding model support

The Swift queue calls `InferenceClient` with an `InferenceRequest`. The app currently injects `WorkerClient`, which sends the request to the bundled Python process. A future native client can implement the same protocol and be selected at the app boundary.

Python routes requests by operation and model variant through `Worker/refract_models/__init__.py`. Register built-in code there. An adapter declares its variants, validates its local model in `prepare`, and returns the configuration identity and a lazy model loader. Its loaded model implements `run(request, progress)` and returns a Pillow image and optional result metadata.

For a curated download, add a matching variant and a pinned file manifest in `ModelCatalog.swift`. Set `checkpointFilename` for a single-file checkpoint. A folder package uses its revision and complete file manifest as its identity. Check supported controls, offline inference, cancellation and any generation-to-enhancement handoff before enabling a new family.

## CI and private releases

GitHub Actions builds and tests pull requests and pushes to `main` on the Apple Silicon Xcode 27 runner. Hardware acceptance tests use separately installed model weights and run locally.

After a passing build on `main`, GitHub Actions saves a restricted draft release whenever `CFBundleShortVersionString` in `Resources/Info.plist` advances. It packages and verifies the ad-hoc-signed app and attaches the ZIP, SHA-256 checksum, and a build receipt with no local paths. Model weights stay in the user’s model library.

A second workflow squash-merges clean, passing PRs from trusted same-repository contributors when all changed paths qualify for automatic merging. Changes to the UI, visual app resources, workflows or other unclassified files remain open for manual review. Version bumps in the bundle metadata are eligible for automatic merging. A successful automated merge dispatches the main build and release workflow.
