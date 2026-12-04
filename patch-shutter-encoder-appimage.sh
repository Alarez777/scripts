#!/usr/bin/env bash
#
# Patch a Shutter Encoder AppImage for Linux desktop integration.
#
# It modifies the AppImage payload in a new copy:
#   - adds StartupWMClass / StartupNotify to the embedded .desktop
#   - adds MimeType entries and %F to Exec (so Nemo can use "Open With")
#   - replaces AppRun with an argument-safe version (paths with spaces)
#   - repacks the AppImage with the original runtime
#
# The original AppImage is never modified. The result is unsigned because the
# squashfs payload is replaced.
#
# Usage:
#   ./patch-shutter-encoder-appimage.sh <Shutter Encoder.AppImage> [output.AppImage]
#
# Dependencies:
#   bash, mksquashfs (squashfs-tools), python3, standard coreutils.
# Optional:
#   unzip (derive WM_CLASS from the JAR manifest),
#   desktop-file-validate (extra validation).

set -euo pipefail

PROG=$(basename "$0")
FORCE=0
WM_CLASS_OVERRIDE=""
INPUT=""
OUTPUT=""

usage() {
    cat <<EOF
Usage: $PROG [options] <Shutter Encoder.AppImage> [output.AppImage]

Options:
  -o, --output PATH     Output path (default: <input>-patched.AppImage)
  -f, --force           Overwrite the output if it exists
      --wm-class CLASS  Override the generated StartupWMClass
  -h, --help            Show this help

The input AppImage is not modified. The output is a new, unsigned AppImage.
EOF
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -f|--force)
            FORCE=1
            shift
            ;;
        -o|--output)
            if [ $# -lt 2 ]; then
                die "--output requires a value"
            fi
            OUTPUT=$2
            shift 2
            ;;
        --wm-class)
            if [ $# -lt 2 ]; then
                die "--wm-class requires a value"
            fi
            WM_CLASS_OVERRIDE=$2
            shift 2
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            break
            ;;
    esac
done

if [ $# -lt 1 ]; then
    usage
    exit 1
fi
INPUT=$1
shift

if [ $# -gt 1 ]; then
    die "too many arguments"
elif [ $# -eq 1 ]; then
    if [ -n "$OUTPUT" ]; then
        die "output was given twice"
    fi
    OUTPUT=$1
fi

[ -f "$INPUT" ] || die "input not found: $INPUT"

for command in mksquashfs python3 bash; do
    command -v "$command" >/dev/null 2>&1 || die "$command is required"
done

if ! mksquashfs -help 2>&1 | grep -q 'zstd'; then
    die "mksquashfs does not support zstd (install a newer squashfs-tools)"
fi

abspath() {
    if command -v realpath >/dev/null 2>&1; then
        realpath -m -- "$1"
    else
        case "$1" in
            /*) printf '%s\n' "$1" ;;
            *)  printf '%s/%s\n' "$PWD" "$1" ;;
        esac
    fi
}

INPUT=$(abspath "$INPUT")
if [ -z "$OUTPUT" ]; then
    case "$INPUT" in
        *.AppImage) OUTPUT="${INPUT%.AppImage}-patched.AppImage" ;;
        *)          OUTPUT="${INPUT}-patched.AppImage" ;;
    esac
else
    OUTPUT=$(abspath "$OUTPUT")
fi

[ "$INPUT" != "$OUTPUT" ] || die "output must be different from input"

if [ -e "$OUTPUT" ] && [ "$FORCE" -ne 1 ]; then
    die "output already exists: $OUTPUT (use --force)"
fi

OUTDIR=$(dirname "$OUTPUT")
[ -d "$OUTDIR" ] || die "output directory does not exist: $OUTDIR"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/shutter-patch.XXXXXX")
cleanup() {
    rm -rf "$WORK"
}
trap cleanup EXIT

cp -- "$INPUT" "$WORK/input.AppImage"
chmod 755 "$WORK/input.AppImage"

OFFSET=$("$WORK/input.AppImage" --appimage-offset 2>/dev/null) || die "cannot read the AppImage offset"
[[ "$OFFSET" =~ ^[0-9]+$ ]] || die "invalid AppImage offset: $OFFSET"

(
    cd "$WORK"
    "$WORK/input.AppImage" --appimage-extract >/dev/null 2>&1
) || die "cannot extract the AppImage"

APPDIR="$WORK/squashfs-root"
[ -d "$APPDIR" ] || die "AppImage payload not found"

LAUNCHER="$APPDIR/bin/Shutter Encoder"
[ -x "$LAUNCHER" ] || die "not a Shutter Encoder AppImage: missing $LAUNCHER"

APPRUN="$APPDIR/AppRun"
[ -f "$APPRUN" ] || die "AppImage has no AppRun"

DESKTOP=""
while IFS= read -r candidate; do
    if grep -Eq '^(Name|X-AppImage-Name)=Shutter Encoder' "$candidate"; then
        DESKTOP=$candidate
        break
    fi
done < <(find "$APPDIR" -maxdepth 1 -type f -name '*.desktop' -print | sort)

if [ -z "$DESKTOP" ]; then
    DESKTOP=$(find "$APPDIR" -maxdepth 1 -type f -name '*.desktop' -print | sort | head -n1)
fi
[ -n "$DESKTOP" ] || die "no top-level .desktop file in the AppImage"

WM_CLASS="$WM_CLASS_OVERRIDE"
if [ -z "$WM_CLASS" ]; then
    WM_CLASS="shutterencoder-ui-main-Main"

    JAR=$(find "$APPDIR/lib/app" -maxdepth 1 -type f -name '*.jar' -print 2>/dev/null | sort | head -n1 || true)
    if [ -n "$JAR" ] && command -v unzip >/dev/null 2>&1; then
        MAIN_CLASS=$(unzip -p "$JAR" META-INF/MANIFEST.MF 2>/dev/null \
            | sed -n 's/^Main-Class: *//p' \
            | tr -d '\r' \
            | head -n1 || true)
        if [ -n "$MAIN_CLASS" ]; then
            WM_CLASS=${MAIN_CLASS//./-}
        fi
    fi
fi

MIME_TYPES='video/mp4;video/x-matroska;video/quicktime;video/x-msvideo;video/x-ms-wmv;video/webm;video/ogg;video/mpeg;video/mp2t;video/x-m4v;video/3gpp;audio/mpeg;audio/mp4;audio/x-m4a;audio/flac;audio/x-flac;audio/wav;audio/x-wav;audio/aiff;audio/x-aiff;audio/ogg;audio/opus;audio/x-ms-wma;audio/ac3;audio/x-ac3;audio/aac;audio/x-aac;image/jpeg;image/png;image/tiff;image/webp;image/bmp;image/gif;'

python3 - "$DESKTOP" "$WM_CLASS" "$MIME_TYPES" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
wm_class = sys.argv[2]
mime_types = sys.argv[3]
lines = path.read_text(encoding="utf-8").splitlines()

out = []
in_entry = False
found_entry = False
seen = set()

def flush_missing():
    if not in_entry:
        return
    if "Exec" not in seen:
        out.append('Exec="Shutter Encoder" %F')
    if "StartupWMClass" not in seen:
        out.append(f"StartupWMClass={wm_class}")
    if "StartupNotify" not in seen:
        out.append("StartupNotify=true")
    if "MimeType" not in seen:
        out.append(f"MimeType={mime_types}")

for line in lines:
    stripped = line.strip()

    if stripped == "[Desktop Entry]":
        found_entry = True
        in_entry = True
        out.append(line)
        continue

    if stripped.startswith("[") and stripped.endswith("]"):
        flush_missing()
        in_entry = False
        out.append(line)
        continue

    if in_entry and "=" in line:
        key, value = line.split("=", 1)
        key = key.strip()

        if key == "Exec":
            value = value.strip() or '"Shutter Encoder"'
            if not any(code in value for code in ("%f", "%F", "%u", "%U")):
                value = f"{value} %F"
            out.append(f"Exec={value}")
            seen.add("Exec")
            continue

        if key == "StartupWMClass":
            out.append(f"StartupWMClass={wm_class}")
            seen.add("StartupWMClass")
            continue

        if key == "StartupNotify":
            out.append("StartupNotify=true")
            seen.add("StartupNotify")
            continue

        if key == "MimeType":
            existing = [item.strip() for item in value.split(";") if item.strip()]
            wanted = [item.strip() for item in mime_types.split(";") if item.strip()]
            merged = list(dict.fromkeys(existing + wanted))
            out.append("MimeType=" + ";".join(merged) + ";")
            seen.add("MimeType")
            continue

    out.append(line)

flush_missing()

if not found_entry:
    raise SystemExit("no [Desktop Entry] group in the .desktop file")

path.write_text("\n".join(out).rstrip("\n") + "\n", encoding="utf-8")
PY

if command -v desktop-file-validate >/dev/null 2>&1; then
    desktop-file-validate "$DESKTOP" || die "the patched .desktop file is invalid"
fi

if grep -q 'ARGS="\$ARGS \$arg"' "$APPRUN"; then
    cat > "$APPRUN" <<'APPRUN_EOF'
#!/usr/bin/env bash
#
# Patched by patch-shutter-encoder-appimage.sh.
# Arguments are kept as separate array elements so paths with spaces work.
set -euo pipefail

SELF=$(dirname "$(readlink -f "$0")")

HIDPI_APP=false
OPENGL_APP=false
ARGS=()

for arg in "$@"; do
    case "$arg" in
        --high-dpi)
            HIDPI_APP=true
            ;;
        --opengl)
            OPENGL_APP=true
            ;;
        *)
            ARGS+=("$arg")
            ;;
    esac
done

JVM_OPTS=()

if [ "$HIDPI_APP" = true ]; then
    JVM_OPTS+=("-Dsun.java2d.uiScale=2")
fi

if [ "$OPENGL_APP" = true ]; then
    JVM_OPTS+=("-Dsun.java2d.opengl=True")
fi

if [ ${#JVM_OPTS[@]} -gt 0 ]; then
    if [ -n "${JAVA_TOOL_OPTIONS:-}" ]; then
        export JAVA_TOOL_OPTIONS="${JAVA_TOOL_OPTIONS} ${JVM_OPTS[*]}"
    else
        export JAVA_TOOL_OPTIONS="${JVM_OPTS[*]}"
    fi
fi

if [ ${#ARGS[@]} -gt 0 ]; then
    exec "$SELF/bin/Shutter Encoder" "${ARGS[@]}"
else
    exec "$SELF/bin/Shutter Encoder"
fi
APPRUN_EOF
    chmod 755 "$APPRUN"
elif grep -q 'ARGS+=(' "$APPRUN"; then
    # Already patched.
    :
else
    die "unrecognized AppRun layout; this script targets the 20.x AppImage"
fi

bash -n "$APPRUN" || die "the patched AppRun is not valid bash"

PAYLOAD="$WORK/payload.squashfs"
mksquashfs "$APPDIR" "$PAYLOAD" -comp zstd -b 131072 -all-root -noappend -no-progress >/dev/null

head -c "$OFFSET" "$WORK/input.AppImage" > "$WORK/runtime.bin"
cat "$WORK/runtime.bin" "$PAYLOAD" > "$WORK/output.AppImage"
chmod 755 "$WORK/output.AppImage"

VERIFY="$WORK/verify"
mkdir -p "$VERIFY"
(
    cd "$VERIFY"
    "$WORK/output.AppImage" --appimage-extract >/dev/null 2>&1
) || die "the rebuilt AppImage cannot be extracted"

VERIFY_DESKTOP="$VERIFY/squashfs-root/$(basename "$DESKTOP")"
[ -f "$VERIFY_DESKTOP" ] || die "the rebuilt AppImage has no desktop entry"

grep -Fqx "StartupWMClass=$WM_CLASS" "$VERIFY_DESKTOP" || die "StartupWMClass was not written"
grep -q '^MimeType=' "$VERIFY_DESKTOP" || die "MimeType was not written"
grep -q '^Exec=.*%F' "$VERIFY_DESKTOP" || die "Exec does not contain %F"

VERIFY_APPRUN="$VERIFY/squashfs-root/AppRun"
[ -x "$VERIFY_APPRUN" ] || die "the rebuilt AppRun is not executable"
grep -q 'ARGS+=(' "$VERIFY_APPRUN" || die "the rebuilt AppRun was not patched"
bash -n "$VERIFY_APPRUN" || die "the rebuilt AppRun is not valid bash"

OUTPUT_OFFSET=$("$WORK/output.AppImage" --appimage-offset 2>/dev/null) || die "the rebuilt AppImage has no offset"
[ "$OUTPUT_OFFSET" = "$OFFSET" ] || die "unexpected AppImage offset: $OUTPUT_OFFSET"

mv -f -- "$WORK/output.AppImage" "$OUTPUT"
chmod 755 "$OUTPUT"

printf 'Patched AppImage: %s\n' "$OUTPUT"
printf 'StartupWMClass:   %s\n' "$WM_CLASS"
printf 'MimeType types:   %s\n' "$(printf '%s' "$MIME_TYPES" | tr ';' '\n' | grep -c . || true)"
printf 'AppRun:           argument-safe (paths with spaces preserved)\n'
printf 'Original:         %s\n' "$INPUT"

if command -v sha256sum >/dev/null 2>&1; then
    printf 'SHA-256:          '
    sha256sum "$OUTPUT" | cut -d' ' -f1
fi

printf '\nNote: the output is unsigned because the squashfs payload was replaced.\n'
printf 'Integrate it with Gear Lever or another AppImage integration tool.\n'
