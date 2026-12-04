#!/bin/bash

set -euo pipefail

usage() {
    printf '%s\n' \
        "Uso: $0 <script.vpy> [directorio_salida] [opciones]" \
        '  -c, --codec CODEC     ffv1 (predeterminado) o x264' \
        '  -r, --crf NUM         Entero de 0 a 51 para x264 (10)' \
        '  -w, --workers NUM     Videos simultaneos (1)' \
        '      --sin-metadatos   No recuperar etiquetas de color del original' \
        '  -h, --help           Mostrar esta ayuda' \
        '' \
        'Procesa los *.mkv del directorio actual. Salida predeterminada: video.' \
        'Conserva matriz, rango, transferencia y primarias conocidas.' \
        'Esto supone que el VPY no convierte la representacion de color.' \
        'No copia audio, subtitulos, HDR dinamico ni etiquetas de entrelazado.' \
        'Cada video tiene un log; se muestra en vivo un trabajo a la vez.' \
        'Escribe directamente el MKV final y titula su pista con el nombre del VPY.' \
        'Los archivos existentes se omiten. Un fallo puede dejar un MKV parcial.'
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

if (( $# == 0 )); then usage; exit 1; fi
case "$1" in -h|--help) usage; exit 0 ;; esac
SCRIPT="$1"
shift
OUTDIR=video
CODEC=ffv1
CRF=10
WORKERS=1
METADATA=1
if (( $# > 0 )) && [[ "$1" != -* ]]; then OUTDIR="$1"; shift; fi
while (( $# > 0 )); do
    case "$1" in
        -c|--codec|-r|--crf|-w|--workers)
            (( $# >= 2 )) || die "$1 requiere un valor"
            case "$1" in
                -c|--codec) CODEC="$2" ;;
                -r|--crf) CRF="$2" ;;
                -w|--workers) WORKERS="$2" ;;
            esac
            shift 2 ;;
        --sin-metadatos) METADATA=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "opcion desconocida: $1" ;;
    esac
done

[[ -f "$SCRIPT" && -r "$SCRIPT" ]] || die "script no legible: $SCRIPT"
[[ "$CODEC" == ffv1 || "$CODEC" == x264 ]] || die 'codec esperado: ffv1 o x264'
[[ "$CRF" =~ ^[0-9]{1,2}$ ]] || die 'CRF debe ser un entero entre 0 y 51'
CRF=$((10#$CRF))
(( CRF <= 51 )) || die 'CRF debe estar entre 0 y 51'
[[ "$WORKERS" =~ ^[0-9]+$ && "$WORKERS" =~ [1-9] ]] || die 'workers debe ser un entero positivo'
# Limitar la longitud antes de usar aritmetica evita desbordamientos.
WORKERS="${WORKERS#"${WORKERS%%[1-9]*}"}"
(( ${#WORKERS} <= 9 )) || die 'workers demasiado grande'
(( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) || die 'se requiere Bash 5.1 o posterior'
for dep in vspipe ffmpeg setsid mktemp rm mkdir tail wc sleep; do
    command -v "$dep" >/dev/null || die "dependencia no disponible: $dep"
done
if (( METADATA )); then
    command -v ffprobe >/dev/null || die 'dependencia no disponible: ffprobe'
fi

[[ "$SCRIPT" == /* ]] || SCRIPT="$PWD/$SCRIPT"
[[ "$OUTDIR" == /* ]] || OUTDIR="$PWD/$OUTDIR"
shopt -s nullglob
files=(./*.mkv)
if (( ${#files[@]} == 0 )); then printf 'No hay archivos *.mkv en el directorio actual.\n'; exit 0; fi
mkdir -p -- "$OUTDIR/logs"
LOGDIR=$(mktemp -d "$OUTDIR/logs/lote.XXXXXXXX")

# Cada worker tiene su propia sesion para poder detener todo su pipeline.
run_video() {
    set -euo pipefail
    local source="$1" script="$2" output="$3" codec="$4" crf="$5"
    shift 5
    local -a encoder
    if [[ "$codec" == ffv1 ]]; then
        encoder=(-c:v ffv1 -level 3)
    else
        encoder=(-c:v libx264 -preset medium -crf "$crf" -pix_fmt yuv420p10le)
    fi
    vspipe --arg "video=$source" -c y4m "$script" - |
        ffmpeg -hide_banner -nostdin -stats -n -i pipe: -map 0:v:0 \
            "${encoder[@]}" "$@" -metadata:s:v:0 "title=${script##*/}" -threads 16 "$output"
}
export -f run_video

declare -A names=() logs=() outputs=()
order=()
display_pid=''
display_worker=''
finished=0
failed=0
skipped=0
probe_pid=''

cleanup() {
    local pid
    trap '' INT TERM
    if [[ -n "$display_pid" ]]; then
        kill "$display_pid" 2>/dev/null || true
        wait "$display_pid" 2>/dev/null || true
    fi
    if [[ -n "$probe_pid" ]]; then
        kill -TERM -- "-$probe_pid" 2>/dev/null || true
        kill -TERM "$probe_pid" 2>/dev/null || true
    fi
    for pid in "${!names[@]}"; do
        kill -TERM -- "-$pid" 2>/dev/null || true
    done
    if (( ${#names[@]} > 0 )) || [[ -n "$probe_pid" ]]; then
        sleep 1
        if [[ -n "$probe_pid" ]]; then
            kill -KILL -- "-$probe_pid" 2>/dev/null || true
            wait "$probe_pid" 2>/dev/null || true
        fi
        for pid in "${!names[@]}"; do
            kill -KILL -- "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            printf '\n[AVISO] Trabajo interrumpido; revisa si quedo un MKV parcial: %q\n' "${outputs[$pid]}" >&2
        done
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

show_worker() {
    local pid="$1" offset="$2"
    printf '\n[EN VIVO] %q\n' "${names[$pid]}" >&2
    # Seguir bytes, no lineas: las estadisticas de FFmpeg usan retornos de carro.
    tail -c "+$offset" -f --pid="$pid" --sleep-interval=0.1 -- "${logs[$pid]}" >&2 &
    display_pid=$!
    display_worker="$pid"
}

reap_one() {
    local pid next offset status=0
    wait -n -p pid "${!names[@]}" || status=$?
    if [[ "$pid" == "$display_worker" ]]; then
        # Esperar a que el visor drene el final del log antes de cambiar de video.
        wait "$display_pid" || true
        display_pid=''
        display_worker=''
    fi
    if (( status == 0 )); then
        finished=$((finished + 1))
        printf '\n[FINALIZADO] %q\n' "${names[$pid]}"
    else
        failed=$((failed + 1))
        printf '\n[ERROR %s] %q | Log: %q\n' "$status" "${names[$pid]}" "${logs[$pid]}" >&2
        printf '[AVISO] Revisa si quedo un MKV parcial: %q\n' "${outputs[$pid]}" >&2
    fi
    unset 'names[$pid]' 'logs[$pid]' 'outputs[$pid]'
    if [[ -z "$display_worker" ]]; then
        for next in "${order[@]}"; do
            [[ -v "names[$next]" ]] || continue
            kill -0 "$next" 2>/dev/null || continue
            # No reproducir el historial de los trabajos que estaban en segundo plano.
            offset=$(wc -c <"${logs[$next]}")
            show_worker "$next" "$((offset + 1))"
            break
        done
    fi
}

printf 'Videos: %s | Workers: %s | Codec: %s | Logs: %q\n' "${#files[@]}" "$WORKERS" "$CODEC" "$LOGDIR"
for f in "${files[@]}"; do
    while (( ${#names[@]} >= WORKERS )); do reap_one; done
    base="${f##*/}"
    suffix="$CODEC"
    [[ "$CODEC" != x264 ]] || suffix="x264.crf$CRF"
    output="$OUTDIR/${base%.mkv}.$suffix.mkv"
    log="$LOGDIR/$base.log"
    if [[ -e "$output" || -L "$output" ]]; then
        printf '[OMITIDO] Ya existe: %q\n' "$output"
        skipped=$((skipped + 1))
        continue
    fi
    color=()
    frame_color=()
    if (( METADATA )); then
        setsid ffprobe -v error -select_streams v:0 \
            -show_entries stream=color_range,color_space,color_transfer,color_primaries \
            -of default=noprint_wrappers=1 "$f" >"$log.probe" 2>"$log" &
        probe_pid=$!
        if ! wait "$probe_pid"; then
            probe_pid=''
            printf '[ERROR] No se pudo analizar %q | Log: %q\n' "$f" "$log" >&2
            failed=$((failed + 1))
            continue
        fi
        probe_pid=''
        probe=$(<"$log.probe")
        rm -- "$log.probe"
        while IFS='=' read -r key value; do
            case "$value" in ''|unknown|unspecified|reserved|N/A) continue ;; esac
            case "$key" in
                color_range) color+=(-color_range "$value"); frame_color+=("range=$value") ;;
                color_space) color+=(-colorspace "$value"); frame_color+=("colorspace=$value") ;;
                color_transfer) color+=(-color_trc "$value"); frame_color+=("color_trc=$value") ;;
                color_primaries) color+=(-color_primaries "$value"); frame_color+=("color_primaries=$value") ;;
            esac
        done <<< "$probe"
        if (( ${#color[@]} < 8 )); then
            printf '[AVISO] Color incompleto en %q; no se inventaran etiquetas.\n' "$f"
        fi
        if (( ${#frame_color[@]} > 0 )); then
            # Etiquetar tambien los frames: algunos encoders priorizan sus propiedades.
            # setparams no convierte los valores de los pixeles.
            printf -v frame_params '%s:' "${frame_color[@]}"
            color+=(-vf "setparams=${frame_params%:}")
        fi
        printf 'Color original:\n%s\n' "$probe" >>"$log"
    fi
    if [[ "$CODEC" == ffv1 ]]; then
        encoder=(-c:v ffv1 -level 3)
    else
        encoder=(-c:v libx264 -preset medium -crf "$CRF" -pix_fmt yuv420p10le)
    fi
    printf -v left '%q ' vspipe --arg "video=$f" -c y4m "$SCRIPT" -
    printf -v right '%q ' ffmpeg -hide_banner -nostdin -stats -n -i pipe: -map 0:v:0 \
        "${encoder[@]}" "${color[@]}" -metadata:s:v:0 "title=${SCRIPT##*/}" -threads 16 "$output"
    printf '[INICIO] %q -> %q\nComando: %s| %s\nLog: %q\n' "$f" "$output" "$left" "$right" "$log"
    printf 'Destino: %q\nComando: %s| %s\n' "$output" "$left" "$right" >>"$log"
    offset=$(wc -c <"$log")
    setsid "$BASH" -c 'run_video "$@"' vapourbatch \
        "$f" "$SCRIPT" "$output" "$CODEC" "$CRF" "${color[@]}" >>"$log" 2>&1 &
    pid=$!
    names[$pid]="$f"
    logs[$pid]="$log"
    outputs[$pid]="$output"
    order+=("$pid")
    if [[ -z "$display_worker" ]]; then show_worker "$pid" "$((offset + 1))"; fi
done
while (( ${#names[@]} > 0 )); do reap_one; done
printf 'Resumen: %s completados, %s omitidos, %s fallidos.\n' "$finished" "$skipped" "$failed"
(( failed == 0 ))
