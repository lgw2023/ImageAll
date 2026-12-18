"""Assemble only files already released to the creative tool."""
from pathlib import Path
import subprocess
import tempfile
import sys


def cut(paths):
    base = Path(__file__).resolve().parents[2] / ".build" / "demo" / "deliveries"
    inputs = []
    chains = []
    for i, path in enumerate(paths):
        path = Path(path).resolve()
        if (path.parent != base or not path.name.startswith("original-")
                or path.suffix not in (".jpg", ".mp4") or not path.is_file()):
            raise ValueError("仅接受本次演示目录的已交付原件")
        if path.suffix == ".jpg":
            inputs += ["-loop", "1", "-framerate", "24", "-t", "2"]
        inputs += ["-i", str(path)]
        chains.append(f"[{i}:v]scale=960:540,setsar=1,fps=24,format=yuv420p,setpts=PTS-STARTPTS[v{i}]")
    if not chains:
        raise ValueError("没有已交付的素材")
    chains.append("".join(f"[v{i}]" for i in range(len(paths))) + f"concat=n={len(paths)}:v=1:a=0[out]")
    target = Path(tempfile.mkdtemp(dir=base, prefix="rough-")) / "journey.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-nostdin", *inputs, "-filter_complex", ";".join(chains),
                    "-map", "[out]", "-c:v", "libx264", "-movflags", "+faststart", str(target)], check=True)
    subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", str(target), "-f", "null", "-"], check=True)
    return target


if __name__ == "__main__":
    paths = sys.stdin.read().splitlines() if sys.argv[1:] == ["-"] else sys.argv[1:]
    print(cut(paths))
