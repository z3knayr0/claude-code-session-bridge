#!/usr/bin/env bash
# tests/test-script-permissions.sh — Every shell script ships executable.
#
# Nothing currently invokes these by path (every call site uses `bash "$script"`),
# so a missing +x bit is silent until someone runs one directly or relies on the
# shebang. Two files landed 100644 among 100755 siblings that way; this keeps the
# modes uniform, in the working tree and in git's index.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/test-helpers.sh"

PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "=== test-script-permissions.sh ==="
echo ""
echo "Every script is executable on disk"

for SH in "$PLUGIN_DIR"/scripts/*.sh "$PLUGIN_DIR"/tests/*.sh "$PLUGIN_DIR"/test.sh; do
  [ -f "$SH" ] || continue
  REL="${SH#"$PLUGIN_DIR"/}"
  if [ -x "$SH" ]; then
    echo "  PASS: $REL is executable"; PASS=$((PASS + 1))
  else
    echo "  FAIL: $REL is not executable (chmod +x it)"; FAIL=$((FAIL + 1))
  fi
done

# git tracks the bit separately from the filesystem, and it is the tracked mode
# that reaches anyone cloning the repo.
if git -C "$PLUGIN_DIR" rev-parse --git-dir > /dev/null 2>&1; then
  echo ""
  echo "git records mode 100755 for every script"
  NON_EXEC=$(git -C "$PLUGIN_DIR" ls-files -s -- 'scripts/*.sh' 'tests/*.sh' 'test.sh' \
    | grep -v '^100755 ' || true)
  if [ -z "$NON_EXEC" ]; then
    echo "  PASS: all tracked scripts are mode 100755"; PASS=$((PASS + 1))
  else
    echo "  FAIL: tracked scripts with a non-executable mode:"; FAIL=$((FAIL + 1))
    echo "$NON_EXEC" | sed 's/^/      /'
  fi
fi

print_results
