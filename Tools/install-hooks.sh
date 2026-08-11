#!/bin/bash
# Installs the git hooks. Run once after cloning.
#
# The architecture and secret checks live here rather than in the Xcode build: they scan the
# whole repo (which user-script sandboxing forbids) and they'd add seconds to every
# incremental build. A commit is the right granularity — it's the moment a violation would
# become permanent.

set -euo pipefail
cd "$(dirname "$0")/.."

if [ ! -d .git ]; then
  echo "✗ not a git repository — run 'git init' first"
  exit 1
fi

mkdir -p .git/hooks

cat > .git/hooks/pre-commit <<'HOOK'
#!/bin/bash
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"

fail=0
./Tools/check-secrets.sh || fail=1
./Tools/check-deps.swift || fail=1

if [ "$fail" -ne 0 ]; then
  echo ""
  echo "Commit blocked. Fix the above, or --no-verify if you know exactly why."
  exit 1
fi
HOOK

chmod +x .git/hooks/pre-commit
echo "✓ installed .git/hooks/pre-commit (architecture + secret checks)"
