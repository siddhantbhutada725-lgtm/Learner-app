#!/bin/bash
# Everything, before a milestone closes. Grows as milestones add capability.
#
#   Tools/preflight.sh          full run
#   Tools/preflight.sh --fast   the subset that runs constantly during development (<90 s)

set -uo pipefail
cd "$(dirname "$0")/.."

FAST=0
[ "${1:-}" = "--fast" ] && FAST=1

failures=0
step() {
  local name="$1"; shift
  printf "\n\033[1m▸ %s\033[0m\n" "$name"
  if "$@"; then
    printf "\033[32m✓ %s\033[0m\n" "$name"
  else
    printf "\033[31m✗ %s\033[0m\n" "$name"
    failures=$((failures + 1))
  fi
}

# ── Fast subset ──────────────────────────────────────────────────────────────────
step "Architecture rules"  ./Tools/check-deps.swift
step "No credentials"      ./Tools/check-secrets.sh
step "Build"               swift build --package-path Packages/PraxisKit
step "Unit + integration"  swift test --package-path Packages/PraxisKit

if [ "$FAST" -eq 1 ]; then
  printf "\n%s\n" "──────────────────────────────────────────"
  [ "$failures" -eq 0 ] && { printf "\033[32mfast preflight passed\033[0m\n"; exit 0; }
  printf "\033[31m%d step(s) failed\033[0m\n" "$failures"; exit 1
fi

# ── Full run ─────────────────────────────────────────────────────────────────────
step "App builds" xcodebuild -project Praxis.xcodeproj -scheme Praxis \
                             -configuration Debug build -quiet

# Milestones add these as they land. Listed now so what's missing is visible rather than
# silently absent — a checklist that hides its own gaps isn't a checklist.
#   M0  Tools/crash-harness.sh --iterations 200
#   M0  Tools/check-forward-compat.sh
#   M2  Tools/run-evals --all
#   M4  xcodebuild test -only-testing:UITests
#   M10 xcodebuild test -only-testing:PerformanceTests
printf "\n\033[33mNot yet implemented: crash harness (M0), forward-compat check (M0),\n"
printf "evals (M2), UI tests (M4), performance baselines (M10)\033[0m\n"

printf "\n%s\n" "──────────────────────────────────────────"
if [ "$failures" -eq 0 ]; then
  printf "\033[32mpreflight passed\033[0m\n"; exit 0
fi
printf "\033[31m%d step(s) failed\033[0m\n" "$failures"; exit 1
