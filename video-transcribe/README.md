# video-transcribe.sh

**Author:** netgeek1 & Claude (Anthropic)
**Version:** 1.0.1
**License:** MIT

Turns a video or audio file into a text transcript plus SRT and VTT subtitles on Ubuntu.
Audio is extracted with **ffmpeg** and transcribed locally on the CPU with
**faster-whisper**, so nothing is uploaded anywhere. The only network traffic is for packages
and the speech model.

The script installs only the prerequisites that are missing. When it finishes, it removes
**exactly** those packages, plus its Python environment and the downloaded model. Anything that
was already on the system before the run is left alone.

## Requirements

- Ubuntu 22.04 or newer (Debian-like systems work with a warning)
- `sudo` rights (only needed if something has to be installed or removed)
- Internet access to the Ubuntu mirrors, PyPI and `huggingface.co`
- Free space: roughly 3× the model size, plus about 2 MB per minute of audio for the
  temporary WAV file

## Usage

```bash
chmod +x video-transcribe.sh
./video-transcribe.sh                       # fully interactive
./video-transcribe.sh -f ~/Videos/talk.mp4  # skip the file prompt
./video-transcribe.sh -f talk.mp4 -m large-v3-turbo -l en -y   # no prompts
```

| Option | Meaning |
|---|---|
| `-f, --file PATH` | File to transcribe (prompted for if omitted; Tab completion and drag-and-drop work) |
| `-m, --model NAME` | `tiny`, `base`, `small` (default), `medium`, `large-v3-turbo`, `large-v3` |
| `-l, --language CODE` | `en`, `es`, `de` … or `auto` (default) |
| `-y, --yes` | No confirmations; the transcript is printed instead of opened in a pager |
| `-k, --keep-tools` | Keep the packages, Python environment and model for faster re-runs |
| `--cleanup` | Remove whatever `--keep-tools` or an interrupted run left behind |
| `-V`, `-h` | Version / help |

## What it does, step by step

1. **Checks prerequisites by what they do**, not just by package name: `ffmpeg`/`ffprobe`,
   `python3` ≥ 3.9, `python3-venv`, and CA certificates. An ffmpeg you built yourself or got
   from a PPA counts as present.
2. **Installs only what's missing** with `apt-get --no-install-recommends`. It snapshots the
   package list before installing and compares it afterwards, so every pulled-in dependency
   is recorded in `~/.cache/video-transcribe/installed-packages.txt`.
3. **Asks for the file** and checks that it exists and has an audio track. Then it asks for the
   model and language.
4. **Converts:** extracts 16 kHz mono audio, then transcribes it inside an isolated Python
   venv. System Python packages are never touched. A progress line shows the percentage
   done, time elapsed and time remaining.
5. **Shows the transcript before removing anything.** It prints the file locations and word
   count, offers to open the transcript in `less`, and waits for Enter.
6. **Cleans up**, including after an error or Ctrl-C: it deletes the temporary audio, the venv
   and the model, then purges only the packages recorded in step 2.

## Output

The files are written next to the input file, or to the current directory if that folder
isn't writable:

- `name.txt`: plain transcript, one segment per line
- `name.srt`: subtitles with timestamps
- `name.vtt`: WebVTT subtitles

If transcripts with the same name already exist, the script asks before overwriting.
Otherwise it adds a timestamp to the new file names.

## Choosing a model

| Model | Download | Notes |
|---|---|---|
| tiny / base | 75–145 MB | Quick drafts |
| **small** | ~480 MB | Good default |
| medium | ~1.5 GB | Better with accents and jargon; slow on CPU |
| large-v3-turbo | ~1.6 GB | Close to best accuracy, much faster than large-v3 |
| large-v3 | ~3 GB | Best accuracy, slowest |

On a typical 4–8 core CPU, expect `small` to take somewhere around a quarter to half of
the audio's running time.

## Recovery

If a run is killed hard (for example with `kill -9`, or by a power loss), the record of
installed packages survives. To finish the cleanup later, run:

```bash
./video-transcribe.sh --cleanup
```

If apt itself was interrupted, run `sudo dpkg --configure -a` first.

## Limitations

- CPU only. GPU support with CUDA/cuDNN is not included yet.
- There are no speaker labels (diarization).
