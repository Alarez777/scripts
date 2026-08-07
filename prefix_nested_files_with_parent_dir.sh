#!/bin/bash
"""
Fue pensado para casos donde quieres poner el nombre del directorio en los archivos
que contiene. Pero lo hace de forma masiva no solo es un directorio se ejecuta en un
directorio superior
"""
set -eu
IFS=$'\n\t'

# Directorio base (ajusta si lo vas a invocar desde otra ubicación)
BASE_DIR="."

# Usamos find para buscar archivos con profundidad exacta 2:
find "$BASE_DIR" -mindepth 2 -maxdepth 2 -type f -print0 |
while IFS= read -r -d '' file; do
    # directorio que contiene el archivo
    parent_dir=$(basename "$(dirname "$file")")
    # nombre original del archivo
    original_name=$(basename "$file")
    # nuevo nombre con espacios alrededor del guion
    new_name="${parent_dir} - ${original_name}"
    
    # si ya comienza con el prefijo, lo saltamos (evita renombrados dobles)
    if [[ "$original_name" == "$parent_dir - "* ]]; then
        echo "Saltando (ya renombrado): $file"
        continue
    fi

    # movemos
    mv -- "$file" "$(dirname "$file")/${new_name}"
    echo "Renombrado: '$original_name' → '${new_name}'"
done

