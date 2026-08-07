#!/bin/bash
"""
Se penso para que cree un directorio para cada video
y meta dentro ese mismo mkv
"""
shopt -s nullglob

for movie in *.mkv *.mp4 *.m4v *.avi; do
    # Si no hay coincidencias, salta
    [[ -e "$movie" ]] || continue

    # Quitar la extensión
    base="${movie%.*}"

    mkdir -p "$base"

    for f in "$base"*; do
        # si es el directorio destino, saltar
        [[ "$f" == "$base" ]] && continue
        mv "$f" "$base"/
    done
done

