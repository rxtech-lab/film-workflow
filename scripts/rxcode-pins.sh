#!/bin/bash
# Emit checkout refs only after validating both pins. macOS Bash 3.2 can
# continue past a failed standalone [[ ... ]] even with errexit enabled.
set -euo pipefail

if [[ ! "${RXCODE_SDK_REVISION:-}" =~ ^[a-f0-9]{40}$ ]]; then
  echo "::error::Set the RXCODE_SDK_REVISION repository variable to the full 40-character commit SHA of the released RxCode SDK." >&2
  exit 1
fi
motion=$(cat RxCodeExtension/motion-revision)
if [[ ! "$motion" =~ ^[a-f0-9]{40}$ ]]; then
  echo "::error::RxCodeExtension/motion-revision must contain a full commit SHA." >&2
  exit 1
fi
printf 'sdk=%s\nmotion=%s\n' "$RXCODE_SDK_REVISION" "$motion"
