#!/usr/bin/env python3
"""Write a Finder .DS_Store for a mounted DMG volume without Finder Automation."""
import os
import sys
from ds_store import DSStore
from mac_alias import Alias

def main():
    if len(sys.argv) < 3:
        sys.exit("Usage: make-dmg-dsstore.py <mount_dir> <app_name.app>")
    mount_dir = sys.argv[1]
    app_bundle = sys.argv[2]
    bg_path = os.path.join(mount_dir, ".background", "background.tiff")
    ds_path = os.path.join(mount_dir, ".DS_Store")

    if os.path.exists(ds_path):
        os.remove(ds_path)

    alias = Alias.for_file(bg_path)

    with DSStore.open(ds_path, "w+") as d:
        # Window geometry & chrome (600x360 canvas + titlebar)
        d["."]["vSrn"] = ("long", 1)
        d["."]["vstl"] = ("type", b"icnv")
        d["."]["bwsp"] = {
            "ContainerShowSidebar": False,
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
            "WindowBounds": "{{240, 260}, {600, 388}}",
        }
        d["."]["icvp"] = {
            "arrangeBy": "none",
            "backgroundColorBlue": 0.969,
            "backgroundColorGreen": 0.961,
            "backgroundColorRed": 0.961,
            "backgroundImageAlias": alias.to_bytes(),
            "backgroundType": 2,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": 108.0,
            "labelOnBottom": True,
            "showIconPreview": True,
            "showItemInfo": False,
            "textSize": 13.0,
            "viewOptionsVersion": 1,
        }
        # Exact icon coordinates aligned with the two flat white slots
        d[app_bundle]["Iloc"] = (168, 174)
        d["Applications"]["Iloc"] = (432, 174)

    print(f"Wrote styled .DS_Store to {ds_path}")

if __name__ == "__main__":
    main()
