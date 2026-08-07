#!/usr/bin/env python3

import os
import re
import shutil

path = "./"
files = [entry.name for entry in os.scandir(path) if entry.is_file()]

list_seasons = [
    [f"Season {str(n).rjust(2,'0')}", f"S{str(n).rjust(2,'0')}E"] for n in range(100)
]
dictionary = {}
"""Se clasifican los archivos por su temporada"""
for season in list_seasons:
    files_in_season = [f for f in files if re.search(season[1], f)]
    if files_in_season:
        dictionary[season[0]] = files_in_season
"""Crear carpetas con el nombre de las keys del diccionario"""
for season_name, files_in_season in dictionary.items():
    folder_path = os.path.join(path, season_name)
    try:
        os.mkdir(folder_path)
        print(f"Se creo {folder_path} con exito")
    except FileExistsError:
        print(f"No se creo {folder_path} porque ya existe")
    for file_name in files_in_season:
        source_file_path = os.path.join(path, file_name)
        shutil.move(source_file_path, folder_path)
