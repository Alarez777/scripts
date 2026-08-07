#!/usr/bin/env python3
import json
import sys

"""
La idea de este script es para json de audible convertirlos aun formato usable por m4a.
de esta forma conservar la informacion de capitulos etc
"""

def miliseconds_to_hmm(total_miliseconds: int) -> list:
    miliseconds = int(total_miliseconds % 1000)
    seconds_total = (total_miliseconds - miliseconds) / 1000
    seconds = int(seconds_total % 60)
    minutes_total = (seconds_total - seconds) / 60
    minutes = int(minutes_total % 60)
    hours = int((minutes_total - minutes) / 60)
    return [hours, minutes, seconds, miliseconds]


def format_hmm(hmm: list) -> str:
    hours = hmm[0]
    minutes = hmm[1]
    seconds = hmm[2]
    miliseconds = hmm[3]
    return f"{hours:02d}:{minutes:02d}:{seconds:02d}.{miliseconds:03d}"


def read_json(name_file: str) -> dict:
    try:
        with open(name_file, "r") as file:
            data = json.load(file)
            return data
    except FileNotFoundError:
        print(f"El archivo {name_file} no se encuentra.")
        sys.exit(1)
    except json.JSONDecodeError:
        print(f"El archivo {name_file} no contiene un JSON válido.")
        sys.exit(1)


def print_head(lenght: str):
    print("## artist: artist")
    print("## title: title")
    print("##")
    print(f"## total-duration: {lenght}")
    print("##")


def main():
    if len(sys.argv) != 2:
        print("Uso: python leer_json.py <nombre_archivo.json>")
        sys.exit(1)
    name_file = sys.argv[1]
    data = read_json(name_file)
    all_chapters = data["content_metadata"]["chapter_info"]["chapters"]
    lenght_ms = data["content_metadata"]["chapter_info"]["runtime_length_ms"]
    lenght = format_hmm(miliseconds_to_hmm(lenght_ms))
    print_head(lenght)
    for chapter in all_chapters:
        title = chapter["title"]
        ms = chapter["start_offset_ms"]
        hsm = format_hmm(miliseconds_to_hmm(ms))
        print(f"{hsm} {title}")


main()
