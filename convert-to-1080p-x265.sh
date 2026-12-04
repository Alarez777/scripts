#!/usr/bin/env bash
#
# convert-to-1080p-x265.sh
#
# Convierte un vídeo a 1080p HEVC 10-bit con x265 preservando metadatos HDR10,
# HDR10+ y Dolby Vision (Profile 8.1), y opcionalmente copia las pistas de
# audio/subtítulos/capítulos/adjuntos desde otro archivo.
#
# Uso:
#   convert-to-1080p-x265.sh ORIGINAL.mkv --bitrate 5500
#   convert-to-1080p-x265.sh -m ORIGINAL.mkv FILTRADO.mkv --bitrate 5500
#
# Requiere: ffmpeg, ffprobe, jq, hdr10plus_tool, dovi_tool, mkvmerge.

set -Eeuo pipefail

SCRIPT_NAME=$(basename "$0")
VERSION="1.0"

# ---------------------------------------------------------------------------
# Valores por defecto
# ---------------------------------------------------------------------------
METADATA_FILE=""
BITRATE=""
CRF=""
OUTPUT=""
OUTDIR=""
OVERWRITE=0
KEEP_TEMP=0
DRY_RUN=0
ONLY_VIDEO=0
NO_HDR10PLUS=0
NO_DV=0
TURBO=1

CROP_MODE="conservative"      # conservative | auto | none | custom
CROP_CUSTOM=""
CROP_SAMPLES=10
CROP_SAMPLE_SECONDS=3
MIN_CROP_PX=4

# Estado global
ENCODE_FILE=""
TRACK_FILE=""
BASE=""
FINAL=""
LOG=""
WORKDIR=""
TRACK_PROBE=""
ENCODE_PROBE=""
TRACK_VIDEO_INDEX=""
ENCODE_VIDEO_INDEX=""
TRACK_CODEC=""
SRC_W=""
SRC_H=""
ENCODE_W=""
ENCODE_H=""
ENCODE_DURATION=""
TRACK_DURATION=""
FPS=""
BIT_DEPTH=10
COLOR_RANGE=""
COLOR_SPACE=""
COLOR_TRC=""
COLOR_PRIMARIES=""
CHROMA_LOCATION=""
SAR=""
X265_RANGE=""
X265_CHROMALOC=""

CROP_APPLIED=0
CROP_W=""
CROP_H=""
CROP_X=0
CROP_Y=0

DV_PROFILE=""
DV_FRAMES=""
DV_INFO=""
HDR10PLUS_JSON=""
HDR10PLUS_FRAMES=""
HDR10PLUS_SIDE=0
HDR_PQ=0
HDR_HLG=0
MASTER_DISPLAY=""
MAX_CLL=""

x265_common=""
video_filter=""
encoded_frames=""
final_hevc=""

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
$SCRIPT_NAME $VERSION

Convierte a 1080p HEVC 10-bit (x265) preservando HDR10, HDR10+ y DV 8.1.

USO
  $SCRIPT_NAME [OPCIONES] ARCHIVO --bitrate KBPS
  $SCRIPT_NAME [OPCIONES] ARCHIVO --crf N
  $SCRIPT_NAME [OPCIONES] -m METADATOS ARCHIVO --bitrate KBPS

MODOS
  Un solo archivo:
      El mismo archivo se usa para codificar el vídeo, obtener metadatos HDR/DV
      y copiar audio, subtítulos, capítulos y adjuntos.

  Dos archivos (-m/--metadata):
      METADATOS aporta los metadatos HDR/DV y las pistas de audio/subtítulos/
      capítulos/adjuntos. ARCHIVO aporta únicamente los fotogramas de vídeo que
      se codifican. El vídeo original de METADATOS no se copia.

OPCIONES DE VÍDEO
  -m, --metadata ARCHIVO   Archivo de metadatos y pistas (modo 2 archivos).
      --bitrate KBPS       Codificación ABR a 2 pasadas (kbps).
      --crf N              Codificación CRF a 1 pasada.
      --no-turbo           Desactiva no-slow-firstpass en la primera pasada.
      --no-hdr10plus       No extraer/injectar HDR10+.
      --no-dv              No extraer/injectar Dolby Vision.

OPCIONES DE CROP
      --crop-mode MODO     conservative (defecto) | auto/normal | none | custom.
      --crop T:B:L:R       Crop manual en píxeles (implica --crop-mode custom).
      --crop-samples N     Número de muestras para detectar crop (defecto: 10).

SALIDA
  -V, --only-video         Solo vídeo y capítulos; sin audio, subtítulos ni adjuntos.
  -o, --output ARCHIVO     Ruta exacta del MKV final.
      --outdir DIR         Directorio de salida (defecto: fin/ junto a METADATOS).
      --overwrite          Sobrescribir el archivo final si existe.
      --keep-temp          Conservar temporales después de un éxito.
      --dry-run            Mostrar el plan y los comandos sin codificar.
  -h, --help               Mostrar esta ayuda.

EJEMPLOS
  $SCRIPT_NAME original.mkv --bitrate 5500
  $SCRIPT_NAME -m original.mkv filtrado.mkv --bitrate 5500
  $SCRIPT_NAME -m original.mkv filtrado.mkv --bitrate 5500 -V
  $SCRIPT_NAME original.mkv --crf 20
  $SCRIPT_NAME -m original.mkv filtrado.mkv --bitrate 5500 --crop-mode auto

SALIDA
  fin/<nombre>.mkv, fin/<nombre>.log y temporales en fin/.tmp-<nombre>.*/
EOF
}

log() {
    local msg
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    if [[ -n "${LOG:-}" ]]; then
        printf '%s\n' "$msg" >>"$LOG"
    fi
    printf '%s\n' "$msg" >&2
}

die() {
    log "ERROR: $*"
    exit 1
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "No se encontró la herramienta '$1' en PATH."
}

cleanup() {
    local rc=$?
    if [[ -n "${WORKDIR:-}" && -d "$WORKDIR" ]]; then
        if (( rc == 0 )); then
            if (( KEEP_TEMP == 0 )); then
                rm -rf "$WORKDIR"
            else
                log "Temporales conservados en: $WORKDIR"
            fi
        else
            log "La ejecución falló. Temporales conservados en: $WORKDIR"
        fi
    fi
    return "$rc"
}

run_cmd() {
    log "Ejecutando: $*"
    if (( DRY_RUN )); then
        printf '  '
        printf '%q ' "$@"
        printf '\n'
        return 0
    fi
    local rc
    set +e
    "$@" 2>&1 | tee -a "$LOG"
    rc=${PIPESTATUS[0]}
    set -e
    return "$rc"
}

rat_to_int() {
    local r="$1"
    local scale="$2"
    local n d
    if [[ "$r" == */* ]]; then
        n=${r%%/*}
        d=${r##*/}
    else
        n="$r"
        d=1
    fi
    [[ "$n" =~ ^-?[0-9]+$ && "$d" =~ ^-?[0-9]+$ ]] || return 1
    (( d != 0 )) || return 1
    awk -v n="$n" -v d="$d" -v s="$scale" 'BEGIN { printf "%.0f", n * s / d }'
}

fps_to_float() {
    local r="$1"
    [[ -n "$r" ]] || { echo 0; return; }
    awk -v r="$r" 'BEGIN {
        split(r, a, "/")
        if (a[2] == "" || a[2] == 0) print 0
        else printf "%.6f", a[1] / a[2]
    }'
}

# ---------------------------------------------------------------------------
# Lectura de metadatos
# ---------------------------------------------------------------------------
detect_video_index() {
    local probe="$1"
    jq -r '
        ([.streams[] | select(.codec_type == "video" and ((.disposition.attached_pic // 0) == 0))] as $v
         | if ($v | length) > 0
           then ($v | sort_by((.width // 0) * (.height // 0)) | last | .index)
           else ([.streams[] | select(.codec_type == "video")] | first | .index)
           end)
    ' <<<"$probe"
}

get_video_field() {
    local probe="$1"
    local idx="$2"
    local field="$3"
    jq -r --argjson idx "$idx" --arg field "$field" '
        .streams[] | select(.index == $idx) | .[$field] // empty
    ' <<<"$probe"
}

get_video_field_first_nonempty() {
    local probe1="$1"
    local idx1="$2"
    local probe2="$3"
    local idx2="$4"
    local field="$5"
    local v
    v=$(get_video_field "$probe1" "$idx1" "$field")
    if [[ -z "$v" && -n "$probe2" && -n "$idx2" ]]; then
        v=$(get_video_field "$probe2" "$idx2" "$field")
    fi
    printf '%s' "$v"
}

get_duration() {
    local probe="$1"
    local idx="$2"
    jq -r --argjson idx "$idx" '
        (.format.duration // (.streams[] | select(.index == $idx) | .duration) // empty)
    ' <<<"$probe"
}

get_fps() {
    local probe="$1"
    local idx="$2"
    jq -r --argjson idx "$idx" '
        .streams[] | select(.index == $idx) |
        (if (.avg_frame_rate // "0/0") != "0/0" then .avg_frame_rate
         elif (.r_frame_rate // "0/0") != "0/0" then .r_frame_rate
         else empty end)
    ' <<<"$probe"
}

# ---------------------------------------------------------------------------
# Detección de crop
# ---------------------------------------------------------------------------
pick_side() {
    local file="$1"
    local mode="$2"
    local n
    n=$(wc -l <"$file" 2>/dev/null || echo 0)
    (( n > 0 )) || { echo 0; return; }
    if [[ "$mode" == "conservative" ]]; then
        sort -n "$file" | head -n 1
    else
        sort -n "$file" | awk '{a[NR]=$1} END {
            if (NR % 2 == 1) print a[(NR+1)/2]
            else print int((a[NR/2] + a[NR/2+1]) / 2)
        }'
    fi
}

detect_crop() {
    local input="$1"
    local width="$2"
    local height="$3"
    local duration="$4"

    CROP_APPLIED=0
    CROP_W="$width"
    CROP_H="$height"
    CROP_X=0
    CROP_Y=0

    if [[ "$CROP_MODE" == "none" ]]; then
        log "Crop: desactivado."
        return 0
    fi

    if [[ "$CROP_MODE" == "custom" ]]; then
        local top bottom left right
        IFS=: read -r top bottom left right <<<"$CROP_CUSTOM"
        [[ "$top" =~ ^[0-9]+$ && "$bottom" =~ ^[0-9]+$ &&
           "$left" =~ ^[0-9]+$ && "$right" =~ ^[0-9]+$ ]] \
            || die "--crop debe tener el formato TOP:BOTTOM:LEFT:RIGHT en píxeles."
        local cw=$((width - left - right))
        local ch=$((height - top - bottom))
        (( cw > 16 && ch > 16 )) || die "Crop manual inválido: deja un vídeo de ${cw}x${ch}."
        CROP_APPLIED=1
        CROP_X="$left"
        CROP_Y="$top"
        CROP_W="$cw"
        CROP_H="$ch"
        log "Crop manual: top=${top} bottom=${bottom} left=${left} right=${right} -> ${CROP_W}x${CROP_H}."
        return 0
    fi

    [[ "$CROP_MODE" == "auto" || "$CROP_MODE" == "conservative" ]] \
        || die "Modo de crop desconocido: $CROP_MODE"

    local bits="$BIT_DEPTH"
    (( bits >= 8 )) || bits=8
    local limit
    if [[ "$COLOR_RANGE" == "tv" ]]; then
        local black=$((1 << (bits - 4)))
        limit=$((black + black / 4))
    else
        limit=$((1 << (bits - 5)))
    fi

    local samples="$CROP_SAMPLES"
    local sample_len="$CROP_SAMPLE_SECONDS"
    (( samples > 0 )) || samples=10

    local max_samples
    max_samples=$(awk -v d="$duration" -v l="$sample_len" 'BEGIN {
        if (l <= 0) l = 1
        n = int(d / (l * 1.5))
        if (n < 1) n = 1
        print n
    }')
    (( samples > max_samples )) && samples=$max_samples
    if awk -v d="$duration" -v n="$samples" -v l="$sample_len" \
        'BEGIN { exit !(d < n * l * 1.2) }'; then
        sample_len=$(awk -v d="$duration" -v n="$samples" \
            'BEGIN { l = d / (n * 1.5); if (l < 0.5) l = 0.5; printf "%.2f", l }')
    fi

    log "Crop: modo=${CROP_MODE}, muestras=${samples}, duración muestra=${sample_len}s, limit=${limit}."

    local crops_file="$WORKDIR/crops.txt"
    : >"$crops_file"

    local i start
    for ((i = 0; i < samples; i++)); do
        start=$(awk -v d="$duration" -v i="$i" -v n="$samples" \
            'BEGIN { printf "%.3f", d * (0.05 + 0.90 * (i + 0.5) / n) }')
        if awk -v s="$start" -v l="$sample_len" -v d="$duration" \
            'BEGIN { exit !(s + l > d - 0.2) }'; then
            start=$(awk -v d="$duration" -v l="$sample_len" \
                'BEGIN { s = d - l - 0.2; if (s < 0) s = 0; printf "%.3f", s }')
        fi
        log "Crop: muestra $((i + 1))/${samples} en ${start}s."
        set +e
        ffmpeg -hide_banner -loglevel info -nostdin \
            -ss "$start" -t "$sample_len" -i "$input" \
            -map 0:v:0 -an -sn -dn \
            -vf "cropdetect=limit=${limit}:round=2:reset=0" \
            -f null - 2>&1 \
            | grep -oE 'crop=[0-9]+:[0-9]+:[0-9]+:[0-9]+' \
            >>"$crops_file"
        set -e
    done

    if [[ ! -s "$crops_file" ]]; then
        log "Crop: no se detectaron barras; se deja el encuadre original."
        return 0
    fi

    : >"$WORKDIR/top.txt"
    : >"$WORKDIR/bottom.txt"
    : >"$WORKDIR/left.txt"
    : >"$WORKDIR/right.txt"

    local line val cw ch x y
    while IFS= read -r line; do
        val=${line#crop=}
        IFS=: read -r cw ch x y <<<"$val"
        [[ "$cw" =~ ^[0-9]+$ && "$ch" =~ ^[0-9]+$ &&
           "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]] || continue
        printf '%s\n' "$y" >>"$WORKDIR/top.txt"
        printf '%s\n' "$((height - y - ch))" >>"$WORKDIR/bottom.txt"
        printf '%s\n' "$x" >>"$WORKDIR/left.txt"
        printf '%s\n' "$((width - x - cw))" >>"$WORKDIR/right.txt"
    done <"$crops_file"

    local top bottom left right
    top=$(pick_side "$WORKDIR/top.txt" "$CROP_MODE")
    bottom=$(pick_side "$WORKDIR/bottom.txt" "$CROP_MODE")
    left=$(pick_side "$WORKDIR/left.txt" "$CROP_MODE")
    right=$(pick_side "$WORKDIR/right.txt" "$CROP_MODE")

    # Ignorar crops minúsculos.
    (( top < MIN_CROP_PX )) && top=0
    (( bottom < MIN_CROP_PX )) && bottom=0
    (( left < MIN_CROP_PX )) && left=0
    (( right < MIN_CROP_PX )) && right=0

    # Límites de seguridad: no cortar más del 35% por lado.
    local max_v=$((height * 35 / 100))
    local max_h=$((width * 35 / 100))
    if (( top > max_v )); then log "Crop: top=${top} descartado por ser excesivo."; top=0; fi
    if (( bottom > max_v )); then log "Crop: bottom=${bottom} descartado por ser excesivo."; bottom=0; fi
    if (( left > max_h )); then log "Crop: left=${left} descartado por ser excesivo."; left=0; fi
    if (( right > max_h )); then log "Crop: right=${right} descartado por ser excesivo."; right=0; fi

    # Coordenadas/dimensiones pares.
    top=$((top / 2 * 2))
    bottom=$((bottom / 2 * 2))
    left=$((left / 2 * 2))
    right=$((right / 2 * 2))

    cw=$((width - left - right))
    ch=$((height - top - bottom))

    if (( cw < 16 || ch < 16 )); then
        log "Crop: resultado degenerado (${cw}x${ch}); se deja el encuadre original."
        return 0
    fi
    if (( cw * ch < width * height / 2 )); then
        log "Crop: resultado conserva menos del 50% del área (${cw}x${ch}); se deja el encuadre original."
        return 0
    fi

    if (( top == 0 && bottom == 0 && left == 0 && right == 0 )); then
        log "Crop: no se detectaron barras; se deja el encuadre original."
        CROP_APPLIED=0
        CROP_W="$width"
        CROP_H="$height"
        CROP_X=0
        CROP_Y=0
        return 0
    fi

    log "Crop detectado: top=${top} bottom=${bottom} left=${left} right=${right} -> ${cw}x${ch}."
    CROP_APPLIED=1
    CROP_X="$left"
    CROP_Y="$top"
    CROP_W="$cw"
    CROP_H="$ch"
}

# ---------------------------------------------------------------------------
# Construcción de filtros/parámetros x265
# ---------------------------------------------------------------------------
build_filter() {
    local filters=()
    if (( CROP_APPLIED == 1 )); then
        filters+=("crop=${CROP_W}:${CROP_H}:${CROP_X}:${CROP_Y}")
    fi
    if (( CROP_W > 1920 || CROP_H > 1080 )); then
        filters+=("scale=1920:1080:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=lanczos")
    else
        log "Vídeo <= 1920x1080 tras el crop; no se escala (no se hace upscale)."
    fi
    filters+=("setsar=1")
    filters+=("format=yuv420p10le")
    local IFS=','
    printf '%s' "${filters[*]}"
}

build_x265_common() {
    local p=()
    p+=("psy-rd=2.20" "psy-rdoq=2.00" "aq-mode=3" "aq-strength=0.80")
    p+=("keyint=240" "min-keyint=24" "open-gop=1")
    p+=("vbv-maxrate=70000" "vbv-bufsize=70000" "vbv-init=0.9")
    p+=("hrd=1" "aud=1" "repeat-headers=1")
    p+=("sar=1")

    [[ -n "$COLOR_PRIMARIES" ]] && p+=("colorprim=${COLOR_PRIMARIES}")
    [[ -n "$COLOR_TRC" ]] && p+=("transfer=${COLOR_TRC}")
    [[ -n "$COLOR_SPACE" ]] && p+=("colormatrix=${COLOR_SPACE}")
    [[ -n "$X265_RANGE" ]] && p+=("range=${X265_RANGE}")
    [[ -n "$X265_CHROMALOC" ]] && p+=("chromaloc=${X265_CHROMALOC}")

    if (( HDR_PQ == 1 )); then
        [[ -n "$MASTER_DISPLAY" ]] && p+=("master-display=${MASTER_DISPLAY}")
        [[ -n "$MAX_CLL" ]] && p+=("max-cll=${MAX_CLL}")
        if [[ -n "$MASTER_DISPLAY" || -n "$MAX_CLL" ]]; then
            p+=("hdr10=1" "hdr10-opt=1")
        fi
    fi

    p+=("log-level=2")
    local IFS=':'
    printf '%s' "${p[*]}"
}

# ---------------------------------------------------------------------------
# Parseo de argumentos
# ---------------------------------------------------------------------------
POSITIONAL=()
while (($#)); do
    case "$1" in
        -m|--metadata)
            (($# >= 2)) || die "$1 requiere un argumento."
            METADATA_FILE="$2"
            shift 2
            ;;
        --metadata=*)
            METADATA_FILE="${1#*=}"
            shift
            ;;
        --bitrate)
            (($# >= 2)) || die "$1 requiere un argumento."
            BITRATE="$2"
            shift 2
            ;;
        --bitrate=*)
            BITRATE="${1#*=}"
            shift
            ;;
        --crf)
            (($# >= 2)) || die "$1 requiere un argumento."
            CRF="$2"
            shift 2
            ;;
        --crf=*)
            CRF="${1#*=}"
            shift
            ;;
        --crop-mode)
            (($# >= 2)) || die "$1 requiere un argumento."
            CROP_MODE="$2"
            shift 2
            ;;
        --crop-mode=*)
            CROP_MODE="${1#*=}"
            shift
            ;;
        --crop)
            (($# >= 2)) || die "$1 requiere un argumento."
            CROP_CUSTOM="$2"
            CROP_MODE="custom"
            shift 2
            ;;
        --crop=*)
            CROP_CUSTOM="${1#*=}"
            CROP_MODE="custom"
            shift
            ;;
        --crop-samples)
            (($# >= 2)) || die "$1 requiere un argumento."
            CROP_SAMPLES="$2"
            shift 2
            ;;
        --crop-samples=*)
            CROP_SAMPLES="${1#*=}"
            shift
            ;;
        -V|--only-video)
            ONLY_VIDEO=1
            shift
            ;;
        -o|--output)
            (($# >= 2)) || die "$1 requiere un argumento."
            OUTPUT="$2"
            shift 2
            ;;
        --output=*)
            OUTPUT="${1#*=}"
            shift
            ;;
        --outdir)
            (($# >= 2)) || die "$1 requiere un argumento."
            OUTDIR="$2"
            shift 2
            ;;
        --outdir=*)
            OUTDIR="${1#*=}"
            shift
            ;;
        --overwrite)
            OVERWRITE=1
            shift
            ;;
        --keep-temp)
            KEEP_TEMP=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --no-turbo)
            TURBO=0
            shift
            ;;
        --no-hdr10plus)
            NO_HDR10PLUS=1
            shift
            ;;
        --no-dv)
            NO_DV=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            POSITIONAL+=("$@")
            break
            ;;
        -*)
            die "Opción desconocida: $1 (usa --help)."
            ;;
        *)
            POSITIONAL+=("$1")
            shift
            ;;
    esac
done

# ---------------------------------------------------------------------------
# Validación de argumentos
# ---------------------------------------------------------------------------
[[ ${#POSITIONAL[@]} -eq 1 ]] \
    || die "Debes pasar exactamente un archivo de vídeo${METADATA_FILE:+ (con -m el único posicional es el vídeo a codificar)}."

ENCODE_FILE="${POSITIONAL[0]}"
if [[ -n "$METADATA_FILE" ]]; then
    TRACK_FILE="$METADATA_FILE"
else
    TRACK_FILE="$ENCODE_FILE"
fi

[[ -f "$ENCODE_FILE" && -r "$ENCODE_FILE" ]] || die "No existe o no se puede leer: $ENCODE_FILE"
[[ -f "$TRACK_FILE" && -r "$TRACK_FILE" ]] || die "No existe o no se puede leer: $TRACK_FILE"

if [[ -n "$BITRATE" && -n "$CRF" ]]; then
    die "Usa --bitrate o --crf, no ambos."
elif [[ -z "$BITRATE" && -z "$CRF" ]]; then
    die "Debes indicar --bitrate o --crf."
fi

if [[ -n "$BITRATE" ]]; then
    BITRATE="${BITRATE%[kK]}"
    [[ "$BITRATE" =~ ^[0-9]+$ ]] || die "--bitrate debe ser un número entero en kbps."
    (( BITRATE > 0 )) || die "--bitrate debe ser mayor que 0."
fi

if [[ -n "$CRF" ]]; then
    [[ "$CRF" =~ ^[0-9]+([.][0-9]+)?$ ]] || die "--crf debe ser un número (por ejemplo 20 o 20.5)."
    if ! awk -v c="$CRF" 'BEGIN { exit !(c >= 0 && c <= 51) }'; then
        die "--crf debe estar entre 0 y 51."
    fi
fi

case "$CROP_MODE" in
    normal) CROP_MODE="auto" ;;
    conservative|auto|none|custom) ;;
    *) die "--crop-mode debe ser conservative, auto/normal, none o custom." ;;
esac

[[ "$CROP_SAMPLES" =~ ^[1-9][0-9]*$ ]] || die "--crop-samples debe ser un entero positivo."

ENCODE_FILE=$(realpath "$ENCODE_FILE")
TRACK_FILE=$(realpath "$TRACK_FILE")

name=$(basename "$TRACK_FILE")
BASE="${name%.*}"

if [[ -n "$OUTPUT" ]]; then
    if [[ -d "$OUTPUT" ]]; then
        FINAL="$OUTPUT/$BASE.mkv"
    else
        FINAL="$OUTPUT"
    fi
else
    [[ -n "$OUTDIR" ]] || OUTDIR="$(dirname "$TRACK_FILE")/fin"
    FINAL="$OUTDIR/$BASE.mkv"
fi
FINAL_DIR=$(dirname "$FINAL")
mkdir -p "$FINAL_DIR"
FINAL_DIR=$(realpath "$FINAL_DIR")
FINAL="$FINAL_DIR/$(basename "$FINAL")"

[[ "$FINAL" != "$ENCODE_FILE" && "$FINAL" != "$TRACK_FILE" ]] \
    || die "La salida no puede ser el mismo archivo que una entrada."

if [[ -e "$FINAL" && "$OVERWRITE" -eq 0 ]]; then
    die "Ya existe $FINAL (usa --overwrite para reemplazarlo)."
fi

LOG="$FINAL_DIR/$BASE.log"
: >"$LOG"
WORKDIR=$(mktemp -d "$FINAL_DIR/.tmp-$BASE.XXXXXX")
trap cleanup EXIT

log "============================================================"
log "$SCRIPT_NAME $VERSION"
log "Vídeo a codificar: $ENCODE_FILE"
log "Metadatos/pistas: $TRACK_FILE"
log "Salida: $FINAL"
log "Modo: $( ((ONLY_VIDEO)) && echo 'solo vídeo + capítulos' || echo 'todas las pistas' )"
log "Rate control: $( [[ -n "$BITRATE" ]] && echo "ABR ${BITRATE} kbps a 2 pasadas (turbo=$TURBO)" || echo "CRF $CRF a 1 pasada" )"
log "Crop: $CROP_MODE"
log "Temporales: $WORKDIR"
log "============================================================"

for tool in ffmpeg ffprobe jq hdr10plus_tool dovi_tool mkvmerge; do
    require_cmd "$tool"
done
command -v mediainfo >/dev/null 2>&1 || log "Aviso: mediainfo no está instalado (opcional)."

# ---------------------------------------------------------------------------
# Sondeo de entrada
# ---------------------------------------------------------------------------
if ! TRACK_PROBE=$(ffprobe -v error -show_streams -show_format -of json "$TRACK_FILE" 2>>"$LOG"); then
    die "ffprobe falló con $TRACK_FILE"
fi
if ! ENCODE_PROBE=$(ffprobe -v error -show_streams -show_format -of json "$ENCODE_FILE" 2>>"$LOG"); then
    die "ffprobe falló con $ENCODE_FILE"
fi

TRACK_VIDEO_INDEX=$(detect_video_index "$TRACK_PROBE")
ENCODE_VIDEO_INDEX=$(detect_video_index "$ENCODE_PROBE")
[[ -n "$TRACK_VIDEO_INDEX" && "$TRACK_VIDEO_INDEX" != "null" ]] \
    || die "No se encontró pista de vídeo en $TRACK_FILE"
[[ -n "$ENCODE_VIDEO_INDEX" && "$ENCODE_VIDEO_INDEX" != "null" ]] \
    || die "No se encontró pista de vídeo en $ENCODE_FILE"

TRACK_CODEC=$(get_video_field "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "codec_name")
SRC_W=$(get_video_field "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "width")
SRC_H=$(get_video_field "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "height")
ENCODE_W="$SRC_W"
ENCODE_H="$SRC_H"
TRACK_DURATION=$(get_duration "$TRACK_PROBE" "$TRACK_VIDEO_INDEX")
ENCODE_DURATION=$(get_duration "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX")
FPS=$(get_fps "$TRACK_PROBE" "$TRACK_VIDEO_INDEX")
[[ -n "$FPS" ]] || FPS=$(get_fps "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX")

COLOR_RANGE=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "color_range")
COLOR_SPACE=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "color_space")
COLOR_TRC=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "color_transfer")
COLOR_PRIMARIES=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "color_primaries")
CHROMA_LOCATION=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "chroma_location")
SAR=$(get_video_field_first_nonempty "$TRACK_PROBE" "$TRACK_VIDEO_INDEX" "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "sample_aspect_ratio")

pix_fmt=$(get_video_field "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "pix_fmt")
bits_raw=$(get_video_field "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX" "bits_per_raw_sample")
if [[ "$bits_raw" =~ ^[0-9]+$ ]]; then
    BIT_DEPTH="$bits_raw"
else
    case "$pix_fmt" in
        *12*) BIT_DEPTH=12 ;;
        *10*) BIT_DEPTH=10 ;;
        *) BIT_DEPTH=8 ;;
    esac
fi

case "$COLOR_RANGE" in
    tv) X265_RANGE="limited" ;;
    pc) X265_RANGE="full" ;;
    *) X265_RANGE="" ;;
esac
case "$CHROMA_LOCATION" in
    left) X265_CHROMALOC=0 ;;
    center) X265_CHROMALOC=1 ;;
    topleft) X265_CHROMALOC=2 ;;
    top) X265_CHROMALOC=3 ;;
    bottomleft) X265_CHROMALOC=4 ;;
    bottom) X265_CHROMALOC=5 ;;
    *) X265_CHROMALOC="" ;;
esac

if [[ "$COLOR_TRC" == "smpte2084" ]]; then
    HDR_PQ=1
elif [[ "$COLOR_TRC" == "arib-std-b67" ]]; then
    HDR_HLG=1
fi

log "Original: ${SRC_W}x${SRC_H}, ${TRACK_CODEC:-?}, ${BIT_DEPTH}-bit, ${FPS:-fps?}, ${TRACK_DURATION:-?}s."
log "Color: range=${COLOR_RANGE:-?} primaries=${COLOR_PRIMARIES:-?} transfer=${COLOR_TRC:-?} matrix=${COLOR_SPACE:-?} chroma=${CHROMA_LOCATION:-?} SAR=${SAR:-?}."
log "HDR: PQ=$HDR_PQ HLG=$HDR_HLG."
log "Filtro que se usará: $([[ -n "$SAR" && "$SAR" != "1:1" ]] && echo 'se normaliza SAR a 1:1' || echo 'SAR 1:1')"

if [[ -n "$TRACK_DURATION" && -n "$ENCODE_DURATION" ]]; then
    dur_diff=$(awk -v a="$TRACK_DURATION" -v b="$ENCODE_DURATION" \
        'BEGIN { d = a - b; if (d < 0) d = -d; printf "%.3f", d }')
    log "Diferencia de duración entre metadatos y vídeo: ${dur_diff}s."
    if awk -v d="$dur_diff" 'BEGIN { exit !(d > 1.0) }'; then
        die "La duración de los dos archivos difiere demasiado (${dur_diff}s). Revisa que sean el mismo montaje."
    fi
fi

track_fps_f=$(fps_to_float "$FPS")
if [[ -n "$FPS" ]] && (( $(awk -v f="$track_fps_f" 'BEGIN { print (f > 0) ? 1 : 0 }') )); then
    encode_fps=$(get_fps "$ENCODE_PROBE" "$ENCODE_VIDEO_INDEX")
    encode_fps_f=$(fps_to_float "$encode_fps")
    if (( $(awk -v a="$track_fps_f" -v b="$encode_fps_f" 'BEGIN { d=a-b; if(d<0)d=-d; print (d > 0.01) ? 1 : 0 }') )); then
        die "Los fps de los dos archivos no coinciden (${FPS} vs ${encode_fps})."
    fi
fi

# ---------------------------------------------------------------------------
# Metadatos HDR estáticos y detección DV/HDR10+
# ---------------------------------------------------------------------------
FRAME_PROBE=""
if ! FRAME_PROBE=$(ffprobe -v error -read_intervals '0%+20' -select_streams v:0 \
    -show_frames -show_entries frame=side_data_list -of json "$TRACK_FILE" 2>>"$LOG" \
    | jq -c '{frames: [.frames[]
        | {side_data_list: [.side_data_list[]?
            | select((.side_data_type // "") == "Mastering display metadata"
                     or (.side_data_type // "") == "Content light level metadata"
                     or ((.side_data_type // "") | startswith("HDR Dynamic Metadata SMPTE2094-40")))]}]}'); then
    FRAME_PROBE=""
fi

if [[ -n "$FRAME_PROBE" ]]; then
    HDR10PLUS_SIDE=$(jq -r '
        [.frames[]?.side_data_list[]?
         | select(.side_data_type // "" | startswith("HDR Dynamic Metadata SMPTE2094-40"))] | length
    ' <<<"$FRAME_PROBE")
fi

md_json=""
cll_json=""
if [[ -n "$FRAME_PROBE" ]]; then
    md_json=$(jq -c '
        [.frames[]?.side_data_list[]?
         | select(.side_data_type == "Mastering display metadata")][0] // empty
    ' <<<"$FRAME_PROBE")
    cll_json=$(jq -c '
        [.frames[]?.side_data_list[]?
         | select(.side_data_type == "Content light level metadata")][0] // empty
    ' <<<"$FRAME_PROBE")
fi

if [[ -n "$md_json" ]]; then
    gx=$(rat_to_int "$(jq -r '.green_x' <<<"$md_json")" 50000)
    gy=$(rat_to_int "$(jq -r '.green_y' <<<"$md_json")" 50000)
    bx=$(rat_to_int "$(jq -r '.blue_x' <<<"$md_json")" 50000)
    by=$(rat_to_int "$(jq -r '.blue_y' <<<"$md_json")" 50000)
    rx=$(rat_to_int "$(jq -r '.red_x' <<<"$md_json")" 50000)
    ry=$(rat_to_int "$(jq -r '.red_y' <<<"$md_json")" 50000)
    wx=$(rat_to_int "$(jq -r '.white_point_x' <<<"$md_json")" 50000)
    wy=$(rat_to_int "$(jq -r '.white_point_y' <<<"$md_json")" 50000)
    lmax=$(rat_to_int "$(jq -r '.max_luminance' <<<"$md_json")" 10000)
    lmin=$(rat_to_int "$(jq -r '.min_luminance' <<<"$md_json")" 10000)
    MASTER_DISPLAY="G(${gx},${gy})B(${bx},${by})R(${rx},${ry})WP(${wx},${wy})L(${lmax},${lmin})"
    log "Mastering display: $MASTER_DISPLAY."
fi

if [[ -n "$cll_json" ]]; then
    max_content=$(jq -r '.max_content // 0' <<<"$cll_json")
    max_average=$(jq -r '.max_average // 0' <<<"$cll_json")
    MAX_CLL="${max_content},${max_average}"
    log "Content light level: $MAX_CLL."
fi

if [[ -z "$MASTER_DISPLAY" && -z "$MAX_CLL" ]]; then
    log "Aviso: no se encontraron metadatos estáticos HDR (mastering display / CLL)."
fi

DV_PROFILE=$(jq -r --argjson idx "$TRACK_VIDEO_INDEX" '
    .streams[] | select(.index == $idx)
    | [.side_data_list[]? | select(.side_data_type == "DOVI configuration record")][0].dv_profile // empty
' <<<"$TRACK_PROBE")

if [[ -n "$DV_PROFILE" ]]; then
    log "Dolby Vision detectado: Profile $DV_PROFILE."
else
    log "Dolby Vision: no detectado."
fi
if (( HDR10PLUS_SIDE > 0 )); then
    log "HDR10+ detectado en los primeros 20s."
else
    log "HDR10+: no detectado en los primeros 20s; se comprobará con hdr10plus_tool si procede."
fi

# ---------------------------------------------------------------------------
# Detección de crop
# ---------------------------------------------------------------------------
detect_crop "$ENCODE_FILE" "$SRC_W" "$SRC_H" "${ENCODE_DURATION:-0}"

video_filter=$(build_filter)
log "Filtro de vídeo: $video_filter"

# ---------------------------------------------------------------------------
# Parámetros x265 y comprobación de dry-run
# ---------------------------------------------------------------------------
x265_common=$(build_x265_common)
log "x265 params base: $x265_common"

if [[ -n "$SAR" && "$SAR" != "1:1" ]]; then
    log "Aviso: SAR original $SAR; el filtro setsar=1 normalizará a píxeles cuadrados."
fi

if (( DRY_RUN == 1 )); then
    log "------------------------------------------------------------"
    log "DRY RUN: no se codifica ni se inyectan metadatos."
    log "Filtro: $video_filter"
    log "x265: -preset slower $( [[ -n "$BITRATE" ]] && echo "-b:v ${BITRATE}k + 2 pasadas (turbo=$TURBO)" || echo "-crf $CRF" )"
    if (( HDR10PLUS_SIDE > 0 )); then
        log "HDR10+: se extraerá de $TRACK_FILE y se inyectará."
    else
        log "HDR10+: no detectado en los primeros 20s; se comprobará durante la extracción."
    fi
    if [[ -n "$DV_PROFILE" ]]; then
        log "DV: se extraerá RPU Profile $DV_PROFILE y se inyectará como Profile 8.1."
    else
        log "DV: no detectado."
    fi
    log "Mux: $( ((ONLY_VIDEO)) && echo 'solo vídeo + capítulos' || echo 'todas las pistas + capítulos + adjuntos' )"
    log "============================================================"
    exit 0
fi

# ---------------------------------------------------------------------------
# Extracción de metadatos dinámicos
# ---------------------------------------------------------------------------
if (( NO_HDR10PLUS == 0 )) && (( HDR_PQ == 1 )) && [[ "$TRACK_CODEC" == "hevc" ]]; then
    hdr_json="$WORKDIR/hdr10plus.json"
    log "Extrayendo HDR10+ de $TRACK_FILE ..."
    if run_cmd hdr10plus_tool extract -i "$TRACK_FILE" -o "$hdr_json"; then
        HDR10PLUS_FRAMES=$(grep -o '"SceneFrameIndex"' "$hdr_json" 2>/dev/null | wc -l | tr -d ' ' || true)
        if [[ -n "$HDR10PLUS_FRAMES" && "$HDR10PLUS_FRAMES" -gt 0 ]]; then
            HDR10PLUS_JSON="$hdr_json"
            hdr_profile=$(grep -m1 '"HDR10plusProfile"' "$hdr_json" | sed -E 's/.*"HDR10plusProfile"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)
            log "HDR10+ extraído: ${HDR10PLUS_FRAMES} frames, Profile ${hdr_profile:-?}."
        else
            log "HDR10+: el archivo JSON quedó vacío; se omite."
            rm -f "$hdr_json"
        fi
    else
        if (( HDR10PLUS_SIDE > 0 )); then
            die "Se detectó HDR10+ pero hdr10plus_tool no pudo extraerlo."
        fi
        log "HDR10+: no hay metadatos HDR10+; se omite."
        rm -f "$hdr_json"
    fi
elif (( NO_HDR10PLUS == 1 )); then
    log "HDR10+: omitido por --no-hdr10plus."
else
    log "HDR10+: no aplica (fuente no HEVC/PQ)."
fi

if (( NO_DV == 0 )) && [[ -n "$DV_PROFILE" ]]; then
    case "$DV_PROFILE" in
        7|8)
            dv_args=(dovi_tool)
            if (( CROP_APPLIED == 1 )); then
                dv_args+=(--crop)
            fi
            dv_args+=(-m 2 extract-rpu -i "$TRACK_FILE" -o "$WORKDIR/rpu.bin")
            log "Extrayendo RPU Dolby Vision (Profile $DV_PROFILE -> 8.1) ..."
            run_cmd "${dv_args[@]}" || die "dovi_tool no pudo extraer el RPU."
            if ! DV_INFO=$(dovi_tool info -i "$WORKDIR/rpu.bin" -s 2>&1); then
                die "No se pudo leer el RPU extraído."
            fi
            printf '%s\n' "$DV_INFO" | tee -a "$LOG" >&2
            DV_FRAMES=$(sed -n 's/^  Frames: \([0-9][0-9]*\)$/\1/p' <<<"$DV_INFO" | head -n 1)
            dv_out_profile=$(sed -n 's/^  Profile: \([0-9][0-9]*\).*/\1/p' <<<"$DV_INFO" | head -n 1)
            [[ -n "$DV_FRAMES" ]] || die "No se pudo leer el número de frames del RPU."
            [[ "$dv_out_profile" == "8" ]] || die "El RPU convertido no es Profile 8 (obtenido: ${dv_out_profile:-?})."
            log "RPU DV listo: ${DV_FRAMES} frames, Profile 8."
            ;;
        5)
            log "Aviso: Dolby Vision Profile 5 no se puede convertir a 8.1 en este flujo; se omite el RPU."
            ;;
        *)
            log "Aviso: Dolby Vision Profile $DV_PROFILE no soportado; se omite el RPU."
            ;;
    esac
elif (( NO_DV == 1 )); then
    log "Dolby Vision: omitido por --no-dv."
else
    log "Dolby Vision: no aplica."
fi

# ---------------------------------------------------------------------------
# Frame count esperado
# ---------------------------------------------------------------------------
EXPECTED_FRAMES=""
EXPECTED_SOURCE=""
if [[ -n "$HDR10PLUS_FRAMES" && "$HDR10PLUS_FRAMES" -gt 0 ]]; then
    EXPECTED_FRAMES="$HDR10PLUS_FRAMES"
    EXPECTED_SOURCE="HDR10+"
elif [[ -n "$DV_FRAMES" && "$DV_FRAMES" -gt 0 ]]; then
    EXPECTED_FRAMES="$DV_FRAMES"
    EXPECTED_SOURCE="Dolby Vision"
else
    tag_frames=$(jq -r --argjson idx "$TRACK_VIDEO_INDEX" '
        .streams[] | select(.index == $idx) | .tags.NUMBER_OF_FRAMES // empty
    ' <<<"$TRACK_PROBE")
    if [[ "$tag_frames" =~ ^[0-9]+$ ]] && (( tag_frames > 0 )); then
        EXPECTED_FRAMES="$tag_frames"
        EXPECTED_SOURCE="tag NUMBER_OF_FRAMES"
    elif [[ -n "$TRACK_DURATION" && -n "$FPS" ]]; then
        EXPECTED_FRAMES=$(awk -v d="$TRACK_DURATION" -v f="$(fps_to_float "$FPS")" \
            'BEGIN { printf "%.0f", d * f }')
        EXPECTED_SOURCE="duración x fps"
    fi
fi
if [[ -n "$EXPECTED_FRAMES" ]]; then
    log "Frames esperados: $EXPECTED_FRAMES (fuente: $EXPECTED_SOURCE)."
else
    log "Aviso: no se pudo determinar el número de frames esperado."
fi

# ---------------------------------------------------------------------------
# Codificación
# ---------------------------------------------------------------------------
ff_common=(ffmpeg -hide_banner -nostdin -y -i "$ENCODE_FILE"
    -map "0:${ENCODE_VIDEO_INDEX}" -an -sn -dn
    -vf "$video_filter"
    -c:v libx265 -preset slower -pix_fmt yuv420p10le -profile:v main10)

[[ -n "$COLOR_RANGE" ]] && ff_common+=(-color_range "$COLOR_RANGE")
[[ -n "$COLOR_SPACE" ]] && ff_common+=(-colorspace "$COLOR_SPACE")
[[ -n "$COLOR_PRIMARIES" ]] && ff_common+=(-color_primaries "$COLOR_PRIMARIES")
[[ -n "$COLOR_TRC" ]] && ff_common+=(-color_trc "$COLOR_TRC")
ff_common+=(-fps_mode passthrough)

if [[ -n "$BITRATE" ]]; then
    stats_file="$WORKDIR/x265.stats"
    rm -f "$stats_file"

    pass1_params="${x265_common}:rc=abr:bitrate=${BITRATE}:pass=1:stats=${stats_file}"
    (( TURBO == 1 )) && pass1_params+=":no-slow-firstpass=1"
    log "Pasada 1/2 (análisis, turbo=$TURBO) ..."
    if ! run_cmd "${ff_common[@]}" -b:v "${BITRATE}k" \
        -x265-params "$pass1_params" -f null -; then
        die "Falló la primera pasada de x265."
    fi

    pass2_params="${x265_common}:rc=abr:bitrate=${BITRATE}:pass=2:stats=${stats_file}"
    log "Pasada 2/2 (encode final) ..."
    if ! run_cmd "${ff_common[@]}" -b:v "${BITRATE}k" \
        -x265-params "$pass2_params" -f hevc "$WORKDIR/video.hevc"; then
        die "Falló la segunda pasada de x265."
    fi
else
    log "Codificación CRF $CRF a 1 pasada ..."
    if ! run_cmd "${ff_common[@]}" -crf "$CRF" \
        -x265-params "$x265_common" -f hevc "$WORKDIR/video.hevc"; then
        die "Falló la codificación x265."
    fi
fi

[[ -s "$WORKDIR/video.hevc" ]] || die "El HEVC codificado está vacío."

encoded_frames=$(grep -oE 'encoded [0-9]+ frames' "$LOG" | tail -n 1 | awk '{print $2}' || true)
if [[ -z "$encoded_frames" ]]; then
    encoded_frames=$(ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of csv=p=0 "$WORKDIR/video.hevc" 2>>"$LOG" || true)
fi
log "Frames codificados: ${encoded_frames:-?}."

if [[ -n "$EXPECTED_FRAMES" && -n "$encoded_frames" && "$EXPECTED_FRAMES" != "$encoded_frames" ]]; then
    die "El número de frames no coincide: esperados $EXPECTED_FRAMES, codificados $encoded_frames. No se inyectan metadatos."
fi

# ---------------------------------------------------------------------------
# Inyección de metadatos dinámicos
# ---------------------------------------------------------------------------
final_hevc="$WORKDIR/video.hevc"

if [[ -n "$HDR10PLUS_JSON" ]]; then
    log "Inyectando HDR10+ ..."
    run_cmd hdr10plus_tool inject -i "$final_hevc" -j "$HDR10PLUS_JSON" \
        -o "$WORKDIR/video_hdr10plus.hevc" || die "Falló la inyección de HDR10+."
    final_hevc="$WORKDIR/video_hdr10plus.hevc"
fi

if [[ -n "$DV_FRAMES" ]]; then
    log "Inyectando RPU Dolby Vision 8.1 ..."
    run_cmd dovi_tool inject-rpu -i "$final_hevc" -r "$WORKDIR/rpu.bin" \
        -o "$WORKDIR/video_dv.hevc" || die "Falló la inyección del RPU DV."
    final_hevc="$WORKDIR/video_dv.hevc"
fi

if [[ "$final_hevc" == "$WORKDIR/video.hevc" ]]; then
    log "No hay metadatos dinámicos que inyectar."
fi

# ---------------------------------------------------------------------------
# Mux final
# ---------------------------------------------------------------------------
final_tmp="$WORKDIR/final.mkv"
mkv_args=(mkvmerge -o "$final_tmp")
if [[ -n "$FPS" ]]; then
    mkv_args+=(--default-duration "0:${FPS}fps")
fi
mkv_args+=("$final_hevc")

if (( ONLY_VIDEO == 1 )); then
    log "Mux: vídeo nuevo + capítulos; sin audio, subtítulos ni adjuntos."
    mkv_args+=(--no-video --no-audio --no-subtitles --no-attachments "$TRACK_FILE")
else
    log "Mux: vídeo nuevo + todas las pistas, capítulos y adjuntos de $TRACK_FILE."
    mkv_args+=(--no-video "$TRACK_FILE")
fi

run_cmd "${mkv_args[@]}" || die "Falló mkvmerge."

# ---------------------------------------------------------------------------
# Verificación
# ---------------------------------------------------------------------------
log "Verificando el MKV final ..."
if ! FINAL_PROBE=$(ffprobe -v error -show_streams -show_chapters -show_format -of json "$final_tmp" 2>>"$LOG"); then
    die "ffprobe falló con el MKV final."
fi

final_video_index=$(detect_video_index "$FINAL_PROBE")
final_w=$(get_video_field "$FINAL_PROBE" "$final_video_index" "width")
final_h=$(get_video_field "$FINAL_PROBE" "$final_video_index" "height")
final_codec=$(get_video_field "$FINAL_PROBE" "$final_video_index" "codec_name")
final_audio_count=$(jq '[.streams[] | select(.codec_type == "audio")] | length' <<<"$FINAL_PROBE")
final_sub_count=$(jq '[.streams[] | select(.codec_type == "subtitle")] | length' <<<"$FINAL_PROBE")
final_video_count=$(jq '[.streams[] | select(.codec_type == "video" and ((.disposition.attached_pic // 0) == 0))] | length' <<<"$FINAL_PROBE")
final_cover_count=$(jq '[.streams[] | select(.codec_type == "video" and ((.disposition.attached_pic // 0) == 1))] | length' <<<"$FINAL_PROBE")

source_audio_count=$(jq '[.streams[] | select(.codec_type == "audio")] | length' <<<"$TRACK_PROBE")
source_sub_count=$(jq '[.streams[] | select(.codec_type == "subtitle")] | length' <<<"$TRACK_PROBE")
source_chapter_count=$(jq '.chapters | length' <<<"$(ffprobe -v error -show_chapters -of json "$TRACK_FILE" 2>>"$LOG")")
final_chapter_count=$(jq '.chapters | length' <<<"$FINAL_PROBE")

source_attach_count=$(mkvmerge -J "$TRACK_FILE" 2>/dev/null | jq '.attachments | length')
final_attach_count=$(mkvmerge -J "$final_tmp" 2>/dev/null | jq '.attachments | length')

log "Final: ${final_w}x${final_h}, codec=${final_codec}, vídeo=${final_video_count}, audio=${final_audio_count}, subtítulos=${final_sub_count}, capítulos=${final_chapter_count}, adjuntos=${final_attach_count}, cover=${final_cover_count}."
log "Fuente: audio=${source_audio_count}, subtítulos=${source_sub_count}, capítulos=${source_chapter_count}, adjuntos=${source_attach_count}."

[[ "$final_video_count" -eq 1 ]] || die "El MKV final no tiene exactamente una pista de vídeo."
[[ "$final_w" =~ ^[0-9]+$ && "$final_h" =~ ^[0-9]+$ ]] || die "No se pudo leer la resolución final."
(( final_w % 2 == 0 && final_h % 2 == 0 )) || die "La resolución final no es par: ${final_w}x${final_h}."

if (( ONLY_VIDEO == 1 )); then
    [[ "$final_audio_count" -eq 0 ]] || die "Se esperaban 0 pistas de audio (--only-video)."
    [[ "$final_sub_count" -eq 0 ]] || die "Se esperaban 0 subtítulos (--only-video)."
    [[ "$final_attach_count" -eq 0 ]] || die "Se esperaban 0 adjuntos (--only-video)."
else
    [[ "$final_audio_count" -eq "$source_audio_count" ]] || die "No coinciden las pistas de audio: ${final_audio_count} vs ${source_audio_count}."
    [[ "$final_sub_count" -eq "$source_sub_count" ]] || die "No coinciden los subtítulos: ${final_sub_count} vs ${source_sub_count}."
    [[ "$final_attach_count" -eq "$source_attach_count" ]] || die "No coinciden los adjuntos: ${final_attach_count} vs ${source_attach_count}."
fi

if [[ "$source_chapter_count" -gt 0 && "$final_chapter_count" -ne "$source_chapter_count" ]]; then
    die "No coinciden los capítulos: ${final_chapter_count} vs ${source_chapter_count}."
fi

if [[ -n "$HDR10PLUS_JSON" ]]; then
    if ! hdr10plus_tool --verify extract -i "$final_tmp" -o /dev/null -l 2 >/dev/null 2>&1; then
        die "El MKV final no contiene HDR10+ verificable."
    fi
    log "HDR10+ verificado."
fi

if [[ -n "$DV_FRAMES" ]]; then
    final_dv_profile=$(jq -r --argjson idx "$final_video_index" '
        .streams[] | select(.index == $idx)
        | [.side_data_list[]? | select(.side_data_type == "DOVI configuration record")][0].dv_profile // empty
    ' <<<"$FINAL_PROBE")
    [[ "$final_dv_profile" == "8" ]] || die "El MKV final no tiene DV Profile 8 (obtenido: ${final_dv_profile:-ninguno})."
    log "Dolby Vision 8.1 verificado."
fi

final_color_trc=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_transfer")
final_color_prim=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_primaries")
final_color_space=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_space")
log "Color final: primaries=${final_color_prim:-?} transfer=${final_color_trc:-?} matrix=${final_color_space:-?}."

if [[ -n "$COLOR_TRC" && -n "$final_color_trc" && "$final_color_trc" != "$COLOR_TRC" ]]; then
    log "Aviso: transfer final ($final_color_trc) distinto del original ($COLOR_TRC)."
fi

# Comprobación aproximada de aspect ratio.
if [[ -n "$final_w" && -n "$final_h" ]]; then
    ar_diff=$(awk -v sw="$CROP_W" -v sh="$CROP_H" -v fw="$final_w" -v fh="$final_h" 'BEGIN {
        a = sw / sh; b = fw / fh; d = a - b; if (d < 0) d = -d; printf "%.4f", d
    }')
    log "Diferencia de aspect ratio (crop vs final): $ar_diff."
    if awk -v d="$ar_diff" 'BEGIN { exit !(d > 0.02) }'; then
        log "Aviso: el aspect ratio final difiere ligeramente del esperado; revisa el resultado."
    fi
fi

if [[ -n "$TRACK_DURATION" && -n "$FPS" ]]; then
    final_duration=$(get_duration "$FINAL_PROBE" "$final_video_index")
    log "Duración final: ${final_duration:-?}s (origen ${TRACK_DURATION}s)."
fi

# Mover el resultado definitivo.
mv -f "$final_tmp" "$FINAL"
log "Listo: $FINAL"

log "============================================================"
log "Conversión completada."
log "Archivo final: $FINAL"
log "Log: $LOG"
log "============================================================"
