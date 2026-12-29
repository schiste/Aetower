"""Prepare and budget the images in the staged website, leaving originals intact."""
import gzip
from html.parser import HTMLParser
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys


PREVIEW = "/assets/aetower-app-icon-preview.png"
ICON = "/assets/aetower-icon-96.png"


def web_markup(page):
    # Keep local previews usable without generated files. Rewrite only the
    # deployed image tags, leaving documentation links to the full PNG intact.
    page = page.replace(f'<link rel="icon" type="image/png" href="{PREVIEW}"',
                        f'<link rel="icon" type="image/png" href="{ICON}"')

    def responsive(match):
        prefix, src = match.groups()
        if src == PREVIEW:
            return f'{prefix}{ICON}"'
        # Modern browsers use the lazy image's actual layout width. The
        # fallback follows the one-column breakpoint and desktop grid.
        return (f'{match[0]} srcset="{src[:-4]}-800.png 800w, {src} 1600w" '
                'sizes="auto, (max-width: 920px) calc(100vw - 40px), 525px"')

    return re.sub(r'(<img\s+src=")(/assets/aetower-[\w-]+\.png)"', responsive, page)


class EntryParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.shots = {}

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "script" and ("src" in values or values.get("type") != "application/ld+json"):
            raise ValueError("Executable scripts need an explicit entry budget")
        if tag == "link" and values.get("rel") == "icon" and values.get("href") != ICON:
            raise ValueError("Use the small favicon")
        src = values.get("src", "")
        if tag != "img" or src == ICON or not src.startswith("/assets/aetower-"):
            return
        if src == PREVIEW:
            raise ValueError("Use the small wordmark icon")
        if values.get("loading") != "lazy" or values.get("decoding") != "async":
            raise ValueError(f"Load screenshot lazily and decode asynchronously: {src}")
        if not values.get("sizes") or values.get("srcset") != f"{src[:-4]}-800.png 800w, {src} 1600w":
            raise ValueError(f"Missing responsive image candidates: {src}")
        if values.get("width") != "1600" or not re.fullmatch(r"/assets/aetower-[\w-]+\.png", src):
            raise ValueError(f"Unexpected screenshot source or width: {src}")
        self.shots[src] = int(values["height"])


def check_page(route, page):
    limit = (12 if route == "/" else 48) * 1024
    size = len(gzip.compress(page.encode("utf-8"), compresslevel=9))
    if size > limit:
        raise ValueError(f"{route} exceeds gzip budget: {size} > {limit} bytes")
    parser = EntryParser()
    parser.feed(page)
    parser.close()
    return parser.shots


def check_png(path, dimensions, limit):
    if not path.is_file() or path.stat().st_size > limit:
        raise ValueError(f"{path} missing or exceeds {limit} bytes")
    with path.open("rb") as stream:
        header = stream.read(24)
    if (header[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
            or header[16:] != struct.pack(">II", *dimensions)):
        raise ValueError(f"{path} must be a {dimensions[0]}x{dimensions[1]} PNG")


def resize(source, target, width, height, limit):
    if shutil.which("sips"):
        command = ["sips", "-z", str(height), str(width), str(source), "--out", str(target)]
    elif shutil.which("magick"):
        command = ["magick", str(source), "-resize", f"{width}x{height}!", "-depth", "8", str(target)]
    else:
        raise SystemExit("Site packaging requires macOS sips or ImageMagick 7")
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL)
    check_png(target, (width, height), limit)


def prepare(output):
    shots = {}
    for path in output.rglob("index.html"):
        page = web_markup(path.read_text())
        route = "/" + path.relative_to(output).as_posix().removesuffix("index.html")
        shots.update(check_page(route, page))
        path.write_text(page)

    resize(output / PREVIEW[1:], output / ICON[1:], 96, 96, 64 * 1024)
    for src, height in shots.items():
        original = output / src[1:]
        check_png(original, (1600, height), 450 * 1024)
        small = original.with_name(original.stem + "-800.png")
        resize(original, small, 800, height // 2, original.stat().st_size - 1)


if __name__ == "__main__":
    prepare(Path(sys.argv[1]))
