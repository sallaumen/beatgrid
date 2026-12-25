"""Score an explicit, blind listening sheet against both offline Beatgrid analyses."""
import argparse
from bisect import bisect_left
import hashlib
import json
from pathlib import Path
import subprocess
import sys


def validate(sheet, audio):
    """Match the bytes first, before invoking either decoder."""
    if not isinstance(sheet, dict) or type(sheet.get("version")) is not int or sheet["version"] != 1:
        raise ValueError("invalid listening sheet")
    with audio.open("rb") as file:
        if hashlib.file_digest(file, "sha256").hexdigest() != sheet.get("sha256"):
            raise ValueError("recording mismatch")
    duration, beats = sheet.get("duration_ms"), sheet.get("beats_ms")
    if type(duration) is not int or duration <= 0 or not isinstance(beats, list):
        raise ValueError("invalid timeline")
    intro, bpm, key, mode = (sheet.get(k) for k in ("intro_ms", "bpm", "key", "mode"))
    for time in beats + ([] if intro is None else [intro]):
        if type(time) is not int or not 0 <= time < duration:
            raise ValueError("time outside recording")
    # No detection can score twice within the 35 ms tolerance.
    if any(b - a <= 70 for a, b in zip(beats, beats[1:])):
        raise ValueError("marks must be ordered and distinct")
    if bpm is not None and (type(bpm) not in (float, int) or not 0 < bpm <= 400):
        raise ValueError("invalid tempo")
    if key is not None or mode is not None:
        if type(key) is not int or key not in range(12) or type(mode) is not int or mode not in (0, 1):
            raise ValueError("invalid key")
    if not beats and intro is None and bpm is None and key is None:
        raise ValueError("empty sheet")
    return sheet


def difference(value, target):
    return None if value is None or target is None else round(value - target, 2)


def grid(marks, measured):
    beats = measured["beats"]
    offsets = []
    for time in marks["beats_ms"]:
        index = bisect_left(beats, time)
        near = beats[max(0, index - 1):index + 1]
        offsets.append(min((beat - time for beat in near), key=abs, default=None))
    return {"offsets_ms": offsets, "hits": sum(v is not None and abs(v) <= 35 for v in offsets),
            "bpm": measured["bpm"], "bpm_error": difference(measured["bpm"], marks.get("bpm"))}


def compare(marks, track, markers):
    key_matches = None
    if marks.get("key") is not None and track["key"] is not None:
        key_matches = (track["key"], track["mode"]) == (marks["key"], marks["mode"])
    return {"track": grid(marks, track), "markers": grid(marks, markers),
            "intro_ms": markers["intro_ms"], "intro_error_ms": difference(markers["intro_ms"], marks.get("intro_ms")),
            "key": track["key"], "mode": track["mode"], "key_matches": key_matches}


def evaluate(audio, sheet):
    marks = validate(sheet, audio)
    import marker_analyze
    from analyze import analyze

    path = str(audio.resolve(strict=True))
    signal = marker_analyze.decode(path)
    if abs(len(signal) * 1000 / marker_analyze.SR - marks["duration_ms"]) > 250:
        raise ValueError("duration mismatch")
    bpm, times, _ = marker_analyze.beat_grid(signal)
    markers = {"bpm": bpm, "beats": [round(float(time) * 1000) for time in times],
               "intro_ms": marker_analyze.intro_cue(signal, times)}
    return compare(marks, analyze(path), markers)


def describe(report, marks):
    lines = []
    count = len(marks["beats_ms"])
    if count:
        lines.append("Batidas marcadas · até 35 ms de diferença. Sinal positivo indica detecção atrasada.")
    for name, label in (("track", "Faixa"), ("markers", "Marcadores")):
        result = report[name]
        if count:
            differences = " ".join("—" if x is None else f"{x:+}" for x in result["offsets_ms"])
            lines.append(f"{label} · {result['hits']}/{count} acertos · diferenças em ms  {differences}")
        if marks.get("bpm") is not None:
            value = result["bpm_error"]
            detail = "sem estimativa" if value is None else f"{value:+.2f} BPM".replace(".", ",")
            lines.append(f"{label} · erro de andamento  {detail}")
    if marks.get("intro_ms") is not None:
        delta = report["intro_error_ms"]
        lines.append("Entrada · " + ("sem estimativa" if delta is None else f"{delta:+} ms"))
    if marks.get("key") is not None:
        matches = report["key_matches"]
        key = "sem estimativa"
        if matches is not None:
            note = "Dó Dó♯ Ré Ré♯ Mi Fá Fá♯ Sol Sol♯ Lá Lá♯ Si".split()[report["key"]]
            quality = "maior" if report["mode"] else "menor"
            key = f"{note} {quality} · " + ("confere" if matches else "difere da marcação")
        lines.append(f"Tom detectado · {key}")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description="Compare uma gravação local com as marcações de ouvido.")
    parser.add_argument("audio", type=Path)
    parser.add_argument("marcas", type=Path)
    parser.add_argument("--json", action="store_true", help="resultado para outro programa")
    args = parser.parse_args()
    try:
        if not args.audio.is_file() or not args.marcas.is_file():
            raise FileNotFoundError
        marks = json.loads(args.marcas.read_text(encoding="utf-8"))
        report = evaluate(args.audio, marks)
    except (FileNotFoundError, ImportError):
        sys.exit("Confira os arquivos, o Python de análise, ffmpeg e ffprobe.")
    except (ValueError, UnicodeError):
        sys.exit("Confira a folha de marcações e use a mesma gravação, sem editar ou converter.")
    except (OSError, RuntimeError, subprocess.CalledProcessError):
        sys.exit("Falha ao ler a gravação. Confira o formato e se o arquivo está completo.")
    print(json.dumps(report, allow_nan=False) if args.json else describe(report, marks))


if __name__ == "__main__":
    main()
