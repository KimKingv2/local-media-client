# Flutter source bundle

The base Flutter project is stored as eight base64 text fragments in `parts/`. Tracked patch files under `patches/` add the WebDAV source, catalogue, native MediaKit playback integration, Books reader, and later playback/scanner/UI and reliability fixes.

From the repository root, reconstruct the Books-enabled source with:

```bash
python3 source/reconstruct_source.py --output local-media-client
```

To include the FRAME Sync Books integration, run the second stage:

```bash
python3 source/apply_frame_sync.py --app-src local-media-client
```

The second stage verifies the compressed patch SHA-256 values, applies patch 0037 for the schema-v7 Books progress integration, applies patch 0038 for the `pdfrx` 3.7 dark-mode API migration, applies patch 0039 so preview scripts fail on analyzer warnings/errors but tolerate existing info-only diagnostics, applies patch 0040 to disable Swift Package Manager for this project (using the compatible CocoaPods build path for the existing macOS WebView beta plugin), and copies the independently tested `packages/frame_sync` package plus shared crypto fixture into the reconstructed Flutter project. Its output directory must be the clean directory created by the reconstruction command.

The Android and macOS FRAME Sync integration workflow runs both stages before package tests and platform preview builds. Do not treat the base archive alone as the latest app source.
