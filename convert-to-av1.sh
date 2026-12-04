#!/usr/bin/env bash
#
# convert-to-av1.sh
#
# Convierte un vídeo a AV1 10-bit con SVT-AV1, conservando la resolución nativa,
# haciendo crop automático y, opcionalmente, aplicando una tabla FGS de
# av-denoise con regrain.
#
# Uso:
#   convert-to-av1.sh ORIGINAL.mkv --crf 26
#   convert-to-av1.sh -m ORIGINAL.mkv FILTRADO.ffv1.mkv --bitrate 5000 --avds
#
# Requiere: ffmpeg, ffprobe, jq, mkvmerge, mkvpropedit, regrain (con --avds).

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
APPLY_FGS=0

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
COLOR_ASSUMED=0

CROP_APPLIED=0
CROP_W=""
CROP_H=""
CROP_X=0
CROP_Y=0

HDR_PQ=0
HDR_HLG=0
HDR10PLUS_SIDE=0
DV_PROFILE=""

SVT_VERSION=""
SVT_PARAMS=""
ENCODING_DESC=""
RC_DESC=""
FGS_OUTPUT=""
FGS_TABLE=""

video_filter=""
encoded_frames=""
av1_frames=""
input_entries=""
final_entries=""

# ---------------------------------------------------------------------------
# Utilidades
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
$SCRIPT_NAME $VERSION

Convierte a AV1 10-bit (SVT-AV1) conservando la resolución nativa.
Hace crop automático y, con --avds, aplica la tabla FGS de av-denoise con regrain.

USO
  $SCRIPT_NAME [OPCIONES] ARCHIVO --bitrate KBPS
  $SCRIPT_NAME [OPCIONES] ARCHIVO --crf N
  $SCRIPT_NAME [OPCIONES] -m METADATOS ARCHIVO --bitrate KBPS --avds

MODOS
  Un solo archivo:
      El mismo archivo se usa para codificar el vídeo, obtener color y copiar
      audio, subtítulos, capítulos y adjuntos.

  Dos archivos (-m/--metadata):
      METADATOS aporta color y las pistas de audio/subtítulos/capítulos/adjuntos.
      ARCHIVO aporta únicamente los fotogramas de vídeo que se codifican.

  AV1 es para SDR. Si detecta PQ/HLG, HDR10+ o Dolby Vision, pregunta antes de
  continuar y avisa de que HDR10+/DV se pierden.
  Si faltan etiquetas de color en SDR, asume BT.709 limited
  (tv/bt709/bt709/bt709) y lo indica en el log.

OPCIONES DE VÍDEO
  -m, --metadata ARCHIVO   Archivo de metadatos y pistas (modo 2 archivos).
      --bitrate KBPS       VBR a 2 pasadas (kbps).
      --crf N              CRF a 1 pasada (0-63).
      --avds               Aplica la tabla FGS <stem>.fgs.tbl, o la sintetiza
                           desde <stem>.avds, y la inyecta con regrain.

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

CODIFICACIÓN FIJA
  SVT-AV1 preset 2, tune VQ (0), enable-variance-boost=1,
  variance-boost-strength=2, variance-octile=6, film-grain=0, 10-bit 4:2:0.
  Sin escalado: solo crop.

METADATOS DE CODIFICACIÓN
  El nombre de la pista y un tag ENCODING_SETTINGS incluyen la versión de SVT,
  el preset, tune, variance boost y el modo de rate control.

EJEMPLOS
  $SCRIPT_NAME original.mkv --crf 26
  $SCRIPT_NAME -m original.mkv filtrado.ffv1.mkv --bitrate 5000 --avds
  $SCRIPT_NAME -m original.mkv filtrado.ffv1.mkv --crf 26 --avds --only-video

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

xml_escape() {
    local value="$1"
    value=${value//&/&amp;}
    value=${value//</&lt;}
    value=${value//>/&gt;}
    printf '%s' "$value"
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

clean_field() {
    case "$1" in
        ''|unknown|unspecified|reserved|N/A) printf '' ;;
        *) printf '%s' "$1" ;;
    esac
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

count_frames() {
    ffprobe -v error -select_streams v:0 -count_packets \
        -show_entries stream=nb_read_packets -of csv=p=0 "$1" 2>>"$LOG" || true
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
        (( cw % 2 == 0 && ch % 2 == 0 )) || die "El crop manual debe dejar ancho y alto pares (${cw}x${ch})."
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
    if [[ "$COLOR_RANGE" == "pc" ]]; then
        limit=$((1 << (bits - 5)))
    else
        if [[ -z "$COLOR_RANGE" ]]; then
            log "Crop: rango de color desconocido; cropdetect usa limited."
        fi
        local black=$((1 << (bits - 4)))
        limit=$((black + black / 4))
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
# Filtros y metadatos de color
# ---------------------------------------------------------------------------
build_filter() {
    local filters=()
    if (( CROP_APPLIED == 1 )); then
        filters+=("crop=${CROP_W}:${CROP_H}:${CROP_X}:${CROP_Y}")
    fi
    filters+=("setsar=1")
    filters+=("format=yuv420p10le")
    local IFS=','
    printf '%s' "${filters[*]}"
}

confirm_hdr_continue() {
    log "AVISO: la fuente es HDR/DV. Este flujo AV1 no conserva HDR10+/Dolby Vision."
    log "AVISO: solo se conservarán las etiquetas estáticas disponibles; el HDR10+/DV dinámico se pierde."
    if [[ ! -t 0 ]]; then
        rm -rf "$WORKDIR"
        WORKDIR=""
        die "Fuente HDR/DV detectada y no hay terminal interactiva; abortando. Usa x265 para HDR/DV."
    fi
    local answer=""
    read -r -p "¿Continuar perdiendo HDR10+/DV? [s/N] " answer || answer=""
    case "$answer" in
        s|S|si|Si|sí|Sí) log "Continuando sin HDR10+/DV dinámicos." ;;
        *)
            rm -rf "$WORKDIR"
            WORKDIR=""
            die "Cancelado por el usuario."
            ;;
    esac
}

prepare_color() {
    COLOR_RANGE=$(clean_field "$COLOR_RANGE")
    COLOR_SPACE=$(clean_field "$COLOR_SPACE")
    COLOR_TRC=$(clean_field "$COLOR_TRC")
    COLOR_PRIMARIES=$(clean_field "$COLOR_PRIMARIES")
    CHROMA_LOCATION=$(clean_field "$CHROMA_LOCATION")

    if (( HDR_PQ == 1 || HDR_HLG == 1 )); then
        local assumed=0
        [[ -n "$COLOR_RANGE" ]] || { COLOR_RANGE=tv; assumed=1; }
        [[ -n "$COLOR_PRIMARIES" ]] || { COLOR_PRIMARIES=bt2020; assumed=1; }
        [[ -n "$COLOR_SPACE" ]] || { COLOR_SPACE=bt2020nc; assumed=1; }
        if (( assumed )); then
            log "AVISO: etiquetas HDR incompletas; se asume tv/bt2020/bt2020nc para las que faltan."
        fi
    elif (( HDR10PLUS_SIDE > 0 )) || [[ -n "$DV_PROFILE" ]]; then
        log "Aviso: HDR10+/DV detectado sin transfer PQ/HLG; se conservan las etiquetas disponibles."
    else
        local assumed=0
        [[ -n "$COLOR_RANGE" ]] || { COLOR_RANGE=tv; assumed=1; }
        [[ -n "$COLOR_PRIMARIES" ]] || { COLOR_PRIMARIES=bt709; assumed=1; }
        [[ -n "$COLOR_TRC" ]] || { COLOR_TRC=bt709; assumed=1; }
        [[ -n "$COLOR_SPACE" ]] || { COLOR_SPACE=bt709; assumed=1; }
        if (( assumed )); then
            COLOR_ASSUMED=1
            log "AVISO: faltaban etiquetas de color; se asume BT.709 limited (tv/bt709/bt709/bt709)."
        fi
    fi

    if [[ -z "$CHROMA_LOCATION" ]]; then
        log "Aviso: chroma_location no disponible; el AV1 quedará con croma unknown."
    fi
}

# ---------------------------------------------------------------------------
# Versión de SVT y cadena de ajustes de codificación
# ---------------------------------------------------------------------------
svt_primaries() {
    case "$1" in
        bt709) echo 1 ;;
        bt470m) echo 4 ;;
        bt470bg) echo 5 ;;
        smpte170m) echo 6 ;;
        smpte240m) echo 7 ;;
        film) echo 8 ;;
        bt2020) echo 9 ;;
        smpte428) echo 10 ;;
        smpte431) echo 11 ;;
        smpte432) echo 12 ;;
        jedec-p22) echo 22 ;;
        *) echo '' ;;
    esac
}

svt_transfer() {
    case "$1" in
        bt709) echo 1 ;;
        bt470m) echo 4 ;;
        bt470bg) echo 5 ;;
        smpte170m) echo 6 ;;
        smpte240m) echo 7 ;;
        linear) echo 8 ;;
        log100) echo 9 ;;
        log316) echo 10 ;;
        iec61966-2-4) echo 11 ;;
        bt1361e) echo 12 ;;
        iec61966-2-1) echo 13 ;;
        bt2020-10) echo 14 ;;
        bt2020-12) echo 15 ;;
        smpte2084) echo 16 ;;
        smpte428) echo 17 ;;
        arib-std-b67) echo 18 ;;
        *) echo '' ;;
    esac
}

svt_matrix() {
    case "$1" in
        rgb|gbr) echo 0 ;;
        bt709) echo 1 ;;
        fcc) echo 4 ;;
        bt470bg) echo 5 ;;
        smpte170m) echo 6 ;;
        smpte240m) echo 7 ;;
        ycgco) echo 8 ;;
        bt2020nc) echo 9 ;;
        bt2020c) echo 10 ;;
        smpte2085) echo 11 ;;
        chroma-derived-nc) echo 12 ;;
        chroma-derived-c) echo 13 ;;
        ictcp) echo 14 ;;
        *) echo '' ;;
    esac
}

svt_range() {
    case "$1" in
        tv) echo 0 ;;
        pc) echo 1 ;;
        *) echo '' ;;
    esac
}

svt_chroma() {
    case "$1" in
        left) echo 1 ;;
        topleft) echo 2 ;;
        *) echo '' ;;
    esac
}

build_svt_params() {
    local parts=(tune=0 enable-variance-boost=1 variance-boost-strength=2 variance-octile=6 film-grain=0)
    local value

    if [[ -n "$COLOR_PRIMARIES" ]]; then
        value=$(svt_primaries "$COLOR_PRIMARIES")
        if [[ -n "$value" ]]; then parts+=("color-primaries=$value"); else log "Aviso: color_primaries '$COLOR_PRIMARIES' no mapeado a SVT; se omite."; fi
    fi
    if [[ -n "$COLOR_TRC" ]]; then
        value=$(svt_transfer "$COLOR_TRC")
        if [[ -n "$value" ]]; then parts+=("transfer-characteristics=$value"); else log "Aviso: color_transfer '$COLOR_TRC' no mapeado a SVT; se omite."; fi
    fi
    if [[ -n "$COLOR_SPACE" ]]; then
        value=$(svt_matrix "$COLOR_SPACE")
        if [[ -n "$value" ]]; then parts+=("matrix-coefficients=$value"); else log "Aviso: color_space '$COLOR_SPACE' no mapeado a SVT; se omite."; fi
    fi
    if [[ -n "$COLOR_RANGE" ]]; then
        value=$(svt_range "$COLOR_RANGE")
        if [[ -n "$value" ]]; then parts+=("color-range=$value"); else log "Aviso: color_range '$COLOR_RANGE' no mapeado a SVT; se omite."; fi
    fi
    if [[ -n "$CHROMA_LOCATION" ]]; then
        value=$(svt_chroma "$CHROMA_LOCATION")
        if [[ -n "$value" ]]; then
            parts+=("chroma-sample-position=$value")
        else
            log "Aviso: chroma_location '$CHROMA_LOCATION' no representable en AV1; se omite."
        fi
    fi

    local IFS=':'
    printf '%s' "${parts[*]}"
}

get_svt_version() {
    local v=""
    if command -v SvtAv1EncApp >/dev/null 2>&1; then
        v=$(SvtAv1EncApp --version 2>/dev/null | head -n1 \
            | sed -E 's/^SVT-AV1[[:space:]]+//; s/[[:space:]]+\(.*\)$//')
    fi
    if [[ -z "$v" && -f "$LOG" ]]; then
        v=$(grep -oE 'SVT-AV1 Encoder Lib v[0-9][^ ]*' "$LOG" 2>/dev/null \
            | tail -n1 | awk '{print $NF}' || true)
    fi
    printf '%s' "${v:-desconocida}"
}

build_encoding_desc() {
    SVT_VERSION=$(get_svt_version)
    if [[ -n "$BITRATE" ]]; then
        RC_DESC="${BITRATE} kbps 2-pass VBR"
    else
        RC_DESC="CRF ${CRF}"
    fi
    ENCODING_DESC="SVT-AV1 ${SVT_VERSION} | preset=2 | tune=0 (VQ) | enable-variance-boost=1 | variance-boost-strength=2 | variance-octile=6 | film-grain=0 | 10-bit 4:2:0 | ${RC_DESC}"
}

# ---------------------------------------------------------------------------
# FGS / regrain
# ---------------------------------------------------------------------------
prepare_fgs() {
    local base_no_ext stem table avds
    local check_out check_rc gaps unstable other

    base_no_ext="${ENCODE_FILE%.*}"
    if [[ "$base_no_ext" == *.ffv1 ]]; then
        stem="${base_no_ext%.ffv1}"
    else
        stem="$base_no_ext"
    fi
    table="${stem}.fgs.tbl"
    avds="${stem}.avds"

    if [[ -s "$table" ]]; then
        log "Tabla FGS: $table"
    elif [[ -s "$avds" ]]; then
        require_cmd av-denoise
        log "No hay tabla FGS; se sintetiza desde $avds ..."
        run_cmd av-denoise synthesize av1-fgs --input "$avds" \
            --output "$WORKDIR/grain.tbl" || die "No se pudo sintetizar la tabla FGS."
        table="$WORKDIR/grain.tbl"
    else
        die "No se encontró $table ni $avds; no se puede aplicar FGS."
    fi

    [[ -s "$table" ]] || die "La tabla FGS está vacía: $table"
    if ! grep -q '^E ' "$table"; then
        log "Aviso: la tabla FGS no contiene entradas; regrain no añadirá grano."
    fi

    log "Comprobando la tabla FGS ..."
    check_out="$WORKDIR/regrain-check.txt"
    check_rc=0
    set +e
    regrain check "$table" >"$check_out" 2>&1
    check_rc=$?
    set -e
    if (( check_rc != 0 )); then
        while IFS= read -r line; do
            log "$line"
        done <"$check_out"
        die "regrain check falló."
    fi
    gaps=$(grep -c 'no entry covers' "$check_out" 2>/dev/null || true)
    unstable=$(grep -c 'autoregressive filter is unstable' "$check_out" 2>/dev/null || true)
    other=$(grep '^warning:' "$check_out" 2>/dev/null \
        | grep -v 'no entry covers' \
        | grep -vc 'autoregressive filter is unstable' || true)
    if (( gaps > 0 )); then
        log "regrain check: ${gaps} avisos de límites de tabla (no bloqueantes; regrain apply los tolera)."
    fi
    if (( unstable > 0 )); then
        log "AVISO: ${unstable} entradas con filtro AR inestable; el grano puede verse patchy en esos tramos."
        log "AVISO: es un problema conocido de av-denoise (issue #44); regrain check las acepta y apply las aplica."
    fi
    if (( other > 0 )); then
        log "regrain check: ${other} avisos adicionales; se copian al log."
    fi
    if (( unstable > 0 || other > 0 )); then
        grep '^warning:' "$check_out" | grep -v 'no entry covers' >>"$LOG" || true
    fi

    FGS_TABLE="$table"
}

apply_fgs() {
    local input="$1"
    local output="$WORKDIR/video_fgs.mkv"

    [[ -n "$FGS_TABLE" && -s "$FGS_TABLE" ]] || die "No hay tabla FGS preparada."
    log "Aplicando FGS con regrain ..."
    run_cmd regrain apply "$input" -o "$output" --table "$FGS_TABLE" --static-grain \
        || die "regrain apply falló."
    [[ -s "$output" ]] || die "regrain no generó el AV1 con grano."
    FGS_OUTPUT="$output"
}

write_encoding_tag() {
    local file="$1"
    local escaped
    escaped=$(xml_escape "$ENCODING_DESC")
    cat >"$WORKDIR/encoding_tags.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<Tags>
  <Tag>
    <Simple>
      <Name>ENCODING_SETTINGS</Name>
      <String>${escaped}</String>
    </Simple>
  </Tag>
</Tags>
EOF
    run_cmd mkvpropedit "$file" --tags track:v1:"$WORKDIR/encoding_tags.xml" \
        || die "mkvpropedit no pudo añadir ENCODING_SETTINGS."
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
        --avds)
            APPLY_FGS=1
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
    [[ "$CRF" =~ ^[0-9]+$ ]] || die "--crf debe ser un entero entre 0 y 63."
    (( CRF >= 0 && CRF <= 63 )) || die "--crf debe estar entre 0 y 63."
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
log "Rate control: $( [[ -n "$BITRATE" ]] && echo "VBR ${BITRATE} kbps a 2 pasadas" || echo "CRF $CRF a 1 pasada" )"
log "Crop: $CROP_MODE"
log "FGS: $( ((APPLY_FGS)) && echo 'sí (--avds)' || echo 'no' )"
log "Temporales: $WORKDIR"
log "============================================================"

for tool in ffmpeg ffprobe jq mkvmerge mkvpropedit; do
    require_cmd "$tool"
done
if (( APPLY_FGS )); then
    require_cmd regrain
fi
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

COLOR_RANGE=$(clean_field "$COLOR_RANGE")
COLOR_SPACE=$(clean_field "$COLOR_SPACE")
COLOR_TRC=$(clean_field "$COLOR_TRC")
COLOR_PRIMARIES=$(clean_field "$COLOR_PRIMARIES")
CHROMA_LOCATION=$(clean_field "$CHROMA_LOCATION")
SAR=$(clean_field "$SAR")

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

if [[ "$COLOR_TRC" == "smpte2084" ]]; then
    HDR_PQ=1
elif [[ "$COLOR_TRC" == "arib-std-b67" ]]; then
    HDR_HLG=1
fi

log "Original: ${SRC_W}x${SRC_H}, ${TRACK_CODEC:-?}, ${BIT_DEPTH}-bit, ${FPS:-fps?}, ${TRACK_DURATION:-?}s."
log "Color: range=${COLOR_RANGE:-?} primaries=${COLOR_PRIMARIES:-?} transfer=${COLOR_TRC:-?} matrix=${COLOR_SPACE:-?} chroma=${CHROMA_LOCATION:-?} SAR=${SAR:-?}."
log "HDR: PQ=$HDR_PQ HLG=$HDR_HLG."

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

# Detección de HDR10+ / Dolby Vision para el aviso.
FRAME_PROBE=""
if ! FRAME_PROBE=$(ffprobe -v error -read_intervals '0%+20' -select_streams v:0 \
    -show_frames -show_entries frame=side_data_list -of json "$TRACK_FILE" 2>>"$LOG" \
    | jq -c '{frames: [.frames[]
        | {side_data_list: [.side_data_list[]?
            | select((.side_data_type // "") | startswith("HDR Dynamic Metadata SMPTE2094-40"))]}]}'); then
    FRAME_PROBE=""
fi

if [[ -n "$FRAME_PROBE" ]]; then
    HDR10PLUS_SIDE=$(jq -r '
        [.frames[]?.side_data_list[]?
         | select(.side_data_type // "" | startswith("HDR Dynamic Metadata SMPTE2094-40"))] | length
    ' <<<"$FRAME_PROBE")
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
    log "HDR10+: no detectado en los primeros 20s."
fi

if (( HDR_PQ == 1 || HDR_HLG == 1 || HDR10PLUS_SIDE > 0 )) || [[ -n "$DV_PROFILE" ]]; then
    confirm_hdr_continue
fi

prepare_color

log "Color usado: range=${COLOR_RANGE:-?} primaries=${COLOR_PRIMARIES:-?} transfer=${COLOR_TRC:-?} matrix=${COLOR_SPACE:-?} chroma=${CHROMA_LOCATION:-?}."
if (( COLOR_ASSUMED == 1 )); then
    log "AVISO: se asumió BT.709 limited para las etiquetas que faltaban."
fi
SVT_PARAMS=$(build_svt_params)

# ---------------------------------------------------------------------------
# Detección de crop
# ---------------------------------------------------------------------------
detect_crop "$ENCODE_FILE" "$SRC_W" "$SRC_H" "${ENCODE_DURATION:-0}"

video_filter=$(build_filter)
log "Filtro de vídeo: $video_filter"
if [[ -n "$SAR" && "$SAR" != "1:1" ]]; then
    log "Aviso: SAR original $SAR; setsar=1 normalizará a píxeles cuadrados."
fi
log "Resolución final: ${CROP_W}x${CROP_H} (sin escalado)."

build_encoding_desc

if (( DRY_RUN == 1 )); then
    log "------------------------------------------------------------"
    log "DRY RUN: no se codifica."
    log "Filtro: $video_filter"
    log "AV1: -c:v libsvtav1 -preset 2 -pix_fmt yuv420p10le $( [[ -n "$BITRATE" ]] && echo "-b:v ${BITRATE}k + 2 pasadas" || echo "-crf $CRF" )"
    log "Ajustes: $SVT_PARAMS"
    log "Ajustes de codificación: $ENCODING_DESC"
    log "FGS: $( ((APPLY_FGS)) && echo 'sí (tabla/síntesis automática + regrain)' || echo 'no' )"
    log "Mux: $( ((ONLY_VIDEO)) && echo 'solo vídeo + capítulos' || echo 'todas las pistas + capítulos + adjuntos' )"
    log "============================================================"
    exit 0
fi

if (( APPLY_FGS )); then
    prepare_fgs
fi

# ---------------------------------------------------------------------------
# Codificación AV1
# ---------------------------------------------------------------------------
ff_common=(ffmpeg -hide_banner -nostdin -y -i "$ENCODE_FILE"
    -map "0:${ENCODE_VIDEO_INDEX}" -an -sn -dn
    -vf "$video_filter"
    -c:v libsvtav1 -preset 2 -pix_fmt yuv420p10le
    -fps_mode passthrough
    -svtav1-params "$SVT_PARAMS")

if [[ -n "$BITRATE" ]]; then
    stats_prefix="$WORKDIR/svtav1.stats"
    rm -f -- "${stats_prefix}"-*.log
    log "Pasada 1/2 (VBR ${BITRATE} kbps) ..."
    if ! run_cmd "${ff_common[@]}" -b:v "${BITRATE}k" \
        -pass 1 -passlogfile "$stats_prefix" -f null -; then
        die "Falló la primera pasada de SVT-AV1."
    fi
    log "Pasada 2/2 (encode final) ..."
    if ! run_cmd "${ff_common[@]}" -b:v "${BITRATE}k" \
        -pass 2 -passlogfile "$stats_prefix" -f matroska "$WORKDIR/video.mkv"; then
        die "Falló la segunda pasada de SVT-AV1."
    fi
else
    log "Codificación CRF $CRF a 1 pasada ..."
    if ! run_cmd "${ff_common[@]}" -crf "$CRF" -f matroska "$WORKDIR/video.mkv"; then
        die "Falló la codificación AV1."
    fi
fi

[[ -s "$WORKDIR/video.mkv" ]] || die "El AV1 codificado está vacío."

encoded_frames=$(count_frames "$ENCODE_FILE")
av1_frames=$(count_frames "$WORKDIR/video.mkv")
log "Frames FFV1: ${encoded_frames:-?}; frames AV1: ${av1_frames:-?}."
if [[ "$encoded_frames" =~ ^[0-9]+$ && "$av1_frames" =~ ^[0-9]+$ ]]; then
    [[ "$encoded_frames" == "$av1_frames" ]] \
        || die "El número de frames no coincide: FFV1 ${encoded_frames}, AV1 ${av1_frames}. No se aplica FGS."
else
    log "Aviso: no se pudo contar los frames de forma fiable."
fi

build_encoding_desc
log "Ajustes de codificación: $ENCODING_DESC"

# ---------------------------------------------------------------------------
# FGS
# ---------------------------------------------------------------------------
video_for_mux="$WORKDIR/video.mkv"
if (( APPLY_FGS )); then
    apply_fgs "$WORKDIR/video.mkv"
    video_for_mux="$FGS_OUTPUT"
fi

# ---------------------------------------------------------------------------
# Mux final
# ---------------------------------------------------------------------------
final_tmp="$WORKDIR/final.mkv"
mkv_args=(mkvmerge -o "$final_tmp" --track-name "0:${ENCODING_DESC}")
mkv_args+=("$video_for_mux")

if (( ONLY_VIDEO == 1 )); then
    log "Mux: vídeo nuevo + capítulos; sin audio, subtítulos ni adjuntos."
    mkv_args+=(--no-video --no-audio --no-subtitles --no-attachments "$TRACK_FILE")
else
    log "Mux: vídeo nuevo + todas las pistas, capítulos y adjuntos de $TRACK_FILE."
    mkv_args+=(--no-video "$TRACK_FILE")
fi

run_cmd "${mkv_args[@]}" || die "Falló mkvmerge."
[[ -s "$final_tmp" ]] || die "El MKV final está vacío."

write_encoding_tag "$final_tmp"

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
final_pix_fmt=$(get_video_field "$FINAL_PROBE" "$final_video_index" "pix_fmt")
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

log "Final: ${final_w}x${final_h}, codec=${final_codec}, pix_fmt=${final_pix_fmt:-?}, vídeo=${final_video_count}, audio=${final_audio_count}, subtítulos=${final_sub_count}, capítulos=${final_chapter_count}, adjuntos=${final_attach_count}, cover=${final_cover_count}."
log "Fuente: audio=${source_audio_count}, subtítulos=${source_sub_count}, capítulos=${source_chapter_count}, adjuntos=${source_attach_count}."

[[ "$final_video_count" -eq 1 ]] || die "El MKV final no tiene exactamente una pista de vídeo."
[[ "$final_w" =~ ^[0-9]+$ && "$final_h" =~ ^[0-9]+$ ]] || die "No se pudo leer la resolución final."
(( final_w % 2 == 0 && final_h % 2 == 0 )) || die "La resolución final no es par: ${final_w}x${final_h}."
[[ "$final_codec" == "av1" ]] || die "El códec final no es AV1: ${final_codec:-?}."
[[ "$final_pix_fmt" == yuv420p10* ]] || log "Aviso: pix_fmt final ${final_pix_fmt:-?}; se esperaba yuv420p10le."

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

final_color_range=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_range")
final_color_prim=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_primaries")
final_color_trc=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_transfer")
final_color_space=$(get_video_field "$FINAL_PROBE" "$final_video_index" "color_space")
log "Color final: range=${final_color_range:-?} primaries=${final_color_prim:-?} transfer=${final_color_trc:-?} matrix=${final_color_space:-?}."

if [[ -n "$COLOR_RANGE" && "$final_color_range" != "$COLOR_RANGE" ]]; then
    log "Aviso: range final (${final_color_range:-?}) distinto del solicitado ($COLOR_RANGE)."
fi
if [[ -n "$COLOR_PRIMARIES" && "$final_color_prim" != "$COLOR_PRIMARIES" ]]; then
    log "Aviso: primaries final (${final_color_prim:-?}) distinto del solicitado ($COLOR_PRIMARIES)."
fi
if [[ -n "$COLOR_TRC" && "$final_color_trc" != "$COLOR_TRC" ]]; then
    log "Aviso: transfer final (${final_color_trc:-?}) distinto del solicitado ($COLOR_TRC)."
fi
if [[ -n "$COLOR_SPACE" && "$final_color_space" != "$COLOR_SPACE" ]]; then
    log "Aviso: matrix final (${final_color_space:-?}) distinto del solicitado ($COLOR_SPACE)."
fi

if (( APPLY_FGS )); then
    log "Verificando que el FGS siga en el MKV final ..."
    if ! run_cmd regrain export "$final_tmp" -o "$WORKDIR/final.tbl"; then
        die "No se pudo leer la tabla FGS del MKV final."
    fi
    if grep -q '^E ' "$WORKDIR/final.tbl"; then
        input_entries=$(grep -c '^E ' "$FGS_TABLE" 2>/dev/null || true)
        final_entries=$(grep -c '^E ' "$WORKDIR/final.tbl" 2>/dev/null || true)
        log "FGS presente en el MKV final (${final_entries} entradas; tabla de entrada ${input_entries})."
        if [[ "$input_entries" != "$final_entries" ]]; then
            log "Aviso: el número de entradas FGS del MKV final difiere de la tabla de entrada."
        fi
    else
        log "Aviso: la tabla FGS del MKV final no tiene entradas."
    fi
fi

final_track_name=$(mkvmerge -J "$final_tmp" 2>/dev/null \
    | jq -r '.tracks[] | select(.type == "video") | .properties.track_name // empty' \
    | head -n1)
if [[ -n "$final_track_name" ]]; then
    log "Nombre de pista final: $final_track_name"
else
    log "Aviso: no se pudo leer el nombre de la pista de vídeo."
fi
if command -v mkvextract >/dev/null 2>&1; then
    if mkvextract tags "$final_tmp" 2>/dev/null | grep -q 'ENCODING_SETTINGS'; then
        log "Tag ENCODING_SETTINGS presente."
    else
        log "Aviso: no se encontró el tag ENCODING_SETTINGS."
    fi
fi

if [[ -n "$CROP_W" && -n "$CROP_H" ]]; then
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
