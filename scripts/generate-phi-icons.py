#!/usr/bin/env python3
"""Generate the Phi picture icons from Heroicons v2 mini (20px solid).

Each icon becomes an image set in Resources/Assets.xcassets/icons with a
black (light appearance) and a white (dark appearance) SVG, inset by the
same `translate(2 2) scale(0.8)` group the picker has always used. Character
icons (letters, numbers, punctuation) are drawn by hand and are not touched.
"""

from __future__ import annotations

import argparse
import io
import re
import sys
import tarfile
import urllib.request
from pathlib import Path


HEROICONS_VERSION = "2.2.0"
DEFAULT_SOURCE_URL = f"https://registry.npmjs.org/heroicons/-/heroicons-{HEROICONS_VERSION}.tgz"
DEFAULT_OUTPUT = Path(__file__).resolve().parent.parent / "Resources/Assets.xcassets/icons"
TARBALL_ICON_DIR = "package/20/solid/"

# (asset slug, Heroicons v2 name). The slug is the stored identity
# (`phi-icon-<slug>`), so existing slugs keep their v1 names even where
# Heroicons renamed the icon. Keep in step with PhiIconCatalog.all.
ICONS: list[tuple[str, str]] = [
    # Icons that shipped with Heroicons v1 artwork.
    ("mail", "envelope"),
    ("color-swatch", "swatch"),
    ("camera", "camera"),
    ("chat", "chat-bubble-oval-left-ellipsis"),
    ("bell", "bell"),
    ("user", "user"),
    ("globe-alt", "globe-alt"),
    ("sun", "sun"),
    ("sparkles", "sparkles"),
    ("credit-card", "credit-card"),
    ("ticket", "ticket"),
    ("moon", "moon"),
    ("briefcase", "briefcase"),
    ("archive", "archive-box"),
    ("lock-closed", "lock-closed"),
    ("office-building", "building-office"),
    ("chart-pie", "chart-pie"),
    ("shield-exclamation", "shield-exclamation"),
    ("photograph", "photo"),
    ("cog", "cog-6-tooth"),
    ("filter", "funnel"),
    ("qrcode", "qr-code"),
    ("clipboard-list", "clipboard-document-list"),
    ("lightning-bolt", "bolt"),
    ("light-bulb", "light-bulb"),
    ("view-grid-add", "squares-plus"),
    ("md-library", "building-library"),
    ("play", "play-circle"),
    ("presentation-chart-line", "presentation-chart-line"),
    ("chip", "cpu-chip"),
    ("cube-transparent", "cube-transparent"),
    ("search-circle", "magnifying-glass-circle"),
    ("cloud", "cloud"),
    ("academic-cap", "academic-cap"),
    ("gift", "gift"),
    ("truck", "truck"),
    ("cake", "cake"),
    ("beaker", "beaker"),
    ("table", "table-cells"),
    ("paper-airplane", "paper-airplane"),
    ("device-mobile", "device-phone-mobile"),
    ("music-note", "musical-note"),
    ("film", "film"),
    ("database", "circle-stack"),
    ("server", "server"),
    ("identification", "identification"),
    ("rss", "rss"),
    ("map", "map"),
]

# Icons added with the v2 artwork. Slug and Heroicons name are the same.
ICONS += [(name, name) for name in [
    # General
    "home", "star", "flag", "heart", "fire", "bookmark", "tag", "squares-2x2",
    "check-badge", "hand-thumb-up", "face-smile", "trophy", "rocket-launch",
    # Work and productivity
    "calendar-days", "clock", "document-text", "folder", "pencil-square",
    "clipboard-document-check", "inbox", "rectangle-stack", "calculator",
    "paper-clip", "chart-bar",
    # People and chat
    "chat-bubble-left-right", "users", "user-group", "at-symbol", "phone",
    "video-camera", "megaphone", "microphone",
    # Reading and help
    "newspaper", "book-open", "language", "lifebuoy",
    # Money and shopping
    "shopping-cart", "shopping-bag", "building-storefront", "banknotes", "wallet",
    "currency-dollar", "currency-euro", "receipt-percent", "arrow-trending-up",
    "scale",
    # Tech and dev
    "code-bracket", "command-line", "cube", "computer-desktop", "device-tablet",
    "wifi", "signal", "finger-print", "key", "shield-check", "bug-ant",
    "wrench-screwdriver", "puzzle-piece",
    # Media and creative
    "tv", "radio", "speaker-wave", "paint-brush", "scissors", "eye",
    "cursor-arrow-rays",
    # Places
    "map-pin", "globe-americas", "globe-europe-africa", "globe-asia-australia",
    # Places, gifts & everyday objects
    "building-office-2", "gift-top", "home-modern",
    # People & messages
    "bell-alert", "bell-slash", "bell-snooze", "chat-bubble-bottom-center",
    "chat-bubble-bottom-center-text", "chat-bubble-left", "chat-bubble-left-ellipsis",
    "chat-bubble-oval-left", "envelope-open", "face-frown", "hand-raised", "hand-thumb-down",
    "phone-arrow-down-left", "phone-arrow-up-right", "phone-x-mark", "user-circle", "user-minus",
    "user-plus",
    # Work & organization
    "archive-box-arrow-down", "archive-box-x-mark", "bookmark-slash", "bookmark-square",
    "calendar", "calendar-date-range", "clipboard", "clipboard-document", "folder-arrow-down",
    "folder-minus", "folder-open", "folder-plus", "inbox-arrow-down", "inbox-stack", "printer",
    # Documents & charts
    "chart-bar-square", "document", "document-arrow-down", "document-arrow-up",
    "document-chart-bar", "document-check", "document-currency-bangladeshi",
    "document-currency-dollar", "document-currency-euro", "document-currency-pound",
    "document-currency-rupee", "document-currency-yen", "document-duplicate",
    "document-magnifying-glass", "document-minus", "document-plus", "presentation-chart-bar",
    # Money & shopping
    "currency-bangladeshi", "currency-pound", "currency-rupee", "currency-yen", "percent-badge",
    "receipt-refund",
    # Devices & connectivity
    "battery-0", "battery-100", "battery-50", "bolt-slash", "cloud-arrow-down", "cloud-arrow-up",
    "power", "server-stack", "signal-slash",
    # Media & playback
    "backward", "forward", "gif", "pause", "pause-circle", "play-pause", "queue-list",
    "speaker-x-mark", "stop", "stop-circle", "video-camera-slash",
    # Tools & privacy
    "adjustments-horizontal", "adjustments-vertical", "cog-8-tooth", "cursor-arrow-ripple",
    "eye-dropper", "eye-slash", "lock-open", "magnifying-glass", "magnifying-glass-minus",
    "magnifying-glass-plus", "viewfinder-circle", "wrench",
    # Layout & windows
    "bars-2", "bars-3", "bars-3-bottom-left", "bars-3-bottom-right", "bars-3-center-left",
    "bars-4", "bars-arrow-down", "bars-arrow-up", "rectangle-group", "square-2-stack",
    "square-3-stack-3d", "view-columns", "window",
    # Editing & code
    "backspace", "bold", "code-bracket-square", "divide", "equals", "h1", "h2", "h3", "hashtag",
    "italic", "link", "link-slash", "list-bullet", "numbered-list", "pencil", "slash",
    "strikethrough", "underline", "variable",
    # Actions & status
    "check", "check-circle", "ellipsis-horizontal", "ellipsis-horizontal-circle",
    "ellipsis-vertical", "exclamation-circle", "exclamation-triangle", "information-circle",
    "minus", "minus-circle", "no-symbol", "plus", "plus-circle", "question-mark-circle", "share",
    "trash", "x-circle", "x-mark",
    # Arrows & chevrons
    "arrow-down", "arrow-down-circle", "arrow-down-left", "arrow-down-on-square",
    "arrow-down-on-square-stack", "arrow-down-right", "arrow-down-tray", "arrow-left",
    "arrow-left-circle", "arrow-left-end-on-rectangle", "arrow-left-start-on-rectangle",
    "arrow-long-down", "arrow-long-left", "arrow-long-right", "arrow-long-up", "arrow-path",
    "arrow-path-rounded-square", "arrow-right", "arrow-right-circle",
    "arrow-right-end-on-rectangle", "arrow-right-start-on-rectangle", "arrow-top-right-on-square",
    "arrow-trending-down", "arrow-turn-down-left", "arrow-turn-down-right",
    "arrow-turn-left-down", "arrow-turn-left-up", "arrow-turn-right-down", "arrow-turn-right-up",
    "arrow-turn-up-left", "arrow-turn-up-right", "arrow-up", "arrow-up-circle", "arrow-up-left",
    "arrow-up-on-square", "arrow-up-on-square-stack", "arrow-up-right", "arrow-up-tray",
    "arrow-uturn-down", "arrow-uturn-left", "arrow-uturn-right", "arrow-uturn-up",
    "arrows-pointing-in", "arrows-pointing-out", "arrows-right-left", "arrows-up-down",
    "chevron-double-down", "chevron-double-left", "chevron-double-right", "chevron-double-up",
    "chevron-down", "chevron-left", "chevron-right", "chevron-up", "chevron-up-down",
]]

# The original Phi slugs "play" and "cog" already identify other artwork.
ICONS += [
    ("play-plain", "play"),
    ("cog-plain", "cog"),
]

CONTENTS_JSON = """{{
  "images" : [
    {{
      "filename" : "{light}",
      "idiom" : "universal"
    }},
    {{
      "appearances" : [
        {{
          "appearance" : "luminosity",
          "value" : "dark"
        }}
      ],
      "filename" : "{dark}",
      "idiom" : "universal"
    }}
  ],
  "info" : {{
    "author" : "xcode",
    "version" : 1
  }},
  "properties" : {{
    "preserves-vector-representation" : true
  }}
}}
"""


def load_heroicons(source: str | None) -> dict[str, str]:
    """Map Heroicons name to its 20/solid SVG text."""
    if source and Path(source).is_dir():
        return {path.stem: path.read_text() for path in Path(source).glob("*.svg")}

    if source:
        data = Path(source).read_bytes()
    else:
        with urllib.request.urlopen(DEFAULT_SOURCE_URL) as response:
            data = response.read()

    icons: dict[str, str] = {}
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
        for member in archive.getmembers():
            if member.isfile() and member.name.startswith(TARBALL_ICON_DIR) and member.name.endswith(".svg"):
                name = member.name[len(TARBALL_ICON_DIR):-len(".svg")]
                if "/" not in name:
                    icons[name] = archive.extractfile(member).read().decode()
    return icons


def phi_svg(heroicon_svg: str, fill: str) -> str:
    paths = re.findall(r"<path\b[^>]*/>", heroicon_svg)
    if not paths:
        raise ValueError("no <path> elements found")
    lines = [path.replace("<path ", f'<path fill="{fill}" ', 1) for path in paths]
    return (
        '<svg width="20" height="20" viewBox="0 0 20 20" fill="none" xmlns="http://www.w3.org/2000/svg">\n'
        '<g transform="translate(2 2) scale(0.8)">\n'
        + "\n".join(lines)
        + "\n</g>\n</svg>\n"
    )


def write_image_set(output: Path, slug: str, heroicon_svg: str) -> None:
    asset = f"phi-icon-{slug}"
    image_set = output / f"{asset}.imageset"
    image_set.mkdir(parents=True, exist_ok=True)
    for stale in image_set.glob("*.svg"):
        stale.unlink()
    (image_set / f"{asset}.svg").write_text(phi_svg(heroicon_svg, "black"))
    (image_set / f"{asset}-dark.svg").write_text(phi_svg(heroicon_svg, "white"))
    (image_set / "Contents.json").write_text(
        CONTENTS_JSON.format(light=f"{asset}.svg", dark=f"{asset}-dark.svg")
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--source",
        help="Heroicons npm tarball (.tgz) or a folder of 20/solid SVGs. "
        f"Defaults to downloading heroicons {HEROICONS_VERSION} from npm.",
    )
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT)
    args = parser.parse_args()

    heroicons = load_heroicons(args.source)
    missing = sorted({name for _, name in ICONS} - heroicons.keys())
    if missing:
        print(f"Missing from source: {', '.join(missing)}", file=sys.stderr)
        return 1
    slugs = [slug for slug, _ in ICONS]
    if len(slugs) != len(set(slugs)):
        print("Duplicate asset slugs in ICONS", file=sys.stderr)
        return 1

    for slug, name in ICONS:
        write_image_set(args.output, slug, heroicons[name])
    print(f"Wrote {len(ICONS)} image sets to {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
