"""Generate public-domain synthetic tones; ffmpeg with libopus is required."""
from pathlib import Path
import subprocess

output = Path(__file__).parent / "Fixtures"
output.mkdir(exist_ok=True)
for name, duration, channels, bitrate, tags in (
    ("stereo", "2", "2", "128k", []),
    ("short-mono", "0.1", "1", "24k", []),
    ("large-tags", "0.1", "2", "64k", ["-metadata", "comment=" + "x" * 70000]),
):
    subprocess.run([
        "ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
        f"sine=frequency=440:sample_rate=48000:duration={duration}", "-ac", channels,
        "-c:a", "libopus", "-b:a", bitrate, *tags, str(output / f"{name}.opus")
    ], check=True)

# Native CoreAudio reference for queue transitions to/from the Opus decoder.
subprocess.run([
    "ffmpeg", "-y", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i",
    "sine=frequency=660:sample_rate=44100:duration=2", "-ac", "2",
    "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart",
    str(output / "stereo-aac.m4a")
], check=True)
