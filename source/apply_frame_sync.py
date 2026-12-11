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

    # Books originally used the boolean pdfrx darkMode API. pdfrx 3.7.0
    # changed it to PdfDarkModeSettings; apply this narrow compatibility patch
    # only to the reconstructed integration source, not the Books base branch.
    compatibility_patch_path = (
        ROOT / "source" / "patches" / "0038-pdfrx-dark-mode-settings.patch.gz.b64"
    )
    compatibility_sha256 = (
        "a3918488d18e86e9982d31d63445be39e26dea6b6836d833718fceb3982a2597"
    )
    try:
        compatibility_compressed = base64.b64decode(
            compatibility_patch_path.read_text(encoding="ascii").strip(),
            validate=True,
        )
    except (OSError, UnicodeError, ValueError) as exc:
        raise SystemExit(f"Invalid pdfrx compatibility patch payload: {exc}") from exc

    compatibility_actual = hashlib.sha256(compatibility_compressed).hexdigest()
    if compatibility_actual != compatibility_sha256:
        raise SystemExit(
            f"pdfrx compatibility patch checksum mismatch: {compatibility_actual}"
        )

    try:
        compatibility_data = gzip.decompress(compatibility_compressed)
    except (OSError, EOFError) as exc:
        raise SystemExit(f"pdfrx compatibility patch is not valid gzip data: {exc}") from exc

    compatibility_result = subprocess.run(
        ["patch", "-d", str(app), "-p1"],
        input=compatibility_data,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    print(compatibility_result.stdout.decode("utf-8", errors="replace"), end="")
    if compatibility_result.returncode:
        raise SystemExit(
            "Failed to apply pdfrx compatibility patch "
            f"(exit {compatibility_result.returncode})."
        )

    analyzer_patch_path = (
        ROOT / "source" / "patches" / "0039-analyzer-info-gate.patch.gz.b64"
    )
    analyzer_patch_sha256 = (
        "80fdd8ea6300da17a8e3695c0a4ca8ff3d6edc7e162c20e6afd040bf51bf7b4f"
    )
    try:
        analyzer_compressed = base64.b64decode(
            analyzer_patch_path.read_text(encoding="ascii").strip(),
            validate=True,
        )
    except (OSError, UnicodeError, ValueError) as exc:
        raise SystemExit(f"Invalid analyzer gate patch payload: {exc}") from exc

    analyzer_actual = hashlib.sha256(analyzer_compressed).hexdigest()
    if analyzer_actual != analyzer_patch_sha256:
        raise SystemExit(f"Analyzer gate patch checksum mismatch: {analyzer_actual}")

    try:
        analyzer_data = gzip.decompress(analyzer_compressed)
    except (OSError, EOFError) as exc:
        raise SystemExit(f"Analyzer gate patch is not valid gzip data: {exc}") from exc

    analyzer_result = subprocess.run(
        ["patch", "-d", str(app), "-p1"],
        input=analyzer_data,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    print(analyzer_result.stdout.decode("utf-8", errors="replace"), end="")
    if analyzer_result.returncode:
        raise SystemExit(
            f"Failed to apply analyzer gate patch (exit {analyzer_result.returncode})."
        )

    sPM_patch_path = (
        ROOT / "source" / "patches" / "0040-disable-swift-package-manager.patch.gz.b64"
    )
    sPM_patch_sha256 = (
        "4665f8e8a7d8cffbeb2c326645d0922234bc8031866f2faded6eaff54f57a348"
    )
    try:
        sPM_compressed = base64.b64decode(
            sPM_patch_path.read_text(encoding="ascii").strip(),
            validate=True,
        )
    except (OSError, UnicodeError, ValueError) as exc:
        raise SystemExit(f"Invalid Swift Package Manager compatibility patch: {exc}") from exc

    sPM_actual = hashlib.sha256(sPM_compressed).hexdigest()
    if sPM_actual != sPM_patch_sha256:
        raise SystemExit(f"Swift Package Manager patch checksum mismatch: {sPM_actual}")

    try:
        sPM_data = gzip.decompress(sPM_compressed)
    except (OSError, EOFError) as exc:
        raise SystemExit(f"Swift Package Manager patch is not valid gzip data: {exc}") from exc

    sPM_result = subprocess.run(
        ["patch", "-d", str(app), "-p1"],
        input=sPM_data,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        check=False,
    )
    print(sPM_result.stdout.decode("utf-8", errors="replace"), end="")
    if sPM_result.returncode:
        raise SystemExit(
            "Failed to apply Swift Package Manager compatibility patch "
            f"(exit {sPM_result.returncode})."
        )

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

    print("FRAME Sync Books integration applied; app patches 0037/0038/0039/0040, package and shared test fixture verified.")


if __name__ == "__main__":
    main()
