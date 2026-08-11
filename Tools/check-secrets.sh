#!/bin/bash
# Fails the build if anything that looks like a credential is committed.
#
# Cheap, and it catches the realistic mistake: a key pasted into a fixture or a debug print
# while chasing a provider bug. Keys live in the Keychain and nowhere else
# (docs/14-security.md §2).

set -uo pipefail
cd "$(dirname "$0")/.."

PATTERNS=(
  'sk-[A-Za-z0-9_-]{16,}'          # OpenAI / DeepSeek style
  'AIza[A-Za-z0-9_-]{30,}'         # Google
  'sk-ant-[A-Za-z0-9_-]{16,}'      # Anthropic
  'gsk_[A-Za-z0-9]{20,}'           # Groq
  'Bearer [A-Za-z0-9_\-\.]{24,}'   # any bearer token
  'xox[baprs]-[A-Za-z0-9-]{10,}'   # Slack
  '-----BEGIN [A-Z ]*PRIVATE KEY'  # private keys
)

SEARCH_PATHS=(App Packages Tools Evals prompts docs)
EXCLUDES=(--exclude-dir=.build --exclude-dir=.git --exclude-dir=DerivedData
          --exclude-dir=checkouts --exclude=Package.resolved)

found=0
for pattern in "${PATTERNS[@]}"; do
  # Skip paths that don't exist yet — milestones add them over time.
  existing=()
  for p in "${SEARCH_PATHS[@]}"; do [ -e "$p" ] && existing+=("$p"); done
  [ ${#existing[@]} -eq 0 ] && continue

  if matches=$(grep -rInE "${EXCLUDES[@]}" "$pattern" "${existing[@]}" 2>/dev/null); then
    # check-secrets.sh necessarily contains the patterns themselves.
    matches=$(echo "$matches" | grep -v '^Tools/check-secrets.sh:') || true
    if [ -n "$matches" ]; then
      echo "✗ possible credential:"
      echo "$matches" | sed 's/^/    /'
      found=1
    fi
  fi
done

if [ "$found" -eq 0 ]; then
  echo "✓ no credentials in source"
  exit 0
fi

echo ""
echo "Move it to the Keychain and rotate the key — assume anything committed is burned."
exit 1
