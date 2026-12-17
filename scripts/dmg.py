# /// script
# requires-python = ">=3.11"
# dependencies = ["dmgbuild==2.0.0", "ds-store==1.3.4", "mac-alias==2.2.4"]
# ///
import sys
from pathlib import Path

from dmgbuild import build_dmg
from ds_store import DSStore

settings = {
    "format": "UDZO",
    "icon": "AppBundle/QK65.icns",
    "files": [".build/QK65 Config.app", ("LICENSE", "LICENSE.txt")],
    "symlinks": {"Applications": "/Applications"},
    "hide": ["LICENSE.txt"],
    "background": "AppBundle/Installer/background.tiff",
    "window_rect": ((180, 160), (664, 420)),
    "icon_size": 128,
    "text_size": 16,
    "icon_locations": {"QK65 Config.app": (166, 144), "Applications": (498, 144)},
}


def verify(mount):
    with DSStore.open(str(Path(mount) / ".DS_Store"), "r") as store:
        window = store["."]["bwsp"]
        view = store["."]["icvp"]
        origin, size = settings["window_rect"]
        bounds = f"{{{{{origin[0]}, {origin[1]}}}, {{{size[0]}, {size[1]}}}}}"
        if window["WindowBounds"] != bounds or window["ShowToolbar"]:
            raise ValueError(f"Unexpected Finder window: {window}")
        if view["backgroundType"] != 2 or not view["backgroundImageAlias"]:
            raise ValueError("Missing Finder background")
        if view["iconSize"] != settings["icon_size"] or view["textSize"] != settings["text_size"]:
            raise ValueError("Unexpected Finder icon or label size")
        for item, point in settings["icon_locations"].items():
            if store[item]["Iloc"] != point:
                raise ValueError(f"Unexpected Finder position for {item}")


if __name__ == "__main__":
    action, path = sys.argv[1:]
    if action == "build":
        build_dmg(path, "QK65 Config", settings=settings)
    elif action == "verify":
        verify(path)
    else:
        raise SystemExit("Expected build or verify")
