#!/bin/bash
# Su uso fue pensado en podcast.
# Lo que hace es poner el nombre del directorio al inico de los archivos
# de esta forma si tienes "podcast nuevo" y dentro archivos numerados 
# les agrega el nombre del podcast al inicio dejando "podcast nuevo - 01"


# Verifica que se proporcione un argumento (la carpeta)
if [ $# -eq 0 ]; then
    echo "Por favor, proporciona el nombre de la carpeta."
    exit 1
fi

# Asigna el nombre de la carpeta desde el argumento
carpeta="$1"

# Verifica que la carpeta exista
if [ ! -d "$carpeta" ]; then
    echo "La carpeta no existe."
    exit 1
fi

# Obtiene solo el nombre de la carpeta (sin la ruta)
nombre_carpeta=$(basename "$carpeta")

# Recorre todos los archivos en la carpeta
for archivo in "$carpeta"/*; do
    # Verifica que sea un archivo
    if [ -f "$archivo" ]; then
        # Obtiene el nombre del archivo
        nombre_archivo=$(basename "$archivo")
        # Nuevo nombre del archivo, anteponiendo el nombre de la carpeta
        nuevo_nombre="$carpeta/${nombre_carpeta} - ${nombre_archivo}"
        # Renombra el archivo
        mv "$archivo" "$nuevo_nombre"
    fi
done

echo "Los archivos han sido renombrados con éxito."

