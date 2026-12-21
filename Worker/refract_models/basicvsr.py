"""Video processing through the pinned KinoVSR host API."""


def restore_basicvsr(model_path, source, output, frames, progress):
    config = {
        "pipeline": ["restore"],
        "restore": {"processor": "basicvsrpp", "capability": "restore",
                    "profile": "decompress_track1", "weights": model_path},
    }
    progress("Loading BasicVSR++ 1×", None)
    process_file(config, source, output, frames, progress)


def process_file(config, source, output, frames, progress, *, quality=0.90):
    from kinovsr.api import process_video_file
    from kinovsr.media import ffmpeg_reader
    from kinovsr.reporting import NullReporter
    from kinovsr.settings import Settings

    class FrameReporter(NullReporter):
        completed = 0

        def phase_advance(self, phase, advance=1.0):
            if phase == "process":
                self.completed += int(advance)
                progress(f"Frame {self.completed} of {frames}", self.completed / frames)

    result = process_video_file(
        config, video=source, output=output, audio=False, quality=quality, chunk_size=32,
        settings=Settings(shared_temp_dir=output.parent), reader=ffmpeg_reader, reporter=FrameReporter(),
    )
    if result.frames_out != frames:
        raise ValueError("The video processor did not preserve the source frame count.")
