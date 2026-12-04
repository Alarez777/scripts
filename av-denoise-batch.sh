#!/bin/bash

set -euo pipefail

usage() {
    printf '%s\n' \
        "Uso: $0 [opciones]" \
        '  -w,  --workers NUM           Workers internos de av-denoise' \
        '  -ls, --lambda-ht-scale NUM   Escala lambda (av-denoise: 0.1 a 10)' \
        '  -ss, --sigma-scale NUM       Escala de sigma' \
        '  -cm, --channel-mode MODO     luma (predeterminado), chroma, luma,chroma o yuv' \
        '       --device DISPOSITIVO   discrete:0 (predeterminado)' \
        '       --avds                 Genera .avds y tabla FGS .fgs.tbl' \
        '       --sin-metadatos        No recuperar las etiquetas de color originales' \
        '  -h,  --help                 Mostrar esta ayuda' \
        '' \
        'Procesa secuencialmente los *.mkv del directorio actual con nl4d,' \
        'preset slow y Vulkan. Salida FFV1 nivel 3 en video/.' \
        'Workers y escalas se omiten cuando no se especifican.' \
        'Conserva rango, matriz, transferencia, primarias y ubicacion del croma' \
        'conocidos, suponiendo que av-denoise conserva su representacion.' \
        'No copia audio, subtitulos, capitulos ni metadatos HDR adicionales.' \
        'Con --avds, cada video genera tambien <stem>.avds y <stem>.fgs.tbl;' \
        'se informa el tiempo de sintesis de la tabla.' \
        'El .tbl se puede regenerar desde el .avds sin repetir el denoise.' \
        '--avds requiere luma (no vale chroma solo) y av-denoise 0.7 o superior.' \
        'Imprime el pipeline al inicio de cada video y guarda un log individual.' \
        'Muestra la salida en vivo y escribe el MKV en video/ mediante un temporal;' \
        'el nombre final solo aparece cuando el video termino bien.' \
        'Omite resultados existentes y continua si falla un video.' \
        'Un fallo o interrupcion elimina los temporales y no deja un MKV final parcial.' \
        '' \
        "Ejemplo: $0 -w 2 -ls 0.95 -ss 0.7 -cm luma,chroma --avds"
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

# Microsegundos para medir la sintesis de la tabla. EPOCHREALTIME existe en Bash 5;
# si no, se usa la resolucion de segundos de SECONDS.
now_us() {
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        local value=${EPOCHREALTIME//[.,]/}
        printf '%s\n' "$value"
    else
        printf '%s000000\n' "$SECONDS"
    fi
}

workers=''
lambda=''
sigma=''
channel=luma
device=discrete:0
metadata=1
grain=0
grain_planes=''
while (( $# > 0 )); do
    case "$1" in
        -w|--workers|-ls|--lambda-ht-scale|-ss|--sigma-scale|-cm|--channel-mode|--device)
            (( $# >= 2 )) || die "$1 requiere un valor"
            [[ -n "$2" && "$2" != -* ]] || die "$1 requiere un valor valido"
            case "$1" in
                -w|--workers) workers="$2" ;;
                -ls|--lambda-ht-scale) lambda="$2" ;;
                -ss|--sigma-scale) sigma="$2" ;;
                -cm|--channel-mode) channel="$2" ;;
                --device) device="$2" ;;
            esac
            shift 2 ;;
        --avds) grain=1; shift ;;
        --sin-metadatos) metadata=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "opcion desconocida: $1" ;;
    esac
done

if [[ -n "$workers" ]]; then
    [[ "$workers" =~ ^[0-9]+$ && "$workers" =~ [1-9] ]] || die 'workers debe ser un entero positivo'
fi
for scale in "$lambda" "$sigma"; do
    # av-denoise valida los limites numericos; aqui rechazamos texto y NaN/Inf.
    [[ -z "$scale" || "$scale" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)([eE][+-]?[0-9]+)?$ ]] || die 'las escalas deben ser numeros no negativos'
done
case "$channel" in
    luma|chroma|luma,chroma|chroma,luma|yuv) ;;
    *) die 'channel-mode esperado: luma, chroma, luma,chroma o yuv' ;;
esac
if (( grain )); then
    case "$channel" in
        chroma) die '--avds mide grano de luma; --channel-mode chroma no es compatible' ;;
        luma) grain_planes=luma ;;
        *) grain_planes=luma,chroma ;;
    esac
fi

# Modo que tendria un archivo creado por ffmpeg con el umask actual.
# mktemp crea los temporales en 0600; el resultado final debe conservar el umask.
# El propietario conserva siempre lectura y escritura.
output_mode=$(printf '%04o' $(( (0666 & ~0$(umask)) | 0600 )))

shopt -s nullglob
files=()
for f in ./*.mkv; do [[ ! -f "$f" ]] || files+=("$f"); done
if (( ${#files[@]} == 0 )); then
    printf 'No hay archivos *.mkv en el directorio actual.\n'
    exit 0
fi
for dep in av-denoise ffmpeg setsid mktemp mkdir tee rm sleep mv chmod; do
    command -v "$dep" >/dev/null || die "dependencia no disponible: $dep"
done
if (( grain )); then
    nl4d_help=$(av-denoise nl4d --help 2>&1) || die 'no se pudo consultar av-denoise nl4d --help'
    [[ "$nl4d_help" == *--export-avds* ]] || die 'se requiere av-denoise 0.7+ con --export-avds'
    synth_help=$(av-denoise synthesize av1-fgs --help 2>&1) || die 'se requiere av-denoise 0.7+ con synthesize av1-fgs'
    [[ "$synth_help" == *--planes* ]] || die 'av-denoise synthesize av1-fgs no admite --planes'
fi
if (( metadata )); then
    command -v ffprobe >/dev/null || die 'dependencia no disponible: ffprobe'
    # No perder silenciosamente la ubicacion del croma en versiones antiguas.
    params_help=$(ffmpeg -hide_banner -h filter=setparams 2>&1)
    [[ "$params_help" == *chroma_location* ]] || die 'se requiere FFmpeg con chroma_location en setparams'
fi

outdir="$PWD/video"
mkdir -p -- "$outdir/logs"
logdir=$(mktemp -d "$outdir/logs/denoise.XXXXXXXX")
denoise=(av-denoise --preset slow --accelerators vulkan --device "$device" --channel-mode "$channel" nl4d)
optional=()
[[ -z "$workers" ]] || optional+=(--workers "$workers")
[[ -z "$lambda" ]] || optional+=(--lambda-ht-scale "$lambda")
[[ -z "$sigma" ]] || optional+=(--sigma-scale "$sigma")
stem_suffix=denoise
[[ -z "$sigma" ]] || stem_suffix+=".ss$sigma"
[[ -z "$lambda" ]] || stem_suffix+=".lhs$lambda"
stem_suffix+=".$channel"

active_pid=''
active_output=''
active_avds=''
cleanup() {
    trap '' INT TERM
    local interrupted=0
    if [[ -n "$active_pid" ]]; then
        interrupted=1
        kill -TERM -- "-$active_pid" 2>/dev/null || true
        kill -TERM "$active_pid" 2>/dev/null || true
        sleep 1
        kill -KILL -- "-$active_pid" 2>/dev/null || true
        wait "$active_pid" 2>/dev/null || true
        active_pid=''
    fi
    if [[ -n "$active_output" ]]; then
        rm -f -- "$active_output" 2>/dev/null || true
        active_output=''
    fi
    if [[ -n "$active_avds" ]]; then
        rm -f -- "$active_avds" "${active_avds}.tmp" 2>/dev/null || true
        active_avds=''
    fi
    if (( interrupted )); then
        printf '\n[AVISO] Trabajo interrumpido; se eliminaron los temporales.\n' >&2
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Genera la tabla FGS desde el .avds y mide lo que tarda. Deja el tiempo en last_table_us.
last_table_us=0
run_synthesize() {
    local avds_file=$1
    local table_file=$2
    local log_file=$3
    local source_file=$4
    local -a synth_cmd
    local synth_display start end elapsed_us elapsed_ms status

    synth_cmd=(av-denoise synthesize av1-fgs --input "$avds_file" --output "$table_file" --planes "$grain_planes")
    printf -v synth_display '%q ' "${synth_cmd[@]}"
    printf 'Tabla FGS: %q\nComando: %s\n' "$table_file" "$synth_display" >>"$log_file"

    start=$(now_us)
    setsid "$BASH" -c '
        set -euo pipefail
        log="$1"
        shift
        "$@" 2>&1 | tee -a -- "$log" >&2
    ' av-denoise-batch "$log_file" "${synth_cmd[@]}" &
    active_pid=$!
    status=0
    wait "$active_pid" || status=$?
    active_pid=''
    end=$(now_us)

    if (( status == 0 )) && [[ ! -s "$table_file" ]]; then
        printf '[ERROR] synthesize termino pero no creo la tabla FGS %q\n' "$table_file" >&2
        status=1
    fi

    elapsed_us=$((end - start))
    (( elapsed_us >= 0 )) || elapsed_us=0
    last_table_us=$elapsed_us
    elapsed_ms=$((elapsed_us / 1000))
    if (( status == 0 )); then
        printf '[TABLA] %q generada en %d.%03d s\n' \
            "$table_file" $((elapsed_ms / 1000)) $((elapsed_ms % 1000))
        printf 'Tabla FGS generada en %d.%03d s\n' \
            $((elapsed_ms / 1000)) $((elapsed_ms % 1000)) >>"$log_file"
        return 0
    fi

    printf '[ERROR %s] No se pudo generar la tabla FGS de %q (tras %d.%03d s) | Log: %q\n' \
        "$status" "$source_file" $((elapsed_ms / 1000)) $((elapsed_ms % 1000)) "$log_file" >&2
    printf 'Tabla FGS fallida tras %d.%03d s\n' \
        $((elapsed_ms / 1000)) $((elapsed_ms % 1000)) >>"$log_file"
    return "$status"
}

finished=0
failed=0
skipped=0
table_total_us=0
printf 'Videos: %s | Codec: FFV1 | Logs: %q\n' "${#files[@]}" "$logdir"
for f in "${files[@]}"; do
    base="${f##*/}"
    stem="${base%.mkv}.$stem_suffix"
    output="$outdir/$stem.ffv1.mkv"
    avds_path="$outdir/$stem.avds"
    table_path="$outdir/$stem.fgs.tbl"
    log="$logdir/$base.log"

    if [[ -e "$output" || -L "$output" ]]; then
        if (( ! grain )); then
            printf '[OMITIDO] Ya existe: %q\n' "$output"
            skipped=$((skipped + 1))
            continue
        fi
        if [[ -f "$avds_path" && -s "$avds_path" ]]; then
            if [[ -f "$table_path" && -s "$table_path" ]]; then
                printf '[OMITIDO] Ya existe: %q (con .avds y .fgs.tbl)\n' "$output"
                skipped=$((skipped + 1))
                continue
            fi
            printf '[TABLA] Falta la tabla FGS de %q; se genera desde %q\n' "$output" "$avds_path"
            if run_synthesize "$avds_path" "$table_path" "$log" "$f"; then
                table_total_us=$((table_total_us + last_table_us))
                finished=$((finished + 1))
                printf '\n[FINALIZADO] %q (tabla FGS generada)\n' "$f"
            else
                table_total_us=$((table_total_us + last_table_us))
                failed=$((failed + 1))
            fi
            continue
        fi
        printf '[AVISO] %q existe pero falta %q; se reprocesa para generar las medidas de grano.\n' "$output" "$avds_path"
    fi

    color=()
    frame_color=()
    if (( metadata )); then
        setsid ffprobe -v error -select_streams v:0 \
            -show_entries stream=color_range,color_space,color_transfer,color_primaries,chroma_location \
            -of default=noprint_wrappers=1 "$f" >"$log.probe" 2>"$log" &
        active_pid=$!
        status=0
        wait "$active_pid" || status=$?
        active_pid=''
        if (( status != 0 )); then
            printf '[ERROR %s] No se pudo analizar %q | Log: %q\n' "$status" "$f" "$log" >&2
            failed=$((failed + 1))
            continue
        fi
        probe=$(<"$log.probe")
        rm -- "$log.probe"
        while IFS='=' read -r key value; do
            case "$value" in ''|unknown|unspecified|reserved|N/A) continue ;; esac
            case "$key" in
                color_range) color+=(-color_range "$value"); frame_color+=("range=$value") ;;
                color_space) color+=(-colorspace "$value"); frame_color+=("colorspace=$value") ;;
                color_transfer) color+=(-color_trc "$value"); frame_color+=("color_trc=$value") ;;
                color_primaries) color+=(-color_primaries "$value"); frame_color+=("color_primaries=$value") ;;
                chroma_location) color+=(-chroma_sample_location "$value"); frame_color+=("chroma_location=$value") ;;
            esac
        done <<< "$probe"
        if (( ${#frame_color[@]} < 5 )); then
            printf '[AVISO] Color/croma incompleto en %q; no se inventaran etiquetas.\n' "$f"
        fi
        if (( ${#frame_color[@]} > 0 )); then
            # setparams etiqueta los frames sin convertir sus valores de color.
            printf -v frame_params '%s:' "${frame_color[@]}"
            color+=(-vf "setparams=${frame_params%:}")
        fi
        printf 'Color original:\n%s\n' "$probe" >>"$log"
    fi

    if ! tmp_output=$(mktemp "$outdir/.${stem}.ffv1.XXXXXXXX.mkv"); then
        printf '[ERROR] No se pudo crear el temporal para %q\n' "$f" >&2
        failed=$((failed + 1))
        continue
    fi
    chmod -- "$output_mode" "$tmp_output" 2>/dev/null || true
    active_output="$tmp_output"

    avds_tmp=''
    if (( grain )); then
        if ! avds_tmp=$(mktemp "$outdir/.${stem}.avds.XXXXXXXX"); then
            printf '[ERROR] No se pudo crear el temporal de grano para %q\n' "$f" >&2
            rm -f -- "$tmp_output" 2>/dev/null || true
            active_output=''
            failed=$((failed + 1))
            continue
        fi
        active_avds="$avds_tmp"
    fi

    source_cmd=("${denoise[@]}" --input "$f" "${optional[@]}")
    if (( grain )); then
        source_cmd+=(--export-avds "$avds_tmp")
    fi
    # Las opciones del encoder quedan separadas del analisis de color.
    encode_cmd=(ffmpeg -hide_banner -nostdin -stats -y -i pipe: -map 0:v:0
        "${color[@]}" -c:v ffv1 -level 3 -threads 16 "$tmp_output")
    printf -v left '%q ' "${source_cmd[@]}"
    printf -v right '%q ' "${encode_cmd[@]}"
    printf '[INICIO] %q -> %q\nComando: %s| %s\nLog: %q\n' "$f" "$output" "$left" "$right" "$log"
    printf 'Destino: %q\nComando: %s| %s\n' "$output" "$left" "$right" >>"$log"
    printf 'Temporal FFV1: %q\n' "$tmp_output" >>"$log"
    if (( grain )); then
        printf 'Medidas de grano: %q\nTemporal grano: %q\n' \
            "$avds_path" "$avds_tmp" >>"$log"
    fi
    # Pasar arrays, no evaluar el texto mostrado. Sesion propia para cancelar el pipeline.
    setsid "$BASH" -c '
        set -euo pipefail
        log="$1"
        count="$2"
        shift 2
        source_cmd=("${@:1:count}")
        shift "$count"
        # pipefail conserva tambien los fallos del pipeline anterior a tee.
        { "${source_cmd[@]}" | "$@"; } 2>&1 | tee -a -- "$log" >&2
    ' av-denoise-batch "$log" "${#source_cmd[@]}" "${source_cmd[@]}" "${encode_cmd[@]}" &
    active_pid=$!
    status=0
    wait "$active_pid" || status=$?
    active_pid=''

    if (( status != 0 )); then
        failed=$((failed + 1))
        rm -f -- "$tmp_output" 2>/dev/null || true
        active_output=''
        if (( grain )); then
            rm -f -- "$avds_tmp" "${avds_tmp}.tmp" 2>/dev/null || true
            active_avds=''
        fi
        printf '\n[ERROR %s] %q | Log: %q\n' "$status" "$f" "$log" >&2
        printf '[AVISO] Se eliminaron los temporales; el MKV final no se toco.\n' >&2
        continue
    fi

    if [[ ! -s "$tmp_output" ]]; then
        printf '[ERROR] ffmpeg no genero un MKV valido para %q | Log: %q\n' "$f" "$log" >&2
        rm -f -- "$tmp_output" 2>/dev/null || true
        active_output=''
        if (( grain )); then
            rm -f -- "$avds_tmp" "${avds_tmp}.tmp" 2>/dev/null || true
            active_avds=''
        fi
        failed=$((failed + 1))
        continue
    fi
    if (( grain )) && [[ ! -s "$avds_tmp" ]]; then
        printf '[ERROR] av-denoise no genero el .avds de %q | Log: %q\n' "$f" "$log" >&2
        rm -f -- "$tmp_output" 2>/dev/null || true
        rm -f -- "$avds_tmp" "${avds_tmp}.tmp" 2>/dev/null || true
        active_output=''
        active_avds=''
        failed=$((failed + 1))
        continue
    fi

    if ! mv -f -- "$tmp_output" "$output"; then
        printf '[ERROR] No se pudo mover el resultado temporal a %q | Log: %q\n' "$output" "$log" >&2
        rm -f -- "$tmp_output" 2>/dev/null || true
        active_output=''
        if (( grain )); then
            rm -f -- "$avds_tmp" "${avds_tmp}.tmp" 2>/dev/null || true
            active_avds=''
        fi
        failed=$((failed + 1))
        continue
    fi
    active_output=''

    if (( grain )); then
        if ! mv -f -- "$avds_tmp" "$avds_path"; then
            printf '[ERROR] No se pudo mover el .avds temporal a %q | Log: %q\n' "$avds_path" "$log" >&2
            rm -f -- "$avds_tmp" "${avds_tmp}.tmp" 2>/dev/null || true
            active_avds=''
            # El FFV1 ya es el nuevo; los sidecars viejos ya no le corresponden.
            rm -f -- "$avds_path" "$table_path" "${table_path}.tmp" 2>/dev/null || true
            failed=$((failed + 1))
            continue
        fi
        active_avds=''
        # La tabla anterior, si existia, ya no corresponde al nuevo .avds.
        rm -f -- "$table_path" "${table_path}.tmp" 2>/dev/null || true
        if run_synthesize "$avds_path" "$table_path" "$log" "$f"; then
            table_total_us=$((table_total_us + last_table_us))
            finished=$((finished + 1))
            printf '\n[FINALIZADO] %q | Tabla FGS generada\n' "$f"
        else
            table_total_us=$((table_total_us + last_table_us))
            failed=$((failed + 1))
        fi
    else
        finished=$((finished + 1))
        printf '\n[FINALIZADO] %q\n' "$f"
    fi
done
printf 'Resumen: %s completados, %s omitidos, %s fallidos.\n' "$finished" "$skipped" "$failed"
if (( grain )); then
    elapsed_ms=$((table_total_us / 1000))
    printf 'Tiempo total en tablas FGS: %d.%03d s\n' $((elapsed_ms / 1000)) $((elapsed_ms % 1000))
fi
(( failed == 0 ))
