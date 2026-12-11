#!/usr/bin/env python3
"""Apply the FRAME Sync Books integration patch and vendor the tested Dart package."""
from __future__ import annotations

import argparse
import base64
import gzip
import hashlib
import shutil
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCH_PATH = ROOT / "source" / "patches" / "0037-frame-sync-books-progress.patch.gz.b64"
PACKAGE_SOURCE = ROOT / "packages" / "frame_sync"
PATCH_SHA256 = "0e9069233c14591dd852bdc859f0823a420d5138cb19db1a7304a662f7984ce2"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-src", type=Path, required=True)
    args = parser.parse_args()

    app = args.app_src.resolve()
    if not app.is_dir() or not (app / "pubspec.yaml").is_file():
        raise SystemExit(f"Not a reconstructed Flutter project: {app}")
    if not PACKAGE_SOURCE.is_dir():
        raise SystemExit(f"FRAME Sync package is missing: {PACKAGE_SOURCE}")

    package_target = app / "packages" / "frame_sync"
    if package_target.exists():
        raise SystemExit(f"Refusing to overwrite an existing package: {package_target}")

    try:
        compressed = base64.b64decode(PATCH_PATH.read_text(encoding="ascii").strip(), validate=True)
    except (OSError, UnicodeError, ValueError) as exc:
        raise SystemExit(f"Invalid FRAME Sync Books patch payload: {exc}") from exc

    actual = hashlib.sha256(compressed).hexdigest()
    if actual != PATCH_SHA256:
        raise SystemExit(f"FRAME Sync Books patch checksum mismatch: {actual}")

    try:
        patch_data = gzip.decompress(compressed)
    except (OSError, EOFError) as exc:
        raise SystemExit(f"FRAME Sync Books patch is not valid gzip data: {exc}") from exc

    result = subprocess.run(
        ["patch", "-d", str(app), "-p1"],
        input=patch_data,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    print(result.stdout.decode("utf-8", errors="replace"), end="")
    if result.returncode:
        raise SystemExit(f"Failed to apply FRAME Sync Books patch (exit {result.returncode}).")

    package_target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(PACKAGE_SOURCE, package_target)
    if "frame_sync:" not in (app / "pubspec.yaml").read_text(encoding="utf-8"):
        raise SystemExit("The integration patch did not add the frame_sync path dependency.")
    if not (package_target / "pubspec.yaml").is_file():
        raise SystemExit("The copied FRAME Sync Dart package is incomplete.")

    # The package crypto test deliberately reads the shared repository fixture
    # through ../../docs/sync/fixtures. Recreate that relative path inside the
    # reconstructed Flutter source tree so package tests remain self-contained.
    fixture_source = ROOT / "source" / "fixtures" / "crypto-segment-v1.json"
    fixture_target = app / "docs" / "sync" / "fixtures" / "crypto-segment-v1.json"
    if not fixture_source.is_file():
        raise SystemExit(f"Shared FRAME Sync fixture is missing: {fixture_source}")
    fixture_target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(fixture_source, fixture_target)

    print("FRAME Sync Books integration applied; package and shared test fixture copied, patch checksum verified.")


if __name__ == "__main__":
    main()
