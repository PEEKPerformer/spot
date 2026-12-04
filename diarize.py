#!/usr/bin/env python3
"""Label who is speaking in a Spot run.

Spot's own transcript (transcript.json) has every word with its time and slide, but Whisper
does not tell voices apart. This runs pyannote's speaker diarization over the run's audio,
on this Mac, and gives each word a speaker. It writes two files into the run folder:

  speakers.json   the speaker turns, and the words with a speaker each
  speakers.md     the conversation turn by turn, with the slide that was showing

The presenter is taken to be the voice that talks most during the talk itself. The other
voices are numbered by how much they say; putting names to them is left to the reader.

Run it with uv, which fetches the libraries the first time:

  uv run --python 3.12 --with 'pyannote.audio>=4.0.4' --with soundfile diarize.py "<run folder>" [...]

The model is pyannote's Community-1 pipeline (pyannote.audio 4), the current open one. It is
gated on Hugging Face: the account behind ~/.cache/huggingface/token must have accepted the
terms at https://huggingface.co/pyannote/speaker-diarization-community-1
"""

import json
import os
import subprocess
import sys
import tempfile
import time


MODEL = "pyannote/speaker-diarization-community-1"


def clock(t):
    t = int(t)
    return f"{t // 3600}:{t % 3600 // 60:02d}:{t % 60:02d}" if t >= 3600 else f"{t // 60}:{t % 60:02d}"


def diarize(wav, speakers=None):
    import soundfile
    import torch
    from pyannote.audio import Pipeline

    token = open(os.path.expanduser("~/.cache/huggingface/token")).read().strip()
    pipeline = Pipeline.from_pretrained(MODEL, token=token)
    if torch.backends.mps.is_available():
        pipeline.to(torch.device("mps"))
    data, rate = soundfile.read(wav, dtype="float32")
    wave = torch.from_numpy(data).unsqueeze(0)
    extra = {"num_speakers": speakers} if speakers else {}
    result = pipeline({"waveform": wave, "sample_rate": rate}, **extra)
    # The "exclusive" result has one speaker at a time, which is what lining up with words needs.
    turns = getattr(result, "exclusive_speaker_diarization", None) or getattr(result, "speaker_diarization", result)
    return [(turn.start, turn.end, who) for turn, _, who in turns.itertracks(yield_label=True)]


def speaker_at(turns, t0, t1):
    """The speaker whose turns cover most of [t0, t1]; the nearest turn when none does."""
    best, most = None, 0.0
    for a, b, who in turns:
        if b <= t0:
            continue
        if a >= t1:
            break
        over = min(b, t1) - max(a, t0)
        if over > most:
            best, most = who, over
    if best is None and turns:
        mid = (t0 + t1) / 2
        a, b, best = min(turns, key=lambda s: min(abs(s[0] - mid), abs(s[1] - mid)))
    return best


def run(folder, speakers=None):
    folder = os.path.abspath(folder)
    words = json.load(open(os.path.join(folder, "transcript.json")))["words"]
    info = json.load(open(os.path.join(folder, "run.json")))
    began = time.time()
    with tempfile.TemporaryDirectory() as tmp:
        wav = os.path.join(tmp, "audio.wav")
        subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                        os.path.join(folder, "audio.m4a"), wav], check=True)
        turns = sorted(diarize(wav, speakers))

    for w in words:
        w["voice"] = speaker_at(turns, w["t"], max(w["end"], w["t"] + 0.05))

    # Name the voices: the presenter talks most during the talk; the rest by words said.
    in_talk, total = {}, {}
    for w in words:
        total[w["voice"]] = total.get(w["voice"], 0) + 1
        if w["part"] == "talk":
            in_talk[w["voice"]] = in_talk.get(w["voice"], 0) + 1
    presenter = max(in_talk or total, key=(in_talk or total).get)
    others = sorted((v for v in total if v != presenter), key=lambda v: -total[v])
    names = {presenter: "Presenter"}
    names.update({v: f"Voice {i + 2}" for i, v in enumerate(others)})
    for w in words:
        w["speaker"] = names[w.pop("voice")]

    seconds = {}
    for a, b, who in turns:
        if who in names:
            seconds[names[who]] = seconds.get(names[who], 0) + b - a

    json.dump({"model": MODEL,
               "turns": [{"t": round(a, 2), "end": round(b, 2), "speaker": names[w]} for a, b, w in turns if w in names],
               "words": words},
              open(os.path.join(folder, "speakers.json"), "w"), indent=1)

    # Turn by turn: a new paragraph whenever the speaker, the slide or the part changes.
    parts = {"before": "Before the clock started", "talk": "The talk", "feedback": "After the talk"}
    out = [f"# Who said what: {info.get('talkName', 'run')}", "",
           f"- Folder: {os.path.basename(folder)}",
           f"- Speakers come from {MODEL}, words and times from Spot's Whisper transcript.",
           "- \"Presenter\" is the voice that talks most during the talk. The other voices are numbered by how much they say.",
           "- Speaker labels are a model's guess. Short interjections and people talking over each other are where it goes wrong, and one person can be split into two voices or two people merged into one.",
           "- Times are minutes:seconds into audio.m4a. The slide is the one that was on screen.", "",
           "## How much each voice spoke", "", "| Voice | Words | Speaking time |", "|---|---|---|"]
    counts = {}
    for w in words:
        counts[w["speaker"]] = counts.get(w["speaker"], 0) + 1
    for name in ["Presenter"] + [names[v] for v in others]:
        out.append(f"| {name} | {counts.get(name, 0):,} | {clock(seconds.get(name, 0))} |")

    part = None
    key, start, said = None, 0, []

    def flush():
        if said:
            out.append(f"**{key[0]}** ({clock(start)}, slide {key[1]}): {' '.join(said)}")
            out.append("")

    for w in words:
        if w["part"] != part:
            flush()
            key, said = None, []
            part = w["part"]
            out += ["", f"## {parts.get(part, part)}", ""]
        k = (w["speaker"], w["slide"])
        if k != key:
            flush()
            key, start, said = k, w["t"], []
        said.append(w["text"])
    flush()

    open(os.path.join(folder, "speakers.md"), "w").write("\n".join(out) + "\n")
    print(f"{os.path.basename(folder)}: {len(names)} voices, {len(turns)} turns, {time.time() - began:.0f} s")
    for name in ["Presenter"] + [names[v] for v in others]:
        print(f"  {name}: {counts.get(name, 0)} words, {clock(seconds.get(name, 0))}")


if __name__ == "__main__":
    args = sys.argv[1:]
    n = None
    if args and args[0].startswith("--speakers="):
        n = int(args.pop(0).split("=")[1])
    if not args:
        sys.exit(__doc__)
    for f in args:
        run(f, n)
