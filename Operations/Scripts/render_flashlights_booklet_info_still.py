#!/usr/bin/env python3
"""Render a 4K information still from booklet pages 2 and 12.

The Twin-Poem display on page 2 is intentionally omitted. All remaining
editorial and performer-resource content is reflowed for a 16:9 video frame.
"""

from __future__ import annotations

import argparse
import hashlib
import tempfile
from pathlib import Path

import Foundation
import Quartz
from PIL import Image, ImageDraw, ImageFont, PngImagePlugin

from build_flashlights_page11_resources import QR_CODES, make_qr_image


ROOT = Path(__file__).resolve().parents[2]
DEFAULT_SOURCE = (
    ROOT / "output/pdf/FlashlightsInTheDark_Fall2026_12Page_PerformerBooklet_BackCoverResources.pdf"
)
DEFAULT_OUTPUT = (
    ROOT
    / "Visual-Production/Demos/"
    "FlashlightsInTheDark_BookletPages2And12_InformationDisplay_4K_2026-09-04.png"
)

WIDTH = 3840
HEIGHT = 2160

BACKGROUND = (250, 249, 246)
INK = (17, 43, 39)
MUTED = (76, 86, 82)
DEEP_GREEN = (0, 48, 43)
TEAL = (0, 103, 91)
GOLD = (196, 154, 43)
PALE_GREEN = (235, 242, 238)
WHITE = (255, 255, 255)

FONT_TITLE = Path("/System/Library/Fonts/NewYork.ttf")
FONT_REGULAR = Path("/Library/Fonts/SourceSansPro-Regular.otf")
FONT_SEMIBOLD = Path("/Library/Fonts/SourceSansPro-Semibold.otf")
FONT_BOLD = Path("/Library/Fonts/SourceSansPro-Bold.otf")

PROGRAM_NOTE = (
    'Set in a dystopian world of 2076, "Flashlights in the Dark" brings two opposing '
    'choruses, each shaped by their differing experiences, into one shared space. A '
    '"Light" chorus looks toward possibility and renewal, while a "Shadow" chorus '
    'laments danger, loss, and unrest; neither perspective is wholly right nor wrong. '
    'As their twin texts collide, answer, and gradually begin to listen, the music '
    'moves toward warmth and solidarity, not by erasing disagreement, but by '
    'discovering how to stand together within it.'
)

TECHNOLOGY_NOTE = (
    "Technology itself is an active participant in this drama. Networked smartphones "
    "each provide individual torches in a coordinated field of musically responsive "
    "lights, while electro-acoustic sounds prime, answer, and extend the choir's live "
    "singing. In the end, human voices, electronic sound, and timed lights ultimately "
    "converge in a shared message: even in darkness, unity can be created through "
    "attention, care, and the light we are willing to carry for one another in times "
    "of need."
)

ONLINE_HOME = (
    "This is the permanent home for Flashlights in the Dark and the public starting "
    "point for its ever-evolving singer resources. The short address "
    "keex.ai/flashlights opens the same hub."
)

ELECTRONICS = (
    "Flashlights in the Dark is an electro-acoustic work for choir, assigned singer "
    "smartphones, and a Mac-based conductor console. During performance, all devices "
    "join a dedicated, closed Wi-Fi network. The console sends low-latency OSC cues "
    "that route synchronized audio and flashlight sequences to each singer's assigned "
    "device. Internet access is not part of the live control path."
)

LEARNING = (
    "The hub provides part-by-part practice audio, mixer controls, score and production "
    "materials, setup help, and current rehearsal notes. The client also includes "
    "Trigger Practice for previewing the audio and lighting assigned to your seat. Use "
    "headphones for individual audio practice."
)

REHEARSAL_ITEMS = (
    "Install or update the current client before rehearsal.",
    "Fully charge the device and bring its charging cable.",
    "Allow Camera and Local Network access. No microphone or Bluetooth pairing is needed.",
    "Join the production Wi-Fi, select your assigned seat or slot, and keep the app open in the foreground.",
    "Production verifies every device before cues are armed.",
)

COMPOSER = (
    "Jon D. Nelson is a composer, pianist, creative technologist, and educator whose "
    "work connects contemporary classical composition with networked performance, "
    "electronics, recording, and spatial media. He earned composition degrees from the "
    "Royal College of Music and Ball State University and is Founder & Creative "
    "Technologist for KEEx.AI / Simphoni, developing human-directed creative "
    "technologies centered on artistic judgment and agency."
)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def load_font(path: Path, size: int) -> ImageFont.FreeTypeFont:
    if not path.exists():
        raise FileNotFoundError(path)
    return ImageFont.truetype(str(path), size=size)


def wrap_lines(
    draw: ImageDraw.ImageDraw,
    text: str,
    font: ImageFont.FreeTypeFont,
    max_width: int,
) -> list[str]:
    words = text.split()
    if not words:
        return []
    lines: list[str] = []
    current = words[0]
    for word in words[1:]:
        candidate = f"{current} {word}"
        if draw.textlength(candidate, font=font) <= max_width:
            current = candidate
        else:
            lines.append(current)
            current = word
    lines.append(current)
    return lines


def draw_wrapped(
    draw: ImageDraw.ImageDraw,
    text: str,
    x: int,
    y: int,
    width: int,
    *,
    font: ImageFont.FreeTypeFont,
    fill: tuple[int, int, int] = INK,
    leading: int = 43,
) -> int:
    for line in wrap_lines(draw, text, font, width):
        draw.text((x, y), line, font=font, fill=fill)
        y += leading
    return y


def draw_section_heading(
    draw: ImageDraw.ImageDraw,
    text: str,
    x: int,
    y: int,
    width: int,
) -> int:
    heading = load_font(FONT_BOLD, 36)
    draw.text((x, y), text.upper(), font=heading, fill=TEAL)
    draw.line((x, y + 48, x + width, y + 48), fill=(183, 200, 193), width=2)
    return y + 72


def draw_bullets(
    draw: ImageDraw.ImageDraw,
    items: tuple[str, ...],
    x: int,
    y: int,
    width: int,
) -> int:
    font = load_font(FONT_REGULAR, 33)
    bullet_font = load_font(FONT_BOLD, 33)
    for item in items:
        lines = wrap_lines(draw, item, font, width - 44)
        draw.text((x, y), "•", font=bullet_font, fill=GOLD)
        for index, line in enumerate(lines):
            draw.text((x + 42, y), line, font=font, fill=INK)
            y += 41
        y += 12
    return y


def qr_image(payload: str, *, module_pixels: int = 8) -> Image.Image:
    cg_image, module_count = make_qr_image(payload)
    with tempfile.TemporaryDirectory(prefix="flashlights-info-qr-") as temp_name:
        raw_path = Path(temp_name) / "qr.png"
        url = Foundation.NSURL.fileURLWithPath_(str(raw_path))
        destination = Quartz.CGImageDestinationCreateWithURL(url, "public.png", 1, None)
        if destination is None:
            raise RuntimeError("Could not create QR image destination")
        Quartz.CGImageDestinationAddImage(destination, cg_image, None)
        if not Quartz.CGImageDestinationFinalize(destination):
            raise RuntimeError(f"Could not write QR image for {payload}")
        modules = Image.open(raw_path).convert("L").resize(
            (module_count * module_pixels, module_count * module_pixels),
            Image.Resampling.NEAREST,
        )
    quiet = 4 * module_pixels
    result = Image.new(
        "RGB",
        (modules.width + 2 * quiet, modules.height + 2 * quiet),
        WHITE,
    )
    result.paste(Image.merge("RGB", (modules, modules, modules)), (quiet, quiet))
    return result


def render(source: Path, output: Path) -> None:
    if not source.exists():
        raise FileNotFoundError(source)
    if output.exists():
        raise FileExistsError(f"Refusing to overwrite existing still: {output}")

    image = Image.new("RGB", (WIDTH, HEIGHT), BACKGROUND)
    draw = ImageDraw.Draw(image)
    draw.rectangle((0, 0, WIDTH, 300), fill=DEEP_GREEN)
    draw.rectangle((0, 294, WIDTH, 300), fill=GOLD)

    title_font = load_font(FONT_TITLE, 112)
    subtitle_font = load_font(FONT_SEMIBOLD, 44)
    meta_font = load_font(FONT_REGULAR, 34)
    draw.text((140, 50), "Flashlights in the Dark", font=title_font, fill=WHITE)
    draw.text(
        (145, 190),
        "PROGRAM NOTE & PERFORMER RESOURCES",
        font=subtitle_font,
        fill=(228, 237, 233),
    )
    meta = "Set in 2076   ·   Duration: 8 minutes"
    meta_width = draw.textlength(meta, font=meta_font)
    draw.text((WIDTH - 140 - meta_width, 205), meta, font=meta_font, fill=(228, 237, 233))
    draw.text(
        (145, 246),
        "Electronics, rehearsal support, and permanent links",
        font=load_font(FONT_REGULAR, 27),
        fill=(190, 207, 201),
    )

    margin = 140
    gutter = 70
    column_width = (WIDTH - 2 * margin - 2 * gutter) // 3
    columns = (
        margin,
        margin + column_width + gutter,
        margin + 2 * (column_width + gutter),
    )
    top = 365
    body = load_font(FONT_REGULAR, 34)
    small = load_font(FONT_REGULAR, 31)
    bold = load_font(FONT_BOLD, 33)

    # Column 1: the non-poem material from booklet page 2, plus its permanent home.
    x = columns[0]
    y = draw_section_heading(draw, "Program note", x, top, column_width)
    y = draw_wrapped(draw, PROGRAM_NOTE, x, y, column_width, font=body, leading=43)
    y += 20
    y = draw_wrapped(draw, TECHNOLOGY_NOTE, x, y, column_width, font=body, leading=43)
    y += 25
    draw.rounded_rectangle((x, y, x + column_width, y + 225), radius=18, fill=PALE_GREEN)
    draw.text((x + 28, y + 23), "PERMANENT ONLINE HOME", font=bold, fill=TEAL)
    draw.text((x + 28, y + 67), "simphoni.ai/flashlights", font=load_font(FONT_BOLD, 43), fill=INK)
    draw_wrapped(
        draw,
        ONLINE_HOME,
        x + 28,
        y + 120,
        column_width - 56,
        font=small,
        fill=MUTED,
        leading=38,
    )

    # Column 2: the electronics and study guidance from booklet page 12.
    x = columns[1]
    y = draw_section_heading(draw, "The electronics, in brief", x, top, column_width)
    y = draw_wrapped(draw, ELECTRONICS, x, y, column_width, font=body, leading=43)
    y += 29
    y = draw_section_heading(draw, "Learning the piece", x, y, column_width)
    y = draw_wrapped(draw, LEARNING, x, y, column_width, font=body, leading=43)
    y += 35
    advisory_height = 205
    draw.rounded_rectangle((x, y, x + column_width, y + advisory_height), radius=18, fill=(246, 238, 214))
    draw.text((x + 28, y + 24), "LIGHTING ADVISORY", font=bold, fill=(139, 102, 20))
    draw_wrapped(
        draw,
        "Bright, rapidly changing phone-light sequences are used. Follow production and venue accessibility guidance.",
        x + 28,
        y + 70,
        column_width - 56,
        font=small,
        fill=INK,
        leading=38,
    )

    # Column 3: rehearsal checklist and composer biography from booklet page 12.
    x = columns[2]
    y = draw_section_heading(draw, "Before rehearsal or performance", x, top, column_width)
    y = draw_bullets(draw, REHEARSAL_ITEMS, x, y, column_width)
    y += 20
    y = draw_section_heading(draw, "About the composer", x, y, column_width)
    y = draw_wrapped(draw, COMPOSER, x, y, column_width, font=body, leading=43)
    y += 18
    draw.text((x, y), "jondnelson.com", font=bold, fill=TEAL)
    draw.text((x + 245, y + 2), "Portfolio and biography", font=small, fill=MUTED)

    # Bottom scan strip: all three stable links and their original QR payloads.
    strip_top = 1370
    draw.rectangle((0, strip_top, WIDTH, HEIGHT), fill=(241, 245, 242))
    draw.line((140, strip_top, WIDTH - 140, strip_top), fill=TEAL, width=4)
    scan_heading = load_font(FONT_BOLD, 35)
    scan_note = load_font(FONT_REGULAR, 27)
    heading = "SCAN FROM THIS PRINTED SCORE"
    heading_width = draw.textlength(heading, font=scan_heading)
    draw.text(((WIDTH - heading_width) / 2, strip_top + 28), heading, font=scan_heading, fill=INK)
    note = "The permanent KEEx addresses printed below can be retargeted without changing the score."
    note_width = draw.textlength(note, font=scan_note)
    draw.text(((WIDTH - note_width) / 2, strip_top + 75), note, font=scan_note, fill=MUTED)

    label_font = load_font(FONT_BOLD, 29)
    url_font = load_font(FONT_SEMIBOLD, 28)
    qr_note_font = load_font(FONT_REGULAR, 25)
    centers = (710, 1920, 3130)
    for center_x, item in zip(centers, QR_CODES, strict=True):
        label_width = draw.textlength(item["label"], font=label_font)
        draw.text((center_x - label_width / 2, strip_top + 112), item["label"], font=label_font, fill=TEAL)
        qr = qr_image(item["url"], module_pixels=9)
        image.paste(qr, (center_x - qr.width // 2, strip_top + 155))
        url_width = draw.textlength(item["display"], font=url_font)
        draw.text((center_x - url_width / 2, strip_top + 555), item["display"], font=url_font, fill=INK)
        note_width = draw.textlength(item["note"], font=qr_note_font)
        draw.text((center_x - note_width / 2, strip_top + 596), item["note"], font=qr_note_font, fill=MUTED)

    copyright_font = load_font(FONT_REGULAR, 23)
    copyright_text = "© 2025 Jon D. Nelson"
    copyright_width = draw.textlength(copyright_text, font=copyright_font)
    draw.text(((WIDTH - copyright_width) / 2, 2112), copyright_text, font=copyright_font, fill=MUTED)

    output.parent.mkdir(parents=True, exist_ok=True)
    metadata = PngImagePlugin.PngInfo()
    metadata.add_text("Title", "Flashlights in the Dark - Program Note and Performer Resources")
    metadata.add_text("Source PDF", str(source.resolve()))
    metadata.add_text("Source PDF SHA-256", sha256(source))
    metadata.add_text("Source pages", "2 and 12; Twin-Poem display omitted")
    metadata.add_text("Dimensions", f"{WIDTH}x{HEIGHT}")
    image.save(output, "PNG", pnginfo=metadata, optimize=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, default=DEFAULT_SOURCE)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()
    render(args.source.resolve(), args.output.resolve())
    print(args.output.resolve())
    print(f"SHA-256: {sha256(args.output.resolve())}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
