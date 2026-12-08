# Changelog

All notable changes to `video-transcribe.sh` are documented here.
This project uses [Semantic Versioning](https://semver.org/).

Author: netgeek1 & Claude (Anthropic)

## [1.0.1] - 2026-12-04

### Fixed
- Transcription crashed with `TypeError: open() got an unexpected keyword argument 'metadata_errors'`. PyAV 19 removed that argument, but faster-whisper 1.2.x still passes it when it decodes a file path. The helper now reads the 16 kHz mono WAV made by ffmpeg with Python's `wave` module and passes the samples straight to faster-whisper, so PyAV is never used to decode audio.

### Changed
- Hides the harmless Hugging Face warning about unauthenticated requests (`HF_HUB_VERBOSITY=error`).

## [1.0.0] - 2026-12-04

### Added
- First release.
- Checks prerequisites by function: ffmpeg/ffprobe, Python 3.9 or newer, venv/ensurepip and CA certificates.
- Installs only the packages that are missing. A dpkg snapshot taken before the install is compared with the list afterwards, so every installed dependency is tracked.
- Prompts for the input file with Tab completion. Quotes added by drag-and-drop are removed, and the file is checked for an audio track.
- Model menu (tiny to large-v3, including large-v3-turbo) and a language setting (auto or a language code).
- Extracts 16 kHz mono audio with ffmpeg and transcribes it with faster-whisper (CPU, int8, VAD filter) in an isolated venv.
- Writes TXT, SRT and VTT output next to the source file, and asks before overwriting.
- Shows the transcript and waits for confirmation before any cleanup starts.
- Cleanup trap runs on success, error and Ctrl-C. It removes the temporary audio, the venv and the model, and purges only the packages this script installed.
- `--keep-tools` keeps everything for faster re-runs. `--cleanup` removes what was kept, or finishes cleanup after an interrupted run.
- Keeps the sudo timestamp fresh during long transcriptions, so cleanup at the end doesn't stop to ask for a password.
- Shows a clear error when the model can't be downloaded.
