"""Source-size BasicVSR++ restoration using the pinned KinoVSR host API."""


def restore_basicvsr(model_path, source, output, frames, progress):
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

    config = {
        "pipeline": ["restore"],
        "restore": {"processor": "basicvsrpp", "capability": "restore",
                    "profile": "decompress_track1", "weights": model_path},
    }
    progress("Loading BasicVSR++ 1×", None)
    result = process_video_file(
        config, video=source, output=output, audio=False, quality=0.90, chunk_size=32,
        settings=Settings(shared_temp_dir=output.parent), reader=ffmpeg_reader, reporter=FrameReporter(),
    )
    if result.frames_out != frames:
        raise ValueError("BasicVSR++ did not preserve the source frame count.")
