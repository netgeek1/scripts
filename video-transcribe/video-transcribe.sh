#!/usr/bin/env bash
# =============================================================================
#  video-transcribe.sh
#
#  Transcribe a video (or audio) file to TXT, SRT and VTT on Ubuntu using
#  ffmpeg + faster-whisper (CPU).
#
#  Workflow:
#    1. Check prerequisites (ffmpeg, python3 >= 3.9, python3-venv, CA certs)
#    2. Install only what is missing, recording exactly which apt packages
#       (including pulled-in dependencies) were added
#    3. Ask for the file to transcribe (and the model / language)
#    4. Extract audio and transcribe it next to the source file
#    5. Remove the Python environment, the downloaded model and ONLY the apt
#       packages this script installed. Anything already on the system stays.
#
#  Author  : netgeek1 & Claude (Anthropic)
#  Version : 1.0.1
#  License : MIT (see LICENSE)
# =============================================================================
set -Eeuo pipefail

readonly SCRIPT_NAME="video-transcribe"
readonly SCRIPT_VERSION="1.0.1"
readonly STATE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/${SCRIPT_NAME}"
readonly STATE_FILE="${STATE_DIR}/installed-packages.txt"
readonly SNAPSHOT_FILE="${STATE_DIR}/pre-install-snapshot.txt"
readonly KEPT_TOOLS_DIR="${STATE_DIR}/tools"
readonly FW_SPEC="faster-whisper>=1.1,<2"
readonly MODELS=(tiny base small medium large-v3-turbo large-v3)
readonly DEFAULT_MODEL="small"

INPUT_FILE=""
MODEL=""
LANGUAGE=""
KEEP_TOOLS=0
ASSUME_YES=0
SUDO=""
SUDO_KEEPALIVE_PID=""
WORK_DIR=""
TOOLS_DIR=""
CLEANUP_DONE=0

# ----------------------------------------------------------------------------
# Output helpers
# ----------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RED=$'\e[31m'; C_GRN=$'\e[32m'; C_YEL=$'\e[33m'; C_BLU=$'\e[36m'; C_BLD=$'\e[1m'; C_OFF=$'\e[0m'
else
    C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_OFF=""
fi
info()  { printf '%s[INFO]%s  %s\n' "$C_BLU" "$C_OFF" "$*"; }
ok()    { printf '%s[ OK ]%s  %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn()  { printf '%s[WARN]%s  %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
err()   { printf '%s[FAIL]%s  %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
die()   { err "$*"; exit 1; }
hdr()   { printf '\n%s== %s ==%s\n' "$C_BLD" "$*" "$C_OFF"; }

usage() {
    cat <<EOF
${SCRIPT_NAME} ${SCRIPT_VERSION} - transcribe a video/audio file to TXT, SRT and VTT
Author: netgeek1 & Claude (Anthropic)

Usage: $(basename "$0") [options]

Options:
  -f, --file PATH       File to transcribe (prompted for if omitted)
  -m, --model NAME      Whisper model: ${MODELS[*]}
                        (prompted for if omitted; default ${DEFAULT_MODEL})
  -l, --language CODE   Spoken language, e.g. en, es, de, or "auto" (default auto)
  -y, --yes             Don't ask before installing/removing packages or overwriting
  -k, --keep-tools      Keep packages, Python env and model for faster re-runs
                        (remove later with --cleanup)
      --cleanup         Remove everything a previous --keep-tools or interrupted
                        run left behind, then exit
  -V, --version         Show version
  -h, --help            Show this help

Output files are written next to the input file: <name>.txt, <name>.srt, <name>.vtt
EOF
}

confirm() {   # confirm "question" -> 0 for yes
    (( ASSUME_YES )) && return 0
    local reply
    read -r -p "$1 [y/N] " reply || return 1
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

hms() { local t=${1%.*}; printf '%02d:%02d:%02d' $((t/3600)) $((t%3600/60)) $((t%60)); }

# ----------------------------------------------------------------------------
# Argument parsing
# ----------------------------------------------------------------------------
parse_args() {
    local cleanup_only=0
    while (( $# )); do
        case "$1" in
            -f|--file)      [[ $# -ge 2 ]] || die "$1 needs a value"; INPUT_FILE="$2"; shift 2 ;;
            -m|--model)     [[ $# -ge 2 ]] || die "$1 needs a value"; MODEL="$2"; shift 2 ;;
            -l|--language)  [[ $# -ge 2 ]] || die "$1 needs a value"; LANGUAGE="$2"; shift 2 ;;
            -y|--yes)       ASSUME_YES=1; shift ;;
            -k|--keep-tools) KEEP_TOOLS=1; shift ;;
            --cleanup)      cleanup_only=1; shift ;;
            -V|--version)   echo "${SCRIPT_NAME} ${SCRIPT_VERSION}"; exit 0 ;;
            -h|--help)      usage; exit 0 ;;
            *)              usage; die "Unknown option: $1" ;;
        esac
    done
    if [[ -n "$MODEL" ]] && ! printf '%s\n' "${MODELS[@]}" | grep -qx -- "$MODEL"; then
        die "Unknown model '$MODEL'. Choose one of: ${MODELS[*]}"
    fi
    if (( cleanup_only )); then
        setup_sudo
        hdr "Cleanup"
        rm -rf -- "$KEPT_TOOLS_DIR" && ok "Removed kept Python environment and models (if any)"
        remove_prereqs
        CLEANUP_DONE=1
        exit 0
    fi
}

# ----------------------------------------------------------------------------
# Privilege handling
# ----------------------------------------------------------------------------
setup_sudo() {
    [[ -n "$SUDO" || $EUID -eq 0 ]] && return 0
    command -v sudo >/dev/null 2>&1 || die "sudo is required (or run as root)"
    SUDO="sudo"
    info "Administrator rights are needed for apt; you may be asked for your password."
    sudo -v || die "Could not obtain sudo rights"
    # Keep the sudo timestamp fresh during long transcriptions so cleanup
    # at the end doesn't stall waiting for a password.
    ( while kill -0 "$$" 2>/dev/null; do sudo -n true 2>/dev/null; sleep 50; done ) &
    SUDO_KEEPALIVE_PID=$!
}

# ----------------------------------------------------------------------------
# Prerequisite checks
#   Each prerequisite is checked by function, not just by package name, so a
#   working ffmpeg from a static build or PPA is respected and left alone.
# ----------------------------------------------------------------------------
have_ffmpeg()   { command -v ffmpeg >/dev/null 2>&1 && command -v ffprobe >/dev/null 2>&1; }
have_python()   { command -v python3 >/dev/null 2>&1; }
python_ok_ver() { python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; }
have_venv()     { python3 -c 'import venv, ensurepip' >/dev/null 2>&1; }
have_cacerts()  { [[ -s /etc/ssl/certs/ca-certificates.crt ]]; }

installed_pkg_list() {
    dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 2>/dev/null | awk '$1 ~ /^.i/ {print $2}' | sort -u
}

check_os() {
    [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release"
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" != "ubuntu" && " ${ID_LIKE:-} " != *" ubuntu "* && " ${ID_LIKE:-} " != *" debian "* ]]; then
        die "This script is for Ubuntu (detected: ${PRETTY_NAME:-unknown})"
    fi
    [[ "${ID:-}" == "ubuntu" ]] || warn "Not Ubuntu (${PRETTY_NAME}); continuing as Debian-like."
    command -v apt-get >/dev/null 2>&1 || die "apt-get not found"
    ok "OS: ${PRETTY_NAME:-unknown}"
}

check_and_install_prereqs() {
    hdr "Checking prerequisites"
    local missing=()

    if have_ffmpeg;  then ok "ffmpeg/ffprobe: $(ffmpeg -version | head -1 | awk '{print $3}')"; else warn "ffmpeg: missing"; missing+=(ffmpeg); fi
    if have_python;  then ok "python3: $(python3 --version 2>&1 | awk '{print $2}')"; else warn "python3: missing"; missing+=(python3); fi
    if have_python && ! have_venv; then warn "python3-venv: missing"; missing+=(python3-venv)
    elif have_python; then ok "python3-venv: present"; else missing+=(python3-venv); fi
    if have_cacerts; then ok "ca-certificates: present"; else warn "ca-certificates: missing"; missing+=(ca-certificates); fi

    if (( ${#missing[@]} == 0 )); then
        ok "All prerequisites already present; nothing will be installed or removed."
    else
        info "To install: ${missing[*]} (plus any dependencies they need)"
        confirm "Install missing prerequisites now?" || die "Cannot continue without prerequisites."
        setup_sudo
        mkdir -p "$STATE_DIR"
        # Snapshot BEFORE installing so an interrupted install can still be
        # rolled back precisely (see remove_prereqs).
        installed_pkg_list > "$SNAPSHOT_FILE"
        info "Updating package lists..."
        $SUDO apt-get -o DPkg::Lock::Timeout=120 update -qq
        info "Installing: ${missing[*]}"
        $SUDO env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 \
            install -y -qq --no-install-recommends "${missing[@]}"
        record_new_packages
        ok "Installed $(wc -l < "$STATE_FILE" | tr -d ' ') package(s) (tracked in ${STATE_FILE})"
    fi

    python_ok_ver || die "Python 3.9+ is required (found $(python3 --version 2>&1)). Ubuntu 22.04 or newer is supported."
}

record_new_packages() {
    [[ -f "$SNAPSHOT_FILE" ]] || return 0
    local tmp
    tmp=$(mktemp)
    { [[ -f "$STATE_FILE" ]] && cat "$STATE_FILE"; comm -13 "$SNAPSHOT_FILE" <(installed_pkg_list); } \
        | sed '/^$/d' | sort -u > "$tmp"
    mv -f -- "$tmp" "$STATE_FILE"
    rm -f -- "$SNAPSHOT_FILE"
}

remove_prereqs() {
    # Finish recording if a run was interrupted mid-install.
    [[ -f "$SNAPSHOT_FILE" ]] && record_new_packages
    if [[ ! -s "$STATE_FILE" ]]; then
        rm -f -- "$STATE_FILE"
        info "No packages were installed by this script; nothing to remove."
        return 0
    fi
    local pkgs=() p
    while IFS= read -r p; do
        [[ -n "$p" ]] && dpkg-query -W -f='${db:Status-Abbrev}' "$p" 2>/dev/null | grep -q '^.i' && pkgs+=("$p")
    done < "$STATE_FILE"
    if (( ${#pkgs[@]} == 0 )); then
        rm -f -- "$STATE_FILE"
        ok "Previously installed packages are already gone."
        return 0
    fi
    info "Removing ${#pkgs[@]} package(s) this script installed: ${pkgs[*]}"
    setup_sudo
    if $SUDO env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=120 \
            purge -y -qq "${pkgs[@]}" >/dev/null; then
        rm -f -- "$STATE_FILE"
        ok "Removed. Packages that were on the system before were left untouched."
    else
        err "Package removal failed. The list is kept in ${STATE_FILE}."
        err "Fix the apt problem (e.g. 'sudo dpkg --configure -a') then run: $(basename "$0") --cleanup"
        return 1
    fi
}

# ----------------------------------------------------------------------------
# Input selection
# ----------------------------------------------------------------------------
ask_for_file() {
    hdr "Select file"
    local f="$INPUT_FILE"
    while true; do
        if [[ -z "$f" ]]; then
            read -e -r -p "Path to the video/audio file (Tab completes): " f || die "No file given"
        fi
        # Tidy drag-and-drop input: surrounding quotes, trailing space, leading ~
        f="${f%"${f##*[![:space:]]}"}"
        f="${f#\'}"; f="${f%\'}"; f="${f#\"}"; f="${f%\"}"
        # shellcheck disable=SC2088  # matching a literal "~/" typed by the user
        [[ "$f" == "~/"* ]] && f="${HOME}/${f#\~/}"
        if [[ ! -f "$f" ]];   then err "Not found: $f"; f=""; [[ -n "$INPUT_FILE" ]] && exit 1; continue; fi
        if [[ ! -r "$f" ]];   then err "Not readable: $f"; f=""; [[ -n "$INPUT_FILE" ]] && exit 1; continue; fi
        if [[ -z "$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 -- "$f" 2>/dev/null)" ]]; then
            err "No audio track found in: $f"; f=""; [[ -n "$INPUT_FILE" ]] && exit 1; continue
        fi
        break
    done
    INPUT_FILE="$(readlink -f -- "$f")"
    local dur size
    dur="$(ffprobe -v error -show_entries format=duration -of csv=p=0 -- "$INPUT_FILE" 2>/dev/null || echo 0)"
    size="$(du -h -- "$INPUT_FILE" | cut -f1)"
    ok "File: ${INPUT_FILE} (${size}, $(hms "${dur:-0}"))"
}

ask_for_model() {
    if [[ -z "$MODEL" ]]; then
        hdr "Choose a model"
        cat <<'EOF'
  1) tiny            fastest, least accurate              (~75 MB)
  2) base            fast, rough                          (~145 MB)
  3) small           good balance  [default]              (~480 MB)
  4) medium          better accuracy, slow on CPU         (~1.5 GB)
  5) large-v3-turbo  near-best accuracy, faster than large (~1.6 GB)
  6) large-v3        best accuracy, slowest               (~3 GB)
EOF
        local c
        read -r -p "Model [3]: " c || c=""
        case "${c:-3}" in
            1) MODEL=tiny ;; 2) MODEL=base ;; 3) MODEL=small ;;
            4) MODEL=medium ;; 5) MODEL=large-v3-turbo ;; 6) MODEL=large-v3 ;;
            *) warn "Invalid choice; using ${DEFAULT_MODEL}"; MODEL="$DEFAULT_MODEL" ;;
        esac
    fi
    if [[ -z "$LANGUAGE" ]]; then
        read -r -p "Spoken language code (en, es, de...) or Enter for auto-detect: " LANGUAGE || LANGUAGE=""
        LANGUAGE="${LANGUAGE:-auto}"
    fi
    [[ "$LANGUAGE" =~ ^(auto|[a-z]{2,3})$ ]] || die "Language must be 'auto' or a code like en, es, haw"
    ok "Model: ${MODEL}, language: ${LANGUAGE}"
}

resolve_outputs() {
    local dir stem
    dir="$(dirname -- "$INPUT_FILE")"
    stem="$(basename -- "$INPUT_FILE")"; stem="${stem%.*}"
    if [[ ! -w "$dir" ]]; then
        warn "Can't write to ${dir}; writing output to $(pwd) instead."
        dir="$(pwd)"
    fi
    OUT_BASE="${dir}/${stem}"
    if [[ -e "${OUT_BASE}.txt" || -e "${OUT_BASE}.srt" || -e "${OUT_BASE}.vtt" ]]; then
        if ! confirm "Transcript files for '${stem}' already exist. Overwrite?"; then
            OUT_BASE="${dir}/${stem}.$(date +%Y%m%d-%H%M%S)"
            info "Writing to ${OUT_BASE}.* instead."
        fi
    fi
}

# ----------------------------------------------------------------------------
# Python environment (isolated venv; never touches system Python packages)
# ----------------------------------------------------------------------------
setup_python_env() {
    hdr "Preparing transcription engine"
    if (( KEEP_TOOLS )); then TOOLS_DIR="$KEPT_TOOLS_DIR"; else TOOLS_DIR="${WORK_DIR}/tools"; fi
    mkdir -p "$TOOLS_DIR/models"
    if [[ -x "$TOOLS_DIR/venv/bin/python" ]] && "$TOOLS_DIR/venv/bin/python" -c 'import faster_whisper' 2>/dev/null; then
        ok "Reusing kept Python environment"
        return 0
    fi
    info "Creating isolated Python environment..."
    python3 -m venv "$TOOLS_DIR/venv"
    info "Installing faster-whisper (about 150 MB download)..."
    "$TOOLS_DIR/venv/bin/python" -m pip install -q --disable-pip-version-check --upgrade pip
    "$TOOLS_DIR/venv/bin/python" -m pip install -q --disable-pip-version-check "$FW_SPEC"
    ok "faster-whisper $("$TOOLS_DIR/venv/bin/python" -c 'import faster_whisper; print(faster_whisper.__version__)')"
}

write_python_helper() {
    cat > "${WORK_DIR}/transcribe.py" <<'PYEOF'
# Transcription helper for video-transcribe.sh
# Author: netgeek1 & Claude (Anthropic)
import json
import sys
import time
import wave

import numpy as np
from faster_whisper import WhisperModel


def load_wav(path):
    """Read the 16 kHz mono s16le WAV made by ffmpeg into float32 samples.

    Passing samples (not a path) means faster-whisper never calls PyAV to
    decode audio, avoiding PyAV API changes (e.g. av 19 removed the
    'metadata_errors' argument that faster-whisper 1.2.x still passes).
    """
    with wave.open(path, "rb") as w:
        if w.getframerate() != 16000 or w.getnchannels() != 1 or w.getsampwidth() != 2:
            raise ValueError("expected 16 kHz mono 16-bit WAV")
        raw = w.readframes(w.getnframes())
    return np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768.0


def stamp(seconds, sep):
    ms = int(round(seconds * 1000))
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d}{sep}{ms:03d}"


def hms(seconds):
    t = int(max(seconds, 0))
    return f"{t // 3600:02d}:{t % 3600 // 60:02d}:{t % 60:02d}"


def main():
    audio, out_base, model_name, language, models_dir, threads = sys.argv[1:7]
    lang = None if language == "auto" else language

    print(f"Loading model '{model_name}' (downloaded on first use)...", flush=True)
    try:
        model = WhisperModel(model_name, device="cpu", compute_type="int8",
                             cpu_threads=int(threads), download_root=models_dir)
    except Exception as exc:  # network/proxy/disk problems while fetching the model
        sys.stderr.write(f"ERROR: could not load model '{model_name}': {type(exc).__name__}: {exc}\n"
                         "The model downloads from huggingface.co; check internet/proxy access and disk space.\n")
        sys.exit(2)

    samples = load_wav(audio)
    segments, info = model.transcribe(samples, language=lang, beam_size=5,
                                      vad_filter=True, condition_on_previous_text=False)
    total = info.duration or 1.0
    print(f"Language: {info.language} (confidence {info.language_probability:.2f}), "
          f"length {hms(total)}", flush=True)

    started = time.time()
    rows = []
    for seg in segments:
        text = seg.text.strip()
        if text:
            rows.append((seg.start, seg.end, text))
        pos = min(seg.end, total)
        done = pos / total
        elapsed = time.time() - started
        eta = elapsed / done - elapsed if done > 0 else 0
        sys.stderr.write(f"\r  {done * 100:5.1f}%  {hms(pos)} / {hms(total)}  "
                         f"elapsed {hms(elapsed)}  eta {hms(eta)}   ")
        sys.stderr.flush()
    sys.stderr.write("\n")

    with open(out_base + ".txt", "w", encoding="utf-8") as f:
        for _, _, text in rows:
            f.write(text + "\n")
    with open(out_base + ".srt", "w", encoding="utf-8") as f:
        for i, (a, b, text) in enumerate(rows, 1):
            f.write(f"{i}\n{stamp(a, ',')} --> {stamp(b, ',')}\n{text}\n\n")
    with open(out_base + ".vtt", "w", encoding="utf-8") as f:
        f.write("WEBVTT\n\n")
        for a, b, text in rows:
            f.write(f"{stamp(a, '.')} --> {stamp(b, '.')}\n{text}\n\n")

    print(json.dumps({"segments": len(rows), "seconds": round(time.time() - started, 1)}))


if __name__ == "__main__":
    main()
PYEOF
}

# ----------------------------------------------------------------------------
# Conversion
# ----------------------------------------------------------------------------
convert_file() {
    hdr "Extracting audio"
    local wav="${WORK_DIR}/audio.wav"
    ffmpeg -nostdin -hide_banner -loglevel error -stats -y -i "$INPUT_FILE" \
        -vn -sn -dn -ac 1 -ar 16000 -c:a pcm_s16le "$wav"
    ok "Audio extracted ($(du -h -- "$wav" | cut -f1))"

    hdr "Transcribing (this runs on the CPU; long files take a while)"
    write_python_helper
    local threads result
    threads="$(nproc 2>/dev/null || echo 4)"
    result="$(HF_HUB_DISABLE_TELEMETRY=1 HF_HUB_VERBOSITY=error "$TOOLS_DIR/venv/bin/python" "${WORK_DIR}/transcribe.py" \
        "$wav" "$OUT_BASE" "$MODEL" "$LANGUAGE" "$TOOLS_DIR/models" "$threads" | tee /dev/stderr | tail -1)"
    ok "Transcription finished: ${result}"
}

# ----------------------------------------------------------------------------
# Cleanup (runs on success, failure and Ctrl-C)
# ----------------------------------------------------------------------------
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if (( ! CLEANUP_DONE )); then
        CLEANUP_DONE=1
        hdr "Cleaning up"
        if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
            rm -rf -- "$WORK_DIR"
            if (( KEEP_TOOLS )); then ok "Removed temporary audio"; else ok "Removed temporary audio, Python environment and model"; fi
        fi
        if (( KEEP_TOOLS )); then
            [[ -f "$SNAPSHOT_FILE" ]] && record_new_packages
            info "--keep-tools: packages, Python env and models kept. Remove later with: $(basename "$0") --cleanup"
        else
            remove_prereqs || rc=1
        fi
    fi
    [[ -n "$SUDO_KEEPALIVE_PID" ]] && kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    exit "$rc"
}

on_interrupt() { echo; warn "Interrupted."; exit 130; }

# ----------------------------------------------------------------------------
main() {
    printf '%s%s %s%s  -  netgeek1 & Claude (Anthropic)\n' "$C_BLD" "$SCRIPT_NAME" "$SCRIPT_VERSION" "$C_OFF"
    trap cleanup EXIT
    trap on_interrupt INT TERM
    parse_args "$@"
    check_os
    check_and_install_prereqs
    ask_for_file
    ask_for_model
    resolve_outputs
    WORK_DIR="$(mktemp -d -t "${SCRIPT_NAME}.XXXXXX")"
    setup_python_env
    convert_file
    show_transcript
}

# ----------------------------------------------------------------------------
# Present the transcript BEFORE anything is removed
# ----------------------------------------------------------------------------
show_transcript() {
    hdr "Transcript"
    ok "Transcript: ${OUT_BASE}.txt ($(wc -w < "${OUT_BASE}.txt" | tr -d ' ') words)"
    ok "Subtitles:  ${OUT_BASE}.srt, ${OUT_BASE}.vtt"
    if [[ -t 0 && -t 1 ]] && (( ! ASSUME_YES )); then
        local c
        read -r -p "View the transcript now? [Y/n] " c || c="n"
        if [[ ! "$c" =~ ^[Nn] ]]; then
            if command -v less >/dev/null 2>&1; then
                less -R -P "Transcript - q to quit" -- "${OUT_BASE}.txt"
            else
                cat -- "${OUT_BASE}.txt"
            fi
        fi
        echo
        read -r -p "Press Enter to clean up and remove the prerequisites this script installed... " _ || true
    else
        printf '%s\n' "----- transcript -----"
        cat -- "${OUT_BASE}.txt"
        printf '%s\n' "----------------------"
    fi
}

main "$@"
