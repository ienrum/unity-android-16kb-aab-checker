# unity-android-16kb-aab-checker

Single-file Bash CLI that verifies Google Play 16 KB memory page-size compliance, `targetSdkVersion` (API 35+), and archive signatures on Android App Bundles (`.aab`) and APKs (`.apk`) built with Unity 2022.3 LTS or Unity 6.

## Why this exists

Google Play requires 64-bit native libraries (`.so`) inside Android 15/16 apps to satisfy 16 KB page alignment (`PT_LOAD p_align >= 16384`, plus 16 KB ZIP offset alignment for uncompressed native libraries in the served `arm64-v8a` split APK).

Unity 2022.3 LTS installs commonly ship with Android `build-tools` 34, whose `zipalign` binary does not support the `-P 16` flag. `check-aab-16kb.sh` avoids that gap using Python 3 standard-library parsers for both ELF64 program headers and ZIP local file headers, with no NDK `readelf` dependency.

## What it checks

1. **Archive signature:** `apksigner` for `.apk`, `jarsigner` for `.aab` (bypassable in CI with `--allow-unsigned`).
2. **Manifest SDK levels:** `minSdkVersion`, `targetSdkVersion` (default minimum `35`), and `android:extractNativeLibs` via `bundletool` (`.aab`) or `aapt2` (`.apk`).
3. **64-bit ELF `PT_LOAD` alignment:** Inspects every `base/lib/*/*.so` (or `lib/*/*.so`) and fails if any 64-bit library reports `p_align < 16384` (`0x4000`).
4. **16 KB ZIP offset alignment:** Generates a served `arm64-v8a` split APK with `bundletool build-apks` (when available), runs `zipalign -c -P 16` if supported, and always verifies that each `.so` entry is `ZIP_STORED` and starts at an offset divisible by `16384` when `extractNativeLibs != true`.

## Requirements

- Linux, macOS, or Windows WSL2 with `bash`, `python3`, and `unzip`
- Java + `bundletool-all-*.jar` for `.aab` manifest inspection and served split-APK generation (auto-detected if present in `~/Unity/tools/`, or passed via `--bundletool`)
- Android SDK `build-tools` for `apksigner`, `aapt2`, and `zipalign` (auto-detected via `ANDROID_SDK`, `ANDROID_HOME`, `ANDROID_SDK_ROOT`, or `--sdk`)

## Usage

```bash
chmod +x check-aab-16kb.sh

# Release AAB (Unity 2022.3 LTS / Unity 6)
./check-aab-16kb.sh path/to/game-release.aab

# Custom bundletool and API 36 minimum
./check-aab-16kb.sh path/to/game-release.aab \
  --bundletool /opt/bundletool-all-1.18.3.jar \
  --min-target-sdk 36

# Unsigned CI artifact check
./check-aab-16kb.sh path/to/debug.apk --allow-unsigned
```

### GitHub Actions example

```yaml
- name: Verify 16 KB page alignment
  env:
    BUNDLETOOL_JAR: ${{ runner.temp }}/bundletool-all-1.18.3.jar
  run: ./check-aab-16kb.sh Builds/Android/app-release.aab
```

## Exit codes

| Code | Meaning |
|---:|---|
| `0` | All checks passed (`targetSdk`, signature, 64-bit ELF `p_align >= 16384`, and 16 KB ZIP alignment) |
| `1` | One or more compliance checks failed |
| `2` | Invalid CLI usage or missing input file |

## License

MIT. See [LICENSE](LICENSE).
