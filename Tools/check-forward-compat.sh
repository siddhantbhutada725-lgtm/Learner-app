#!/bin/bash
# NFR-PLT-05…11: the app targets macOS 26 and must survive macOS 27, 28, 29 without a
# rebuild (ADR-002).
#
# These are the mechanical half of that promise. The other half is the annual beta pass,
# which no script can replace.

set -uo pipefail
cd "$(dirname "$0")/.."

SOURCES=(App Packages/PraxisKit/Sources)
failures=0

report() {
  echo "✗ $1"
  echo "$2" | sed 's/^/    /'
  echo "  → $3"
  echo ""
  failures=$((failures + 1))
}

scan() { grep -rInE --include='*.swift' "$1" "${SOURCES[@]}" 2>/dev/null; }

# NFR-PLT-05 — private and dynamically-resolved API is the single largest cause of apps
# breaking on a new macOS.
if m=$(scan 'NSClassFromString|performSelector|valueForKey\(|setValue\(.*forKey: "_'); then
  report "dynamic or private API" "$m" \
    "Use public, statically-typed API. If none exists, the feature waits."
fi

if m=$(scan '"_[A-Za-z]+"\s*\)' | grep -viE 'test|mock|fixture'); then
  report "possible private symbol name" "$m" \
    "Leading-underscore identifiers passed as strings are almost always private API."
fi

# NFR-PLT-06 — version-number branching breaks on the *next* release by construction.
if m=$(scan 'operatingSystemVersion|ProcessInfo.*isOperatingSystemAtLeast'); then
  report "OS version branching" "$m" \
    "Use #available. Feature-detect, don't version-detect."
fi

# NFR-PLT-11 — appearance is retuned across releases; semantic colours follow, hex does not.
#
# Scoped to styling code. Excluded:
#   DesignSystem/Tokens.swift — the one place allowed to define colour
#   Migrations/               — seed *data*. A domain's accent is arbitrary, user-editable
#                               content that never claims to match a system colour, which is
#                               the thing this rule actually protects against.
if m=$(scan 'Color\(red:|NSColor\(red:|#[0-9A-Fa-f]{6}"' \
        | grep -v 'DesignSystem/Tokens.swift' \
        | grep -v '/Migrations/'); then
  report "hardcoded colour" "$m" \
    "Use semantic system colours, or a token in DesignSystem."
fi

# NFR-PLT-07 — Apple retunes these every release.
if m=$(scan '(toolbarHeight|titleBarHeight|sidebarWidth)\s*=\s*[0-9]'); then
  report "hardcoded system metric" "$m" \
    "Let layout compute from system spacing rather than pinning a measured value."
fi

# NFR-PLT-08 — new cases are added to system enums routinely.
if m=$(grep -rInE --include='*.swift' -A40 'switch .*(NSApplication|NSWindow|MLComputeUnits|NWPath|URLSessionTask|ProcessInfo)' "${SOURCES[@]}" 2>/dev/null \
        | grep -B0 'default:' | grep -v '@unknown default'); then
  # Advisory: the pattern match is loose, and a plain `default:` is often correct.
  echo "· switch over a system enum without @unknown default (verify by hand):"
  echo "$m" | head -5 | sed 's/^/    /'
  echo ""
fi

# NFR-PLT-09 — deprecated → removed is the standard arc.
if [ -d Packages/PraxisKit/.build ]; then
  if m=$(swift build --package-path Packages/PraxisKit 2>&1 | grep -i "is deprecated" | head -10); then
    report "deprecated API" "$m" \
      "Deprecation is a defect, fixed in the milestone that introduced it."
  fi
fi

if [ "$failures" -eq 0 ]; then
  echo "✓ forward-compatibility rules hold"
  echo "  (the annual macOS beta pass — NFR-PLT-10 — is the other half; no script replaces it)"
  exit 0
fi
echo "✗ $failures forward-compatibility issue(s)"
exit 1
