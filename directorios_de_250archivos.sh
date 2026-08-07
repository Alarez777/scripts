#!/bin/bash

# Script pensado para dividir los archivos en directorios de 250 elementos
# por limitacion del estereo de las camionetas que no reproducen mas.
# Define el directorio de origen como el directorio actual
DIRECTORIO_ORIGEN=$(pwd)
ARCHIVOS_POR_CARPETA=250
CONTADOR=0
CARPETA_NUMERO=1

# Crea la primera carpeta
mkdir -p "$DIRECTORIO_ORIGEN/$CARPETA_NUMERO"

# Itera sobre todos los archivos en el directorio de origen
for archivo in "$DIRECTORIO_ORIGEN"/*; do
  # Verifica si el archivo es un archivo regular y no una carpeta
  if [ -f "$archivo" ]; then
    # Si el contador alcanza el límite, crea una nueva carpeta
    if [ $CONTADOR -ge $ARCHIVOS_POR_CARPETA ]; then
      CONTADOR=0
      CARPETA_NUMERO=$((CARPETA_NUMERO + 1))
      mkdir -p "$DIRECTORIO_ORIGEN/$CARPETA_NUMERO"
    fi

    # Mueve el archivo a la carpeta actual
    mv "$archivo" "$DIRECTORIO_ORIGEN/$CARPETA_NUMERO"
    CONTADOR=$((CONTADOR + 1))
  fi
done

echo "Archivos distribuidos en carpetas exitosamente."

