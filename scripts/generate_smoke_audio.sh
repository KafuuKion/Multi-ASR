#!/usr/bin/env bash
set -euo pipefail

output_path="${1:-.tmp/smoke-english.aiff}"
spoken_text="Multi A S R can transcribe this short English test."
voice="$(say -v '?' | awk -F '  +' '$2=="en_US"{print $1; exit}')"

if [[ -z "$voice" ]]; then
  echo "No en_US macOS voice is available." >&2
  exit 1
fi

mkdir -p "$(dirname "$output_path")"
say -v "$voice" "$spoken_text" -o "$output_path"
printf 'Generated %s with voice %s\n' "$output_path" "$voice"
