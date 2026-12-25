"""Generate eight diagnostic signals. Only write to a new directory."""
import json
import subprocess
import sys
import wave
from pathlib import Path

import numpy as np

root = Path(sys.argv[1])
root.mkdir()
cases = ["01-vbr.mp3", "02-header.mp3", "03-clipped.wav", "04-silence.wav",
         "05-mono.wav", "06-rate.wav", "07-cover.mp3", "08-ação 🎧.wav"]


def ff(*args):
    return subprocess.check_output(["ffmpeg", "-v", "error", "-nostdin", *args])


def probe(file, *args):
    return subprocess.check_output(["ffprobe", "-v", "error", *args, "-of", "csv=p=0", file], text=True)


def loudness(file):
    result = subprocess.run(["ffmpeg", "-hide_banner", "-nostdin", "-i", file, "-map", "0:a:0",
                             "-af", "loudnorm=print_format=json", "-f", "null", "-"],
                            check=True, capture_output=True, text=True)
    return json.loads(result.stderr[result.stderr.rfind("{"):])


for index, name in enumerate(cases, 1):
    target = root / name
    rate, channels = (48000 if index == 6 else 44100), (1 if index == 5 else 2)
    t = np.arange(16 * rate) / rate
    beat = t % .5
    # Continuous tones and one transient every half second. Vary the overtone
    # so a duplicate detector cannot paper over a missing case.
    tone = np.sin(2*np.pi*220*t) + .37*np.sin(2*np.pi*330*t) + .23*np.sin(2*np.pi*(435+index)*t)
    signal = .20 * (tone + 1.5*np.exp(-42*beat)*np.sin(2*np.pi*82*beat))
    if index == 4:
        signal[t < 2] = 0
    if index == 3:
        signal *= 8
        assert np.sum(np.abs(signal) > 1) > 10000
    raw = root.parent / f"raw-{index}.wav"
    with wave.open(str(raw), "wb") as out:
        out.setparams((channels, 2, rate, 0, "NONE", ""))
        out.writeframes((signal.clip(-1, 1)*32767).astype("<i2").repeat(channels).tobytes())
    args = ["-i", raw]
    if index == 7:
        # No compression shortcut: make the attached PNG larger than the audio.
        cover = root.parent / "large.png"
        noise = np.random.default_rng(25).bytes(1800*1800*3)
        subprocess.run(["ffmpeg", "-v", "error", "-f", "rawvideo", "-pix_fmt", "rgb24",
                        "-s", "1800x1800", "-i", "pipe:0", "-frames:v", "1", cover], input=noise, check=True)
        assert cover.stat().st_size > 9_000_000
        args += ["-i", cover, "-map", "0:a", "-map", "1:v", "-c:v", "copy", "-disposition:v", "attached_pic"]
    if index != 3:
        gain = -14 - float(loudness(raw)["input_i"])
        args += ["-af", f"volume={gain}dB"]
    if name.endswith(".mp3"):
        args += ["-c:a", "libmp3lame", "-q:a", "2"]
    ff(*args, target)
    if index == 1:
        sizes = probe(target, "-select_streams", "a", "-show_entries", "packet=size").splitlines()
        assert len({s for s in sizes if s.isdecimal()}) > 3
    if index == 2:
        data = bytearray(target.read_bytes())
        xing = data.index(b"Xing")
        assert int.from_bytes(data[xing+4:xing+8], "big") & 1
        data[xing+8:xing+12] = (400).to_bytes(4, "big")
        target.write_bytes(data)
        declared = float(probe(target, "-show_entries", "format=duration"))
        decoded = len(ff("-i", target, "-map", "0:a:0", "-ac", "1", "-f", "s16le", "-")) / (2 * rate)
        print("header and decoded seconds", declared, decoded)
        assert declared < 12 and abs(decoded - 16) < .1
    if index == 7:
        assert target.stat().st_size > 9_000_000
        assert probe(target, "-select_streams", "v", "-show_entries", "stream_disposition=attached_pic").strip() == "1"
    measured = loudness(target)
    print(index, measured["input_i"], measured["input_tp"], flush=True)
    if index != 3:
        assert abs(float(measured["input_i"]) + 14) < 1 and float(measured["input_tp"]) < -1
