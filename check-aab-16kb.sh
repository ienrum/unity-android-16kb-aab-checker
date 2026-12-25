#!/usr/bin/env bash
# Self-contained Android 15/16 readiness & 16 KB page-size verifier for Unity .aab and .apk builds.
# Checks:
#   1. Signature verification (jarsigner / apksigner)
#   2. Manifest inspection (minSdkVersion, targetSdkVersion >= 35, extractNativeLibs)
#   3. ELF PT_LOAD alignment >= 16384 (2**14 / 0x4000) for all 64-bit native .so libraries
#   4. 16 KB uncompressed .so ZIP alignment (zipalign -c -P 16 when build-tools 35+ is present,
#      plus built-in version-independent ZIP local-header offset % 16384 == 0 verifier)
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: check-aab-16kb.sh <path/to/app.aab|app.apk> [options]

Options:
  --min-target-sdk <N>   Minimum required targetSdkVersion (default: 35).
  --allow-unsigned       Do not fail on unsigned debug/CI artifacts.
  --bundletool <jar>     Path to bundletool-all-*.jar (auto-detected if omitted).
  --sdk <dir>            Android SDK path (used to locate zipalign / apksigner / aapt2).
  --java <bin>           Java executable path (auto-detected via JAVA_HOME or Unity OpenJDK).
  -h, --help             Show this help message and exit.

Exit Codes:
  0  All checks passed (16 KB ELF, 16 KB zip alignment, targetSdk >= 35, signature).
  1  One or more compliance checks failed.
  2  Invalid CLI usage or missing input file.
EOF
}

TARGET_FILE=""
MIN_TARGET_SDK=35
ALLOW_UNSIGNED=0
BUNDLETOOL_JAR="${BUNDLETOOL_JAR:-}"
ANDROID_SDK_DIR="${ANDROID_SDK:-${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}}"
JAVA_BIN="${JAVA:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --min-target-sdk) MIN_TARGET_SDK="$2"; shift 2 ;;
    --allow-unsigned) ALLOW_UNSIGNED=1; shift ;;
    --bundletool) BUNDLETOOL_JAR="$2"; shift 2 ;;
    --sdk) ANDROID_SDK_DIR="$2"; shift 2 ;;
    --java) JAVA_BIN="$2"; shift 2 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *)
      if [[ -z "$TARGET_FILE" ]]; then
        TARGET_FILE="$1"; shift
      else
        echo "Unexpected extra argument: $1" >&2; usage >&2; exit 2
      fi
      ;;
  esac
done

if [[ -z "$TARGET_FILE" ]]; then
  echo "ERROR: Input .aab or .apk path is required." >&2
  usage >&2
  exit 2
fi

if [[ ! -f "$TARGET_FILE" ]]; then
  echo "ERROR: File not found: $TARGET_FILE" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "ERROR: python3 is required for ELF/ZIP inspection." >&2
  exit 2
fi

if ! command -v unzip >/dev/null 2>&1; then
  echo "ERROR: unzip is required." >&2
  exit 2
fi

ABS_INPUT="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$TARGET_FILE")"
EXT="${ABS_INPUT##*.}"
EXT_LOWER="$(echo "$EXT" | tr '[:upper:]' '[:lower:]')"

if [[ "$EXT_LOWER" != "aab" && "$EXT_LOWER" != "apk" ]]; then
  echo "ERROR: Unsupported file extension .$EXT (expected .aab or .apk)" >&2
  exit 2
fi

# Auto-detect Android SDK and OpenJDK from environment or common Unity Hub paths
if [[ -z "$ANDROID_SDK_DIR" ]]; then
  for cand in "$HOME"/Unity/Hub/Editor/*/Editor/Data/PlaybackEngines/AndroidPlayer/SDK "$HOME/Android/Sdk"; do
    if [[ -d "$cand" ]]; then
      ANDROID_SDK_DIR="$cand"
      break
    fi
  done
fi

if [[ -z "$JAVA_BIN" ]]; then
  if [[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]]; then
    JAVA_BIN="$JAVA_HOME/bin/java"
  elif command -v java >/dev/null 2>&1; then
    JAVA_BIN="$(command -v java)"
  else
    for cand in "$HOME"/Unity/Hub/Editor/*/Editor/Data/PlaybackEngines/AndroidPlayer/OpenJDK/bin/java; do
      if [[ -x "$cand" ]]; then
        JAVA_BIN="$cand"
        break
      fi
    done
  fi
fi

JARSIGNER_BIN="$(command -v jarsigner 2>/dev/null || true)"
if [[ -z "$JARSIGNER_BIN" && -n "$JAVA_BIN" ]]; then
  MAYBE_JS="$(dirname "$JAVA_BIN")/jarsigner"
  [[ -x "$MAYBE_JS" ]] && JARSIGNER_BIN="$MAYBE_JS"
fi

ZIPALIGN_BIN=""
APKSIGNER_BIN=""
AAPT2_BIN=""
if [[ -n "$ANDROID_SDK_DIR" && -d "$ANDROID_SDK_DIR/build-tools" ]]; then
  LATEST_BT="$(ls -d "$ANDROID_SDK_DIR"/build-tools/* 2>/dev/null | sort -V | tail -n 1 || true)"
  if [[ -n "$LATEST_BT" ]]; then
    [[ -x "$LATEST_BT/zipalign" ]] && ZIPALIGN_BIN="$LATEST_BT/zipalign"
    [[ -x "$LATEST_BT/apksigner" ]] && APKSIGNER_BIN="$LATEST_BT/apksigner"
    [[ -x "$LATEST_BT/aapt2" ]] && AAPT2_BIN="$LATEST_BT/aapt2"
  fi
fi

if [[ -z "$BUNDLETOOL_JAR" ]]; then
  for cand in "$HOME"/Unity/tools/bundletool-all-*.jar "$HOME"/.local/share/bundletool/bundletool-all-*.jar /usr/local/lib/bundletool*.jar; do
    if [[ -f "$cand" ]]; then
      BUNDLETOOL_JAR="$cand"
    fi
  done
fi

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

FAIL_COUNT=0
WARN_COUNT=0
fail() { echo "[FAIL] $*" >&2; FAIL_COUNT=$((FAIL_COUNT + 1)); }
warn() { echo "[WARN] $*"; WARN_COUNT=$((WARN_COUNT + 1)); }
pass() { echo "[PASS] $*"; }
info() { echo "[INFO] $*"; }

echo "============================================================"
echo "unity-android-16kb-aab-checker — 16 KB & Play Compliance Verifier"
echo "File: $ABS_INPUT"
echo "============================================================"

# ------------------------------------------------------------------
# 1. Signature Verification
# ------------------------------------------------------------------
echo ""
echo "== 1. Signature Verification"
if [[ "$EXT_LOWER" == "apk" && -n "$APKSIGNER_BIN" ]]; then
  if "$APKSIGNER_BIN" verify --print-certs "$ABS_INPUT" > "$WORKDIR/sig.txt" 2>&1; then
    pass "APK signature verified via apksigner"
  else
    if [[ "$ALLOW_UNSIGNED" -eq 1 ]]; then
      warn "APK is unsigned (--allow-unsigned enabled)"
    else
      cat "$WORKDIR/sig.txt" >&2
      fail "APK signature verification failed"
    fi
  fi
elif [[ -n "$JARSIGNER_BIN" ]]; then
  if "$JARSIGNER_BIN" -verify "$ABS_INPUT" > "$WORKDIR/sig.txt" 2>&1; then
    if grep -qi "jar verified" "$WORKDIR/sig.txt"; then
      pass "Archive signature verified via jarsigner"
    else
      head -n 30 "$WORKDIR/sig.txt" >&2
      fail "Archive signature verification did not report 'jar verified'"
    fi
  else
    if [[ "$ALLOW_UNSIGNED" -eq 1 ]]; then
      warn "Archive is unsigned or unverified (--allow-unsigned enabled)"
    else
      head -n 30 "$WORKDIR/sig.txt" >&2
      fail "Archive is not validly signed"
    fi
  fi
else
  warn "Neither jarsigner nor apksigner found; skipping signature verification"
fi

# ------------------------------------------------------------------
# 2. Manifest Inspection (minSdk, targetSdk >= 35)
# ------------------------------------------------------------------
echo ""
echo "== 2. Manifest & Target SDK ($MIN_TARGET_SDK+)"
MANIFEST_XML=""
EXTRACT_NATIVE_LIBS=""

if [[ "$EXT_LOWER" == "aab" ]]; then
  if [[ -n "$BUNDLETOOL_JAR" && -f "$BUNDLETOOL_JAR" && -n "$JAVA_BIN" ]]; then
    if "$JAVA_BIN" -jar "$BUNDLETOOL_JAR" dump manifest --bundle "$ABS_INPUT" > "$WORKDIR/manifest.xml" 2>/dev/null; then
      MANIFEST_XML="$WORKDIR/manifest.xml"
    else
      warn "bundletool failed to dump AAB manifest"
    fi
  else
    warn "bundletool or java not found; skipping AAB manifest & split-APK generation (set --bundletool or BUNDLETOOL_JAR)"
  fi
elif [[ "$EXT_LOWER" == "apk" && -n "$AAPT2_BIN" ]]; then
  if "$AAPT2_BIN" dump xmltree "$ABS_INPUT" --file AndroidManifest.xml > "$WORKDIR/apk_manifest.txt" 2>/dev/null; then
    info "Extracted APK manifest tree via aapt2"
    PKG_LINE="$(grep -E 'A: package=' "$WORKDIR/apk_manifest.txt" | head -n1 || true)"
    MIN_SDK="$(grep -A2 'android:minSdkVersion' "$WORKDIR/apk_manifest.txt" | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | tail -n1 || true)"
    TARGET_SDK="$(grep -A2 'android:targetSdkVersion' "$WORKDIR/apk_manifest.txt" | grep -oE '0x[0-9a-fA-F]+|[0-9]+' | tail -n1 || true)"
    [[ "$MIN_SDK" == 0x* ]] && MIN_SDK=$((MIN_SDK))
    [[ "$TARGET_SDK" == 0x* ]] && TARGET_SDK=$((TARGET_SDK))
    info "Manifest: $PKG_LINE minSdk=${MIN_SDK:-unset} targetSdk=${TARGET_SDK:-unset}"
    if [[ -n "$TARGET_SDK" && "$TARGET_SDK" -ge "$MIN_TARGET_SDK" ]]; then
      pass "targetSdkVersion=$TARGET_SDK (>= $MIN_TARGET_SDK)"
    elif [[ -n "$TARGET_SDK" ]]; then
      fail "targetSdkVersion=$TARGET_SDK (< required $MIN_TARGET_SDK)"
    fi
  fi
fi

if [[ -n "$MANIFEST_XML" ]]; then
  PKG_NAME="$(grep -oE 'package="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/package="//; s/"$//' || true)"
  VER_CODE="$(grep -oE 'android:versionCode="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/.*="//; s/"$//' || true)"
  VER_NAME="$(grep -oE 'android:versionName="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/.*="//; s/"$//' || true)"
  MIN_SDK="$(grep -oE 'android:minSdkVersion="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/.*="//; s/"$//' || true)"
  TARGET_SDK="$(grep -oE 'android:targetSdkVersion="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/.*="//; s/"$//' || true)"
  EXTRACT_NATIVE_LIBS="$(grep -oE 'android:extractNativeLibs="[^"]+"' "$MANIFEST_XML" | head -n1 | sed 's/.*="//; s/"$//' || true)"

  info "package=${PKG_NAME:-unknown} versionName=${VER_NAME:-?} versionCode=${VER_CODE:-?} minSdk=${MIN_SDK:-unset} targetSdk=${TARGET_SDK:-unset} extractNativeLibs=${EXTRACT_NATIVE_LIBS:-unset}"

  if [[ -n "$TARGET_SDK" ]]; then
    if [[ "$TARGET_SDK" -ge "$MIN_TARGET_SDK" ]]; then
      pass "targetSdkVersion=$TARGET_SDK (>= $MIN_TARGET_SDK)"
    else
      fail "targetSdkVersion=$TARGET_SDK is below required $MIN_TARGET_SDK"
    fi
  else
    fail "android:targetSdkVersion missing in manifest"
  fi

  if [[ -n "$MIN_SDK" ]]; then
    if [[ "$MIN_SDK" -ge 23 ]]; then
      pass "minSdkVersion=$MIN_SDK"
    else
      warn "minSdkVersion=$MIN_SDK (24+ recommended for modern Unity/AdMob/Firebase)"
    fi
  fi

fi

# ------------------------------------------------------------------
# 3. Native ELF .so 16 KB PT_LOAD Segment Alignment (p_align >= 16384 / 0x4000)
# ------------------------------------------------------------------
echo ""
echo "== 3. Native ELF .so PT_LOAD Alignment (>= 16384 / 2**14 / 0x4000)"
mkdir -p "$WORKDIR/extracted"
if [[ "$EXT_LOWER" == "aab" ]]; then
  unzip -q "$ABS_INPUT" 'base/lib/*' -d "$WORKDIR/extracted" 2>/dev/null || true
else
  unzip -q "$ABS_INPUT" 'lib/*' -d "$WORKDIR/extracted" 2>/dev/null || true
fi

mapfile -t SO_FILES < <(find "$WORKDIR/extracted" -type f -name '*.so' | sort)
if [[ "${#SO_FILES[@]}" -eq 0 ]]; then
  warn "No .so native libraries found in archive"
else
  if python3 - "${SO_FILES[@]}" <<'PY'
import struct
import sys

REQUIRED_ALIGN = 16384  # 2**14 (0x4000)

def read_pt_load_aligns(path):
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF":
        raise ValueError(f"Not an ELF file: {path}")
    ei_class = data[4]
    is_64 = (ei_class == 2)
    endian = "<" if data[5] == 1 else ">"
    if is_64:
        e_phoff, = struct.unpack_from(endian + "Q", data, 0x20)
        e_phentsize, e_phnum = struct.unpack_from(endian + "HH", data, 0x36)
        align_offset = 48
        align_fmt = endian + "Q"
    else:
        e_phoff, = struct.unpack_from(endian + "I", data, 0x1C)
        e_phentsize, e_phnum = struct.unpack_from(endian + "HH", data, 0x2A)
        align_offset = 28
        align_fmt = endian + "I"

    aligns = []
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, = struct.unpack_from(endian + "I", data, off)
        if p_type == 1:  # PT_LOAD
            p_align, = struct.unpack_from(align_fmt, data, off + align_offset)
            aligns.append(p_align)
    return is_64, aligns

failures = 0
checked_64 = 0
for so_path in sys.argv[1:]:
    is_64, aligns = read_pt_load_aligns(so_path)
    min_align = min(aligns) if aligns else 0
    if is_64:
        checked_64 += 1
        ok = min_align >= REQUIRED_ALIGN
        if not ok:
            failures += 1
    else:
        ok = True  # 16 KB Android page support targets 64-bit ABIs (arm64-v8a / x86_64)
    tag = "OK  " if ok else "FAIL"
    arch_bits = "64-bit" if is_64 else "32-bit"
    rel_name = so_path.split("/extracted/", 1)[-1]
    print(f"  {tag} align={min_align:>6} (0x{min_align:04x}) {arch_bits} {rel_name}")

print(f"-- Checked {len(sys.argv)-1} .so files ({checked_64} 64-bit). Failures: {failures}")
sys.exit(1 if failures else 0)
PY
  then
    pass "All 64-bit native .so libraries satisfy 16 KB ELF PT_LOAD alignment (>= 16384)"
  else
    fail "One or more 64-bit .so libraries are NOT 16 KB ELF-aligned (rebuild with Unity 2022.3.56+ / Unity 6 / NDK r27+)"
  fi
fi

# ------------------------------------------------------------------
# 4. 16 KB ZIP Alignment Verification (zipalign -c -P 16 & Local Header Check)
# ------------------------------------------------------------------
echo ""
echo "== 4. 16 KB ZIP Alignment (zipalign -P 16 / Uncompressed .so Offset Check)"
SPLIT_APK=""
if [[ "$EXT_LOWER" == "apk" ]]; then
  SPLIT_APK="$ABS_INPUT"
elif [[ -n "$BUNDLETOOL_JAR" && -f "$BUNDLETOOL_JAR" && -n "$JAVA_BIN" ]]; then
  cat > "$WORKDIR/dev16.json" <<'JSON'
{
  "supportedAbis": ["arm64-v8a"],
  "screenDensity": 480,
  "sdkVersion": 35,
  "supportedLocales": ["en"]
}
JSON
  if "$JAVA_BIN" -jar "$BUNDLETOOL_JAR" build-apks \
      --bundle "$ABS_INPUT" \
      --output "$WORKDIR/served.apks" \
      --device-spec "$WORKDIR/dev16.json" >/dev/null 2>&1; then
    mkdir -p "$WORKDIR/apks"
    unzip -o -q "$WORKDIR/served.apks" -d "$WORKDIR/apks"
    SPLIT_APK="$(ls "$WORKDIR"/apks/splits/*arm64*.apk 2>/dev/null | head -n1 || true)"
  else
    warn "bundletool build-apks failed; skipping served arm64 split ZIP alignment check"
  fi
fi

if [[ -n "$SPLIT_APK" && -f "$SPLIT_APK" ]]; then
  info "Checking served APK: $(basename "$SPLIT_APK")"
  if [[ -n "$ZIPALIGN_BIN" ]] && "$ZIPALIGN_BIN" 2>&1 | grep -q -- '-P'; then
    if "$ZIPALIGN_BIN" -c -P 16 -v 4 "$SPLIT_APK" >/dev/null 2>&1; then
      pass "zipalign -c -P 16 -v 4 passed"
    else
      if [[ "${EXTRACT_NATIVE_LIBS:-}" == "true" ]]; then
        warn "zipalign -c -P 16 reported misalignment, but extractNativeLibs=true extracts .so files on install"
      else
        fail "zipalign -c -P 16 failed on served APK"
      fi
    fi
  else
    info "SDK zipalign lacks -P 16 (requires build-tools 35+); using built-in version-independent 16 KB ZIP offset verifier"
  fi

  if python3 - "$SPLIT_APK" "${EXTRACT_NATIVE_LIBS:-}" <<'PY'
import struct
import sys
import zipfile

ALIGN = 16384

def data_offset(fp, zi):
    fp.seek(zi.header_offset)
    sig, _v, _f, method, _t, _d, _crc, _cs, _us, nlen, elen = struct.unpack("<IHHHHHIIIHH", fp.read(30))
    if sig != 0x04034B50:
        raise ValueError(f"Bad local file header for {zi.filename}")
    return zi.header_offset + 30 + nlen + elen, method

apk_path = sys.argv[1]
extract_native = (len(sys.argv) > 2 and sys.argv[2].lower() == "true")
bad = 0
total = 0
with open(apk_path, "rb") as fp, zipfile.ZipFile(apk_path) as zf:
    for zi in zf.infolist():
        if not zi.filename.endswith(".so"):
            continue
        total += 1
        off, method = data_offset(fp, zi)
        stored = (method == zipfile.ZIP_STORED)
        aligned = (off % ALIGN == 0)
        ok = stored and aligned
        if not ok:
            bad += 1
        status = "OK  " if ok else ("INFO" if extract_native else "FAIL")
        print(f"  {status} off={off:>10} ({'stored' if stored else 'DEFLATED'}, "
              f"{'16KB-aligned' if aligned else f'mod={off % ALIGN}'}) {zi.filename}")

print(f"-- {total - bad}/{total} native libraries STORED + 16 KB aligned in served APK")
sys.exit(1 if bad else 0)
PY
  then
    pass "All .so entries in served APK are STORED and 16 KB-aligned"
  else
    if [[ "${EXTRACT_NATIVE_LIBS:-}" == "true" ]]; then
      warn "Served APK .so entries are not 16 KB ZIP-aligned, but extractNativeLibs=true delegates 16 KB support to ELF PT_LOAD alignment"
    else
      fail "Served APK has deflated or misaligned .so entries while extractNativeLibs != true"
    fi
  fi
else
  warn "Served split APK unavailable (pass --bundletool to verify served 16 KB ZIP alignment from .aab)"
fi

echo ""
echo "============================================================"
echo "Summary: FAIL=$FAIL_COUNT WARN=$WARN_COUNT"
echo "============================================================"
if [[ "$FAIL_COUNT" -gt 0 ]]; then
  exit 1
fi
exit 0
