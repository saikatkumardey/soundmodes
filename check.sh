#!/bin/sh
# Level regression check: every mode, half strength and 3D Surround must play within 0.5 dB of Off,
# so switching modes never jumps in loudness. Offline render, no audio hardware needed.
set -e
cd "$(dirname "$0")"
# Voice Focus: music must dip under speech and be left alone otherwise. Speech comes from the built-in Mac voice.
TMP=$(mktemp -d)
say -o "$TMP/speech.wav" --data-format=LEF32@48000 "I can finally hear what they are saying in this film, even with the music playing behind them. We have to leave before sunrise. Nobody told you about the letter, did they?"
./SoundModes.app/Contents/MacOS/SoundModes --voice-test "$TMP/speech.wav" "$TMP"
OUT=$(./SoundModes.app/Contents/MacOS/SoundModes --measure)
echo "$OUT"
echo "$OUT" | awk '
  /^Boost/ { next }
  /nan/ { print "FAIL (no measurement): " $0; bad = 1; next }
  { line = $0; if (/trimmed/) sub(/.*trimmed /, "") }
  { for (i = 1; i < NF; i++) if ($(i + 1) == "dB" && $i ~ /^[+-]?[0-9.]+$/) {
      n++; if ($i > 0.5 || $i < -0.5) { print "FAIL (off by more than 0.5 dB): " line; bad = 1 }; break } }
  END { if (n < 10) { print "FAIL: only " n " levels measured"; bad = 1 }
        if (!bad) print "OK: " n " levels within 0.5 dB of Off"; exit bad }'
