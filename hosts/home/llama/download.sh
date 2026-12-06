#!/bin/sh
# Downloads the language model into the llama-models volume, once. Run by llama-model.container (a pinned curl image,
# busybox sh) with hosts/home/llama.env in its environment:
#   LLAMA_ARG_MODEL       the path llama-server loads (<volume>/<file>); the file name on Hugging Face is its last part
#   LLAMA_MODEL_REPO      the Hugging Face repository
#   LLAMA_MODEL_REVISION  the pinned commit of that repository
#   LLAMA_MODEL_SIZE      the file's size in bytes
#   LLAMA_MODEL_SHA256    the file's sha256
# It writes <file>.part (a stopped download continues), checks the size and the sha256, and only then renames it to
# <file> and writes <file>.sha256. A file whose stamp holds the pinned sum and whose size matches is left as it is.
# RUNBOOK.md, "Local language model (llama.cpp)".
set -eu
hub=https://huggingface.co
model="$LLAMA_ARG_MODEL"
file="${model##*/}"
part="$model.part"
stamp="$model.sha256"
url="$hub/$LLAMA_MODEL_REPO/resolve/$LLAMA_MODEL_REVISION/$file"

log() { echo "llama-model: $*"; }
size_of() { stat -c %s "$1" 2>/dev/null || echo 0; }

if [ "$(size_of "$model")" = "$LLAMA_MODEL_SIZE" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$LLAMA_MODEL_SHA256" ]; then
  log "$file is there and verified"
  exit 0
fi

# Not verified: check the file again from the start of this script (a file put here by hand, a change of the pin).
rm -f "$stamp"
if [ -e "$model" ]; then mv -f "$model" "$part"; fi
have="$(size_of "$part")"
if [ "$have" -gt "$LLAMA_MODEL_SIZE" ]; then
  rm -f "$part"
  have=0
fi
if [ "$have" -lt "$LLAMA_MODEL_SIZE" ]; then
  log "downloading $file at revision $LLAMA_MODEL_REVISION ($have of $LLAMA_MODEL_SIZE bytes here)"
  curl -fsSL --retry 10 --retry-all-errors --retry-delay 15 --connect-timeout 30 -C - -o "$part" "$url"
fi
have="$(size_of "$part")"
if [ "$have" != "$LLAMA_MODEL_SIZE" ]; then
  log "FAILED: $file has $have bytes, not $LLAMA_MODEL_SIZE; removed"
  rm -f "$part"
  exit 1
fi
log "checking the sha256 of $file"
sum="$(sha256sum "$part" | cut -d ' ' -f 1)"
if [ "$sum" != "$LLAMA_MODEL_SHA256" ]; then
  log "FAILED: the sha256 of $file is $sum, not $LLAMA_MODEL_SHA256; removed"
  rm -f "$part"
  exit 1
fi
mv -f "$part" "$model"
printf '%s\n' "$LLAMA_MODEL_SHA256" >"$stamp.part"
mv -f "$stamp.part" "$stamp"
log "$file is downloaded and verified"
