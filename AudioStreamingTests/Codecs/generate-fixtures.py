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
