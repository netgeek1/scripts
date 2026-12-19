#!/usr/bin/env bash

# Default values
WORD_COUNT=6
DELIMITER="-"
MODE="NIST"

# Detect args intelligently
is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# Convert to uppercase safely
to_upper() { echo "$1" | tr '[:lower:]' '[:upper:]'; }

if [[ $# -ge 1 ]]; then
    if is_number "$1"; then
        WORD_COUNT="$1"
    else
        MODE=$(to_upper "$1")
    fi
fi

if [[ $# -ge 2 ]]; then
    if ! is_number "$2" && [[ "$2" != "NIST" && "$2" != "PCI" && "$2" != "DoD" && "$2" != "NCSC" ]]; then
        DELIMITER="$2"
    fi
fi

if [[ $# -ge 3 ]]; then
    MODE=$(to_upper "$3")
fi

# ===== Compliance Profiles =====
case "$MODE" in
  PCI)
    REQUIRE_CAP=1
    REQUIRE_NUM=1
    REQUIRE_SPEC=1
    ;;
  DOD)
    WORD_COUNT=$(( WORD_COUNT < 8 ? 8 : WORD_COUNT ))
    REQUIRE_CAP=1
    REQUIRE_NUM=1
    REQUIRE_SPEC=1
    MODE="DoD"
    ;;
  NCSC)
    WORD_COUNT=$(( WORD_COUNT < 4 ? 4 : WORD_COUNT ))
    REQUIRE_CAP=0
    REQUIRE_NUM=0
    REQUIRE_SPEC=0
    ;;
  NIST|*)
    MODE="NIST"
    REQUIRE_CAP=0
    REQUIRE_NUM=0
    REQUIRE_SPEC=0
    ;;
esac

# ===== Wordlist =====
WORDLIST_URL="https://www.eff.org/files/2016/07/18/eff_large_wordlist.txt"
WORDLIST="/tmp/eff_large_wordlist.txt"

SPECIAL_CHARS="!@#\$%*-_=+"
NUMBERS="0123456789"

# Download Wordlist if missing
if [ ! -f "$WORDLIST" ]; then
    echo "[+] Downloading EFF Diceware wordlist..."
    curl -s "$WORDLIST_URL" -o "$WORDLIST"
fi

# Generate Base Words
WORDS=($(awk '{print $2}' "$WORDLIST" | shuf -n "$WORD_COUNT"))

# Random capitalization
CAP_COUNT=0
for i in "${!WORDS[@]}"; do
    if (( RANDOM % 2 )); then
        WORDS[$i]=$(echo "${WORDS[$i]:0:1}" | tr '[:lower:]' '[:upper:]')${WORDS[$i]:1}
        CAP_COUNT=$((CAP_COUNT+1))
    fi
done

# Enforce capitalization if required
if (( REQUIRE_CAP && CAP_COUNT == 0 )); then
    INDEX=$(( RANDOM % WORD_COUNT ))
    WORDS[$INDEX]=$(echo "${WORDS[$INDEX]:0:1}" | tr '[:lower:]' '[:upper:]')${WORDS[$INDEX]:1}
fi

# Insert number inside random word
ADD_NUM=0
if (( REQUIRE_NUM )); then
    ADD_NUM=1
else
    ADD_NUM=$(( RANDOM % 2 ))
fi
if (( ADD_NUM )); then
    NUM_INDEX=$(( RANDOM % WORD_COUNT ))
    RAND_NUM=${NUMBERS:$(( RANDOM % ${#NUMBERS} )):1}
    WORDS[$NUM_INDEX]="${WORDS[$NUM_INDEX]}$RAND_NUM"
fi

# Insert special char inside random word (suffix)
ADD_SPEC=0
if (( REQUIRE_SPEC )); then
    ADD_SPEC=1
else
    ADD_SPEC=$(( RANDOM % 2 ))
fi
if (( ADD_SPEC )); then
    SPEC_INDEX=$(( RANDOM % WORD_COUNT ))
    RAND_SPEC=${SPECIAL_CHARS:$(( RANDOM % ${#SPECIAL_CHARS} )):1}
    WORDS[$SPEC_INDEX]="${WORDS[$SPEC_INDEX]}$RAND_SPEC"
fi

# Build Passphrase
PASSPHRASE="$(printf "%s" "${WORDS[0]}")"
for ((i=1;i<WORD_COUNT;i++)); do
    PASSPHRASE="$PASSPHRASE$DELIMITER${WORDS[$i]}"
done

# Entropy calculation
BITS_PER_WORD=12.92
BITS_CAP=1
BITS_NUM=3.32
BITS_SPEC=3.32

WORDS_ENTROPY=$(echo "$WORD_COUNT * $BITS_PER_WORD" | bc -l)
CAP_ENTROPY=$(echo "$WORD_COUNT * $BITS_CAP" | bc -l)

NUM_ENTROPY=0
SPEC_ENTROPY=0
[[ $ADD_NUM -eq 1 ]] && NUM_ENTROPY=$BITS_NUM
[[ $ADD_SPEC -eq 1 ]] && SPEC_ENTROPY=$BITS_SPEC

ENTROPY=$(echo "$WORDS_ENTROPY + $CAP_ENTROPY + $NUM_ENTROPY + $SPEC_ENTROPY" | bc -l)

# Output
echo
echo "==============================="
echo "   Secure Passphrase Generator"
echo "==============================="
echo "Mode: $MODE"
echo "Words: $WORD_COUNT"
echo "Separator: '$DELIMITER'"
echo "Passphrase: $PASSPHRASE"
printf "Estimated Entropy: %.2f bits\n\n" $ENTROPY
