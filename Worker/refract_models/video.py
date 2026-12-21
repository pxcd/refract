"""Bounded temporal restoration and upscaling for the local video worker."""

import re
from fractions import Fraction
from heapq import merge
from importlib.metadata import version
from itertools import accumulate
from pathlib import Path


def inspect_video(path, *, max_pixels=1280 * 720, max_frames=60 * 120, allow_nonsquare=False, max_dimensions=None):
    import av

    path = Path(path)
    if path.suffix.lower() not in {".mp4", ".mov"} or not path.is_file():
        raise ValueError("Choose a local MP4 or MOV file.")
    if not 0 < path.stat().st_size <= 1024**3:
        raise ValueError("Video must be smaller than 1 GiB.")
    try:
        container = av.open(str(path), format="mov")
    except av.FFmpegError:
        raise ValueError("Refract could not read the MP4 or MOV file.") from None
    with container:
        if len(container.streams.video) != 1 or len(container.streams.audio) > 1:
            raise ValueError("Video must contain one video track and at most one audio track.")
        video = container.streams.video[0]
        audio = container.streams.audio[0] if container.streams.audio else None
        width, height = video.width, video.height
        if max_dimensions is not None:
            long_limit, short_limit = max_dimensions
            if max(width, height) > long_limit or min(width, height) > short_limit:
                raise ValueError(f"The selected scale requires a source within {long_limit}×{short_limit} "
                                 f"or {short_limit}×{long_limit}. Choose a lower scale.")
            max_pixels = long_limit * short_limit
        rate = video.average_rate
        if not rate or not 1 <= rate <= 60 or width * height > max_pixels or min(width, height) < 16:
            raise ValueError("Video dimensions or frame rate exceed the supported limits.")
        if not allow_nonsquare and video.sample_aspect_ratio not in (None, Fraction(0), Fraction(1)):
            raise ValueError("RelayVSR upscaling requires a 1:1 pixel aspect ratio. Use Restore to preserve this clip's display proportions.")
        if video.codec_context.color_trc not in (1, 2, 6, 13) or video.codec_context.color_primaries not in (1, 2, 5, 6):
            raise ValueError("This video color space is unsupported. Use SDR video.")
        if not video.duration or video.duration * video.time_base > 120:
            raise ValueError("Video must have a known duration of at most two minutes.")
        # Allow codec block alignment while limiting allocations from a mid-stream size change.
        video.codec_context.options = {"max_pixels": str(max_pixels + 64 * (width + height) + 4096)}
        frame_count = 0
        for frame in container.decode(video):
            if frame_count == max_frames:
                raise ValueError("Video contains too many frames.")
            if frame.interlaced_frame or any(kind.name == "DISPLAYMATRIX" for kind in frame.side_data):
                raise ValueError("Video must be progressive and have no display rotation.")
            if (frame.width, frame.height) != (width, height):
                raise ValueError("Video dimensions must stay constant.")
            if frame.pts is None or abs(frame.pts * frame.time_base - frame_count / rate) > frame.time_base:
                raise ValueError("Video must start at zero and use a constant frame rate.")
            frame_count += 1
        if not frame_count or abs(video.duration * video.time_base - frame_count / rate) > video.time_base:
            raise ValueError("Video duration does not match its decoded frame timing.")
        audio_span = None
        if audio is not None:
            if audio.codec_context.name != "aac" or audio.start_time is None or audio.duration is None:
                raise ValueError("Audio must be an AAC track with known timing.")
            audio_span = audio.start_time * audio.time_base, audio.duration * audio.time_base
        return (width, height), rate, frame_count, audio_span


def plan_video_restore(source, config, model_path):
    from mflux.models.seedvr2 import SeedVR2VideoRestorePlan, SeedVR2VideoRestoreRefused
    from mflux.models.seedvr2.variants.upscale.seedvr2_util import SeedVR2Util

    options = {"model_config": config, "model_path": model_path}
    try:
        plan = SeedVR2VideoRestorePlan.for_video(source, **options)
        if plan.effective_chunk_size >= plan.requested_frames:
            return plan

        # 0.40.2 plans the largest chunk that fits. Live memory can change before the next chunk,
        # and the VAE estimate is nonmonotonic, so compare the supported aligned sizes.
        minimum = SeedVR2Util.VIDEO_MIN_PRODUCTION_STREAMING_CHUNK_FRAMES
        sizes = range(minimum, plan.effective_chunk_size + 1, 4)
        chunk = min(sizes, key=lambda size: SeedVR2VideoRestorePlan._working_set_bytes(
            config, frame_count=size, height=plan.target_height, width=plan.target_width
        ))
        if chunk != plan.effective_chunk_size:
            plan = SeedVR2VideoRestorePlan.for_video(source, temporal_chunk_size=chunk, **options)
        return plan
    except SeedVR2VideoRestoreRefused as error:
        if error.reason == SeedVR2VideoRestoreRefused.BEYOND_MEMORY_PROFILE:
            raise ValueError("SeedVR2's safe video memory budget cannot support this clip at its original dimensions.") from None
        if error.reason == SeedVR2VideoRestoreRefused.BELOW_TEMPORAL_QUALITY_FLOOR:
            raise ValueError("The available memory would require chunks that are too short for stable restoration.") from None
        raise


def restore_video(request, progress):
    source = Path(request["inputPath"])
    output = Path(request["outputPath"])
    variant = request["modelVariant"]
    if variant not in {"seedvr2-3b", "swiftvr", "basicvsrpp-track1"} or output.exists():
        raise ValueError("Choose a supported video restoration model and a new output file.")
    if variant != "basicvsrpp-track1" and version("mlx-gen") != "0.40.2":
        raise ValueError("SeedVR2 and SwiftVR require the bundled MLX-Gen 0.40.2 runtime.")
    progress("Checking source video", 0)
    scale = request.get("videoUpscaleScale")
    dimensions, rate, frames, audio = inspect_video(source, allow_nonsquare=scale is None)
    if scale is not None:
        relay_target(dimensions, scale)
    if variant == "basicvsrpp-track1":
        from .basicvsr import restore_basicvsr

        try:
            restore_basicvsr(request["modelPath"], source, output, frames, progress)
            progress("Verifying MP4 timing and audio", None)
            finish_video(source, output, dimensions, rate, frames, audio)
        except BaseException:
            output.unlink(missing_ok=True)
            raise
        return
    if variant == "swiftvr":
        return restore_swiftvr(request["modelPath"], source, output, dimensions, rate, frames, audio, progress)

    from mflux.callbacks.instances.memory_saver import MemorySaver
    from mflux.models.common.config.model_config import ModelConfig
    from mflux.models.seedvr2 import SeedVR2
    from mflux.models.seedvr2.variants.upscale.seedvr2_util import SeedVR2Util

    if any(side % 16 for side in dimensions):
        raise ValueError("SeedVR2 requires dimensions divisible by 16 for source-size restoration.")
    config = ModelConfig.seedvr2_3b()
    model_path = request["modelPath"]
    plan = plan_video_restore(source, config, model_path)
    if (plan.target_width, plan.target_height) != dimensions or plan.requested_frames != frames:
        raise ValueError("SeedVR2 cannot preserve this video's dimensions or frame count.")
    progress("Loading SeedVR2 3B", None)
    model = SeedVR2(model_path=model_path, model_config=config)
    model.callbacks.register(MemorySaver(model, keep_transformer=plan.keep_transformer,
                                         cache_limit_bytes=plan.cache_limit_bytes))
    chunks = SeedVR2Util.plan_streamed_video_chunks(frame_count=frames, chunk_size=plan.effective_chunk_size,
                                                    overlap=plan.effective_chunk_overlap)
    # Count frames written by each chunk. Overlap and padding are inference context.
    completed_frames = tuple(accumulate(chunk.output_frame_count for chunk in chunks))

    class VideoProgress:
        def call_in_loop(self, *, t, **_):
            completed = completed_frames[t]
            progress(f"Frame {completed} of {frames}", completed / frames)

    model.callbacks.register(VideoProgress())
    try:
        progress(f"Frame 0 of {frames}", 0)
        model.restore_video_to_path(
            seed=int(request["seed"]), video_path=source, output_path=output, resolution=plan.resolution,
            max_frames=frames, temporal_chunk_size=plan.effective_chunk_size,
            temporal_chunk_overlap=plan.effective_chunk_overlap, overwrite=False,
            enforce_memory_budget=True, drop_audio=True,
        )
        progress("Verifying MP4 timing and audio", None)
        finish_video(source, output, dimensions, rate, frames, audio, tag_restoration=True)
    except BaseException as error:
        output.unlink(missing_ok=True)
        if isinstance(error, (ValueError, RuntimeError)) and str(error).startswith(
            ("SeedVR2 video restore chunk exceeds the supported host-safe memory budget.",
             "SeedVR2 video restore chunk exceeded the supported host-safe MLX peak memory budget.")
        ):
            match = re.search(r"(estimated|peak)=([\d.]+) GB, budget=([\d.]+) GB", str(error))
            if match:
                kind, memory, budget = match.groups()
                measurement = "Estimated working memory" if kind == "estimated" else "Peak working memory"
                raise ValueError(f"SeedVR2 stopped at {dimensions[0]}×{dimensions[1]}. "
                                 f"{measurement} was {memory} GB against a live safe budget of {budget} GB.") from None
        raise


def restore_swiftvr(model_path, source, output, dimensions, rate, frames, audio, progress):
    from mflux.callbacks.instances.memory_saver import MemorySaver
    from mflux.models.common.config.model_config import ModelConfig
    from mflux.models.seedvr2 import SeedVR2VideoRestorePlan
    from mflux.models.swiftvr import SwiftVR
    from mflux.models.swiftvr.streaming.chunk import aligned_frame_count, build_chunk_specs
    from mflux.models.swiftvr.variants.upscale.swiftvr_util import SwiftVRUtil
    from mflux.utils.scale_factor import ScaleFactor

    aligned = aligned_frame_count(frames)
    if aligned != frames:
        raise ValueError(f"SwiftVR needs a frame count of 1, 5, 9, … to preserve timing. "
                         f"This clip has {frames} frames. Trim to {aligned} frames or choose SeedVR2.")
    width, height = dimensions
    if width % 2 or height % 2:
        raise ValueError("SwiftVR requires even width and height for source-size MP4 output.")
    if error := SwiftVRUtil.canvas_bound_error(*SwiftVRUtil.padded_canvas(height, width)):
        raise ValueError(error)
    config = ModelConfig.swiftvr()
    rope_positions = int((config.transformer_overrides or {}).get("rope_max_seq_len", 1024))
    limit = SwiftVRUtil.max_supported_source_frames(rope_positions)
    if frames > limit:
        raise ValueError(f"SwiftVR supports at most {limit} frames per clip. Split the clip or choose SeedVR2.")

    progress("Loading SwiftVR", None)
    model = SwiftVR(model_path=model_path, model_config=config)
    # Match MLX-Gen's SwiftVR CLI cache policy for streaming video.
    model.callbacks.register(MemorySaver(model, keep_transformer=False,
                                         cache_limit_bytes=SeedVR2VideoRestorePlan.CACHE_LIMIT_BYTES))
    chunks = build_chunk_specs(frames, model.runtime_settings.clip_len)
    completed_frames = tuple(accumulate(chunk.frame_count for chunk in chunks))

    class VideoProgress:
        def call_in_loop(self, *, t, **_):
            completed = completed_frames[t]
            progress(f"Frame {completed} of {frames}", completed / frames)

    model.callbacks.register(VideoProgress())
    try:
        progress(f"Frame 0 of {frames}", 0)
        model.restore_video_to_path(
            video_path=source, output_path=output, resolution=ScaleFactor(1), max_frames=frames,
            color_correction_mode="off", overwrite=False, enforce_memory_budget=True, drop_audio=True,
        )
        progress("Verifying MP4 timing and audio", None)
        finish_video(source, output, dimensions, rate, frames, audio, tag_restoration=True)
    except BaseException:
        output.unlink(missing_ok=True)
        raise


def upscale_metalfx(request, progress):
    from .basicvsr import process_file

    source = Path(request["inputPath"])
    audio_source = Path(request.get("videoAudioSource") or source)
    output = Path(request["outputPath"])
    scale = request["width"]
    if request["modelVariant"] != "metalfx" or output.exists() or scale not in (2, 4):
        raise ValueError("MetalFX requires 2× or 4× scale and a new MP4 destination.")
    progress("Checking source video", 0)
    output_limits = (3840, 2160)
    dimensions, rate, frames, audio = inspect_video(
        audio_source, allow_nonsquare=True, max_dimensions=tuple(side // scale for side in output_limits)
    )
    target = tuple(side * scale for side in dimensions)
    config = {"pipeline": ["scale"], "scale": {"processor": "metalfx", "scale": scale}}
    try:
        progress("Upscaling with Apple MetalFX", 0)
        process_file(config, source, output, frames, progress, quality=0.65)
        progress("Verifying MP4 timing and audio", None)
        finish_video(audio_source, output, target, rate, frames, audio,
                     max_pixels=output_limits[0] * output_limits[1])
    except BaseException:
        output.unlink(missing_ok=True)
        raise


def finish_video(source, output, dimensions, rate, frames, audio, *, tag_restoration=False, max_pixels=1920 * 1080):
    import av

    with av.open(str(source), format="mov") as original:
        aspect = original.streams.video[0].sample_aspect_ratio or Fraction(1)
    if audio is not None or tag_restoration:
        remuxed = output.with_name("remuxed.mp4")
        try:
            with av.open(str(source), format="mov") as original, av.open(str(output), format="mov") as processed:
                with av.open(str(remuxed), mode="w", format="mp4", options={"movflags": "+faststart+write_colr"}) as target:
                    video_in = processed.streams.video[0]
                    video_out = target.add_stream_from_template(video_in)
                    if video_in.codec_context.name == "hevc" and video_in.codec_context.codec_tag == "hvc1":
                        # PyAV defaults to hev1 on remux, which AVFoundation cannot decode here.
                        video_out.codec_context.codec_tag = "hvc1"
                    tagged = None
                    if tag_restoration:
                        video_out.codec_context.sample_aspect_ratio = aspect
                        # MLX-Gen's PyAV writer uses limited-range BT.601 YUV and omits the VUI.
                        tagged = av.bitstream.BitStreamFilterContext(
                            "h264_metadata=colour_primaries=1:transfer_characteristics=1:"
                            f"matrix_coefficients=6:video_full_range_flag=0:sample_aspect_ratio={aspect.numerator}/{aspect.denominator}",
                            video_in, video_out
                        )

                    def packets(container, source_track, target_track, bitstream_filter=None):
                        for packet in container.demux(source_track):
                            if packet.dts is not None:
                                for result in bitstream_filter.filter(packet) if bitstream_filter else (packet,):
                                    result.stream = target_track
                                    yield result

                    tracks = [packets(processed, video_in, video_out, tagged)]
                    if audio is not None:
                        audio_in = original.streams.audio[0]
                        audio_out = target.add_stream_from_template(audio_in)
                        tracks.append(packets(original, audio_in, audio_out))
                    for packet in merge(*tracks, key=lambda packet: packet.dts * packet.time_base):
                        target.mux(packet)
            check_output(remuxed, dimensions, rate, frames, audio, aspect=aspect, max_pixels=max_pixels)
            remuxed.replace(output)
        finally:
            remuxed.unlink(missing_ok=True)
    else:
        check_output(output, dimensions, rate, frames, audio, aspect=aspect, max_pixels=max_pixels)


def check_output(output, dimensions, rate, frames, audio, *, aspect=Fraction(1), max_pixels=1920 * 1080):
    result_dimensions, result_rate, result_frames, result_audio = inspect_video(
        output, max_pixels=max_pixels, allow_nonsquare=aspect != 1
    )
    if aspect != 1:
        import av

        with av.open(str(output), format="mov") as container:
            if container.streams.video[0].sample_aspect_ratio != aspect:
                raise ValueError("The MP4 does not match the source pixel aspect ratio.")
    if (dimensions, rate, frames) != (result_dimensions, result_rate, result_frames):
        raise ValueError("The MP4 does not match the requested dimensions or source frame timing.")
    if (audio is None) != (result_audio is None) or (
        audio is not None and any(abs(a - b) > Fraction(1, 50) for a, b in zip(audio, result_audio))
    ):
        raise ValueError("The MP4 audio does not match the source timing.")


def check_upscale(request, *, output):
    source = Path((request.get("videoAudioSource") if output else None) or request["inputPath"])
    dimensions, rate, frames, audio = inspect_video(source)
    if request["modelVariant"] != "relayvsr-bf16":
        raise ValueError("Video upscaling requires RelayVSR BF16.")
    target = relay_target(dimensions, request["width"])
    if output:
        finish_video(source, Path(request["outputPath"]), target, rate, frames, audio)


def relay_target(dimensions, scale):
    if scale not in (2, 4):
        raise ValueError("RelayVSR requires 2× or 4× scale.")
    # Both output scales run the same native 4× model before any downsampling.
    if max(dimensions) * 4 > 1920 or min(dimensions) * 4 > 1080:
        raise ValueError("RelayVSR requires a source that fits within 480×270 or 270×480.")
    return tuple(side * scale for side in dimensions)
