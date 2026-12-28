#!/usr/bin/env python3
"""Check the arm64 image actually shipped to TestFlight, not a simulator or a log."""
from pathlib import Path
import plistlib
import sys
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "TrioPlusCGM/scripts"))
from app_manifest import GS1_CLASSES, PLUGINS, SEAMS, native_classes


def check(ipa):
    with zipfile.ZipFile(ipa) as archive, tempfile.TemporaryDirectory() as folder:
        root = "Payload/Trio.app/"
        executable = root + "Trio"
        info = root + "Info.plist"
        if any(archive.namelist().count(p) != 1 for p in (info, executable)):
            raise SystemExit("Expected one Trio executable and one Info.plist")
        metadata = plistlib.loads(archive.read(info))
        if metadata["CFBundleExecutable"] != "Trio" or metadata["DTPlatformName"] != "iphoneos":
            raise SystemExit("Expected a device archive")
        if "bluetooth-central" not in metadata["UIBackgroundModes"] or not metadata.get("NSBluetoothAlwaysUsageDescription"):
            raise SystemExit("Missing Bluetooth declarations")
        # A successful Xcode build can still contain stale versions on embedded targets.
        version_keys = ("CFBundleShortVersionString", "CFBundleVersion")
        watch = root + "Watch/Trio Watch App.app/"
        embedded = {
            root + "PlugIns/LiveActivityExtension.appex/Info.plist": ".LiveActivity",
            watch + "Info.plist": ".watchkitapp",
            watch + "PlugIns/Trio Watch Complication Extension.appex/Info.plist": ".watchkitapp.TrioWatchComplication",
        }
        for path, suffix in embedded.items():
            if archive.namelist().count(path) != 1:
                raise SystemExit("Missing or repeated embedded bundle: " + suffix)
            child = plistlib.loads(archive.read(path))
            if child.get("CFBundleIdentifier") != metadata["CFBundleIdentifier"] + suffix:
                raise SystemExit("Incorrect embedded bundle identifier: " + suffix)
            if any(not metadata.get(k) or child.get(k) != metadata[k] for k in version_keys):
                raise SystemExit("Mismatched embedded version or build number: " + suffix)
        print("All four bundle identifiers, versions and build numbers are consistent.")
        binary = Path(folder) / "Trio"
        data = archive.read(executable)
        binary.write_bytes(data)
        if native_classes(binary) != GS1_CLASSES:
            raise SystemExit("Missing GS1Native classes in the arm64 app")
        for marker in PLUGINS:
            if marker not in data:
                raise SystemExit("Missing driver: " + marker.decode())
        for marker in SEAMS:
            if marker in data:
                raise SystemExit("Found a test hook: " + marker.decode())
        print("Device archive contains Walnut, CGM drivers and all three GS1Native classes.")


if __name__ == "__main__":
    check(sys.argv[1])
