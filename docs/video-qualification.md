# Local video qualification

Qualification host was Synapse, an Apple M5 Pro MacBook Pro with 48 GB of unified memory on macOS 27.3. The measurements below apply to the listed inputs and model revisions. Peak process footprint includes unified allocations charged to the process. MLX peak is a separate allocator metric.

## Runtimes and models

| Component | Qualified build |
| --- | --- |
| Python worker | CPython 3.12.16, MLX-Gen 0.40.2, MLX and MLX Metal 0.32.5, PyAV 19.0.2 |
| BasicVSR++ video | KinoVSR `c081ce572fd301fb628d830f4ac6984c3a424d84`, CPython 3.15.3, MLX 0.33.0, NTIRE `decompress_track1` at 1× |
| SeedVR2 video | Existing Refract 3B Q8/BF16 package from `AbstractFramework/seedvr2-3b-8bit` at `6e6b162d1e96c873ad93645508bbc4636814c0c7` |
| RelayVSR native helper | `xocialize/mlx-relayvsr-swift` at `03272615ed20cd39fb73c3c5be71f8cf60b910f3`, MLX Swift 0.33.1 |
| RelayVSR weights | `mlx-community/RelayVSR-bf16` at `346abf743036873e6611b4a64c39af626b9a6ca0`, BF16 generator with the upstream FP16 decoder execution path |

Two clean runtime provisions produced the same tree digest, `4b0fd4858f656cf417f0d939827b3ebee771774f276057a4d533561794b6dff2`. The original Python, MLX, Metal, and remaining wheel pins stayed in place. The runtime passed dependency resolution and the arm64 deployment-target audit. The existing image worker produced correctly sized PNGs with SDXL and each installed-format SeedVR2 variant, including the custom flat 7B Sharp INT8 layout.

MLX-Gen 0.40.2 evaluates causal VAE convolutions in smaller units and retains only the causal frames needed by the next slice. The planner accounts for VAE use before loading a model. Upstream's 7.03 GB figure covers working memory for a 17-frame 640×352 benchmark on a different host. Its corresponding process footprint was 21.4 GB. [MLX-Gen video memory documentation](https://www.lpalbou.info/mlx-gen/seedvr2-video-memory/)

## Short-clip baseline

Both routes received the same compressed 17-frame 320×192 clip at 24 fps, with a 48 kHz AAC tone. Their native scales produce different output dimensions.

| Route | Output | Processing | Average | MLX peak | Process peak | Baseline MP4 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| SeedVR2 3B, MLX-Gen 0.40.2 | 320×192 H.264 | 10.97 s | 1.55 fps | 6.64 GB | 14.25 GB | 46,468 bytes |
| RelayVSR BF16 | 1280×768 HEVC | 16.41 s | 1.04 fps | 12.19 GB | 13.34 GB | 515,611 bytes before audio remux |

The SeedVR2 constructor returned in 0.064 s, with deferred weight materialization included in processing. RelayVSR registration took less than 1 ms and paged the weights in 0.6 s. Its reported processing time includes model load and decode/encode. Both final streams kept 17 frames at 24 fps and the AAC track spanning 0.708333 s.

The 0.40.1 SeedVR2 temporal API reached its safety limit on the same 17-frame input before producing a result. It reported 16.90 GB at its guarded MLX check against a 7.68 GB budget and peaked at 21.42 GB process footprint. The 0.40.2 run finished within the guard. The earlier abort limits the comparison to admission and memory.

## Packaged CLI checks

These elapsed times include source and model verification, inference, audio remux, and export. Each successful output retained the source frame count, 24 fps timing, and AAC audio. Packet hashes matched the source audio on both short baseline exports.

| Fixture | Route | Output | Frames | Elapsed | Frames/s | MP4 bytes |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| 320×180 moving patterns | RelayVSR | 1280×720 | 17 | 15.70 s | 1.08 | 494,690 |
| 480×270 moving patterns | RelayVSR | 1920×1080 | 17 | 23.62 s | 0.72 | 800,447 |
| 320×192 portrait pan and cut | SeedVR2 | 320×192 | 97 | 33.87 s | 2.86 | 254,445 |
| 320×192 portrait pan and cut | RelayVSR | 1280×768 | 97 | 33.20 s | 2.92 | 3,103,822 |

SeedVR2 refused source-size 1280×720 before loading weights. The planner estimated 31.7 GB of working memory against the 11.2 GB budget available during the test. Source-size 720p restoration remains unqualified on Synapse.

The combined restore-and-upscale workflow completed with both scales on the 17-frame 320×192 baseline. The 2× job exported 640×384 and the 4× job exported 1280×768. Both retained 24 fps, the 0.708333 s duration, and identical AAC packet hashes. Both scales use RelayVSR's same native 4× computation before any downsampling, so the 480×270 or 270×480 source envelope applies to both. The combined job also inherits SeedVR2's requirement for source dimensions divisible by 16.

The portrait fixture pans across a public-domain NASA photograph and adds a framing cut, scrolling lettering, H.264 compression, and noise. Four frame samples around the cut showed RelayVSR keeping the lettering and main facial features, with some residual softness. SeedVR2 reduced visible grain and sharpened features, but altered small characters in the lettering. The visual sample covers four frames over the cut in one 97-frame fixture. [scikit-image portrait provenance](https://scikit-image.org/docs/stable/api/skimage.data.html#skimage.data.astronaut)

A separate SeedVR2 test forced 49-frame chunks with 16-frame overlaps within the safe planner. It restored all 97 frames in 43.68 seconds and peaked at 14.29 GB process footprint. Sampled inter-frame luminance changes near the overlap edges were comparable to the normal plan. The deliberate scene cut produced the largest change among those samples.

Refract uses the whole planned chunk when MLX-Gen can finish the clip in one pass. For split clips, it compares MLX-Gen's estimated working sets within the planner's supported range and selects the lowest-memory chunk. The planner rechecks the chosen size and the inference checks still enforce the live budget.

Interrupting either route during its inference phase returned a cancelled result and exit 130. Malformed MP4 input, VFR input, and display rotation were refused. Failed or cancelled CLI jobs left the source intact and produced no MP4 or recovery receipt.

## Admission and output

The workspace accepts local SDR MP4 and MOV with constant frame timing starting at zero, progressive frames, and zero or one AAC audio track. Restore only preserves the source pixel aspect ratio. Upscaling currently requires square pixels. The workspace rejects rotated, interlaced, variable-rate, HDR, oversized, and incompatible audio sources. The input limit is 1 GiB, 120 seconds, and 60 fps. SeedVR2 restores at source resolution subject to the live memory planner, a ceiling of 921,600 pixels per frame, and dimensions divisible by 16. RelayVSR applies native 4× within a 1920×1080 rectangle or its portrait equivalent. 4K remains outside the qualified envelope.

Video and weights are handled in private scratch directories. Video subprocesses run with network access denied and a 1 GiB per-file limit. Both paths check decoded output dimensions and frame timing before publishing. Refract remuxes AAC packets and checks the audio start and duration against the source. The SeedVR2 mux labels the encoder's limited-range BT.601 matrix and BT.709 primaries and transfer. RelayVSR's VideoToolbox HEVC output already carries its BT.709 signaling. The queue publishes the verified MP4 with a recovery receipt and leaves the source file in place.

## Licensing

The RelayVSR Swift port, RelayVSR weights, Wan base model, and original ByteDance SeedVR2 weights are identified as Apache-2.0. The bundle includes the native helper's Apache license and notice plus its pinned dependencies' MIT and Apache notices. The BasicVSR++ checkpoint is bundled with its Apache-2.0 license and KinoVSR's MIT license. Other model weights are downloaded or imported separately. [BasicVSR++ checkpoints](https://github.com/open-mmlab/mmagic/blob/main/configs/basicvsr_pp/README.md) · [Swift port](https://github.com/xocialize/mlx-relayvsr-swift) · [RelayVSR model card](https://huggingface.co/mlx-community/RelayVSR-bf16) · [SeedVR2 model card](https://huggingface.co/ByteDance-Seed/SeedVR2-3B)

The MLX-Gen wheel carries its MIT terms. SeedVR2 writes H.264 through the pinned PyAV wheel's FFmpeg/libx264 encoder. RelayVSR writes HEVC through macOS video frameworks. The bundled FFmpeg codec libraries, source obligations, and codec patent terms require distribution review before shipping the binary to others or using it for commercial fulfillment. [FFmpeg licensing guidance](https://www.ffmpeg.org/legal.html)

Raw local check logs, fixture hashes, and output probes are retained under `.opencode/evidence/local-video-restoration/`. Packaged app identity is recorded in `build/provenance.json`.

The signed delivery build passed 45 automated tests, the packaged SDXL-to-SeedVR2 batch, and standalone packaged enhancement. Both video backends completed from the CLI and passed cancellation and scratch-cleanup checks. After inference, strict signature verification and both runtime-tree checks passed. The interactive desktop acceptance and hosted CI run remain pending.
