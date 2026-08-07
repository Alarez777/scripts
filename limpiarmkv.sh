#!/usr/bin/env bash
set -euo pipefail
"""
Fure creado para quitar el spam puesto en los nombres de las pistas en mkv.
como paginas web o usuarios.
"""
# limpiarmkv.sh
# Uso:
#   ./limpiarmkv.sh "[texto_a_quitar]"                -> procesa todos los .mkv del dir
#   ./limpiarmkv.sh "[texto_a_quitar]" archivo.mkv    -> procesa solo ese(s) archivo(s)
#   ./limpiarmkv.sh "[t1]" "[t2]" ... archivo.mkv     -> soporta múltiples tokens a quitar

if ! command -v mkvpropedit &>/dev/null; then
  echo "Error: mkvpropedit no está instalado." >&2; exit 1
fi
if ! command -v jq &>/dev/null; then
  echo "Error: jq no está instalado." >&2; exit 1
fi

if [[ $# -lt 1 ]]; then
  echo "Uso: $0 \"texto_a_quitar\" [\"otro_texto\"] ... [archivo.mkv ...]" >&2
  exit 1
fi

# tokens a quitar (pueden ser varios)
tokens=()
# recoger tokens hasta encontrar un argumento que termine con .mkv o si hay -- separemos (simple heurística)
# para simplicidad: todos los args que no terminen en .mkv serán tokens; los que terminen en .mkv serán archivos.
files=()
for arg in "$@"; do
  if [[ "$arg" == *.mkv ]]; then
    files+=( "$arg" )
  else
    tokens+=( "$arg" )
  fi
done

# si no se pasaron archivos, procesar todos los .mkv del directorio
if [[ ${#files[@]} -eq 0 ]]; then
  shopt -s nullglob
  files=( *.mkv )
fi

if [[ ${#files[@]} -eq 0 ]]; then
  echo "No se encontraron archivos .mkv para procesar." >&2
  exit 0
fi

for archivo in "${files[@]}"; do
  if [[ ! -e "$archivo" ]]; then
    echo "Archivo no encontrado: $archivo" >&2
    continue
  fi

  echo "Procesando: $archivo"
  tracks_json=$(mkvmerge -J "$archivo")
  total=$(printf '%s' "$tracks_json" | jq '.tracks | length')

  for ((i=0; i<total; i++)); do
    nombre=$(printf '%s' "$tracks_json" | jq -r ".tracks[$i].properties.track_name")
    id=$(printf '%s' "$tracks_json" | jq -r ".tracks[$i].id")

    if [[ "$nombre" == "null" || -z "$nombre" ]]; then
      continue
    fi

    nuevo="$nombre"
    # Reemplazo literal para cada token (no regex)
    for t in "${tokens[@]}"; do
      nuevo=${nuevo//"$t"/}
    done

    # limpiar corchetes o paréntesis vacíos que hayan quedado
    nuevo=${nuevo//'[]'/}
    nuevo=${nuevo//'()'/}

    # colapsar espacios y trim (sed usado solo para whitespace, no para reemplazos con corchetes)
    nuevo="$(printf '%s' "$nuevo" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]{2,}/ /g')"

    if [[ "$nuevo" == "$nombre" ]]; then
      # nada que cambiar
      continue
    fi

    if [[ -z "$nuevo" ]]; then
      # seguridad: si al quitar quedó vacío, NO aplicamos el cambio automáticamente
      echo "  Aviso: Pista ID $id: \"$nombre\" → \"\" (se omite para evitar dejar nombre vacío)."
      continue
    fi

    echo "  Pista ID $id: \"$nombre\" → \"$nuevo\""
    # IMPORTANT: usamos track:@$((i+1)) para evitar desfase (mkvmerge .tracks es 0-based, @N es 1-based)
    mkvpropedit "$archivo" --edit track:@$((i+1)) --set "name=$nuevo" >/dev/null
  done
done

