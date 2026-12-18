"""Generate original synthetic media. No photo-library paths or network access."""
from datetime import datetime
from pathlib import Path
import random
import subprocess

from PIL import Image, ImageDraw


def landscape(lake, seed):
    rng = random.Random(seed)
    width, height = 960, 540
    image = Image.new("RGB", (width, height))
    draw = ImageDraw.Draw(image)
    light = rng.randrange(-12, 13)
    horizon = 225 + rng.randrange(-15, 15)
    for y in range(height):
        if y < horizon:
            color = (78 + y // 2, 167 + y // 4, 237)
        else:
            d = (y - horizon) / (height - horizon)
            color = (34 + int(60*d), 136 + int(75*d), 179 + int(35*d))
        draw.line((0, y, width, y), fill=tuple(v + light for v in color))
    x = rng.randint(440, 835)
    draw.ellipse((x-43, 53, x+43, 139), fill="#ffefb9")
    for i in range(9):
        x, y = rng.randrange(940), rng.randrange(24, 150)
        draw.ellipse((x, y, x+90, y+12), fill="#eaf6f7")
    for i in range(290):
        x, y = rng.randrange(960), rng.randrange(horizon, 540)
        draw.line((x, y, x+rng.randrange(8, 55), y), fill=rng.choice(["#6cd2d1", "#bde4da"]), width=2)
    if lake:
        for level, shade in enumerate(["#648b91", "#3e7068", "#295546"]):
            top = 113 + level*36
            points = [(x, rng.randrange(top, top+40)) for x in range(-20, 1030, 74)]
            draw.polygon(points + [(980, horizon), (0, horizon)], fill=shade)
        for x in range(0, 960, 12):
            draw.polygon([(x-12, horizon), (x, horizon-rng.randint(15, 53)), (x+12, horizon)], fill="#265847")
        draw.polygon([(420, 540), (477, 322), (550, 322), (656, 540)], fill="#905f40")
        for i in range(12):
            draw.line((476-5*i, 324+i*18, 550+9*i, 324+i*18), fill="#e9b285", width=3)
    else:
        for offset, color in [(0, "#e4f9ec"), (13, "#f8dfac")]:
            draw.polygon([(0, 328+offset), (960, 466+offset), (960, 540), (0, 540)], fill=color)
        x = rng.randint(92, 270)
        draw.line((x-35, 392, x, 128), fill="#704f39", width=17)
        for dx, dy in [(-144, 57), (150, 43), (82, -66), (-91, -52), (63, 91)]:
            draw.polygon([(x, 128), (x+dx//2, 87+dy//2), (x+dx, 128+dy),
                          (x+dx//2, 128+dy//2)], fill="#236653")
    x, y = rng.randint(585, 872), horizon+63
    draw.polygon([(x-45, y), (x+42, y), (x+28, y+12), (x-26, y+12)], fill="#a64b31")
    draw.polygon([(x, y-71), (x+3, y-4), (x+38, y-4)], fill="white")
    return image


def generate(root: Path):
    for folder in ("frames", "originals", "previews"):
        (root / folder).mkdir()
    year = datetime.now().year
    folder = root / "day-trip"
    folder.mkdir()
    landscape(True, 550).save(folder / "pier.jpg", quality=92)
    items = []
    truth = {}
    for n in range(40):
        key = f"test{n:02}"
        truth[key] = n % 2 == 0
        landscape(not truth[key], 100+n).save(root / "frames" / (key+".jpg"), quality=92)

    def add(key, place, month, day, *, decision="", video=False, lake=False,
            country="泰国", private=False, previous=False):
        captured = datetime(year-int(previous), month, day, 12).astimezone().isoformat() if month else ""
        image = landscape(lake, len(items))
        frame = root / "frames" / (key+".jpg")
        image.save(frame, quality=92)
        ext = "mp4" if video else "jpg"
        target = root / "originals" / (key+"."+ext)
        if video:
            subprocess.run(["ffmpeg", "-v", "error", "-i", str(frame), "-vf",
                            "zoompan=z='1+on*0.0015':x='iw/2-iw/zoom/2':y='ih/2-ih/zoom/2':d=72:s=960x540:fps=24",
                            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
                            str(target)], check=True)
        else:
            target.hardlink_to(frame)
        image.resize((400, 225)).save(root / "previews" / (key+".jpg"), quality=85)
        # Synthetic capture coordinates, never returned to clients.
        point = {"普吉岛": [7.88, 98.39], "甲米": [8.07, 98.91],
                 "清迈": [18.79, 98.98], "巴厘岛": [-8.41, 115.19]}.get(place)
        items.append(dict(id=key, point=point, place=place, country=country, captured=captured,
                          imported=datetime.now().astimezone().isoformat(), format=ext,
                          seconds=3 if video else 0, width=960, height=540,
                          decision=decision, tags=[], album="", favorite=False, version=0,
                          source="私密" if private else "旅行"))
    add("beach", "普吉岛", 2, 11)
    add("lake", "清迈", 2, 15, lake=True)
    add("sail", "普吉岛", 2, 12, decision="yes", video=True)
    add("shore", "甲米", 8, 9, decision="yes")
    add("tide", "甲米", 8, 10, decision="yes", video=True)
    add("pending", "甲米", 8, 11)
    add("old", "普吉岛", 2, 13, previous=True, decision="yes")
    add("abroad", "巴厘岛", 2, 12, country="印尼", decision="yes")
    add("private", "普吉岛", 2, 12, private=True, decision="yes")
    add("unknown", "", 0, 0, country="", decision="yes")
    return items, truth
