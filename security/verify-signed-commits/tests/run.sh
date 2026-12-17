#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, firestoned
# SPDX-License-Identifier: MIT
#
# Offline tests for verify.sh: a throwaway git repository, a fake push event
# payload and a stub `gh` that answers from a list of unsigned commits and
# records which commits it was asked about. No network, no token.
#
#   bash security/verify-signed-commits/tests/run.sh

set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/verify.sh"
readonly SCRIPT
readonly ZERO_SHA=0000000000000000000000000000000000000000
# A commit id that exists nowhere: the tip a force push replaced.
readonly GONE_SHA=1111111111111111111111111111111111111111
readonly PAYLOAD_COMMIT_CAP=2048

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# --- stub gh ----------------------------------------------------------------
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api repos/<owner>/<name>/commits/<sha> --jq ...
sha="${2##*/}"
echo "$sha" >>"$GH_LOG"
for u in ${UNSIGNED:-}; do
  if [[ "$u" == "$sha" ]]; then
    echo "false unsigned"
    exit 0
  fi
done
echo "true valid"
STUB
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"
export GH_LOG="$work/gh.log"

# --- repository: A - B - C on main, D on top of B (C force-pushed away) -----
repo="$work/repo"
git init --quiet -b main "$repo"
cd "$repo"
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
commit() { git commit --quiet --allow-empty -m "$1"; git rev-parse HEAD; }
A=$(commit A)
B=$(commit B)
C=$(commit C)
git checkout --quiet -b rewritten "$B"
D=$(commit D)
git checkout --quiet main

pass=0
fail=0

payload() {
  # payload <file> <sha>...
  local file="$1"; shift
  local ids=""
  for id in "$@"; do ids="${ids:+$ids,}{\"id\":\"$id\"}"; done
  echo "{\"commits\":[${ids}]}" >"$file"
}

# run_case <name> <expect: ok|fail> <expected gh calls, space separated> -- env...
run_case() {
  local name="$1" expect="$2" want="$3"; shift 4
  : >"$GH_LOG"
  local status=0
  env -u GITHUB_EVENT_PATH REPOSITORY=firestoned/test-repo GH_TOKEN=x "$@" \
    bash "$SCRIPT" >"$work/out" 2>&1 || status=$?

  local got
  got=$(sort "$GH_LOG" | tr '\n' ' ' | sed 's/ $//')
  local wanted
  wanted=$(tr ' ' '\n' <<<"$want" | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//')

  local ok=1
  [[ "$expect" == ok && $status -ne 0 ]] && ok=0
  [[ "$expect" == fail && $status -eq 0 ]] && ok=0
  [[ "$got" != "$wanted" ]] && ok=0

  if (( ok )); then
    echo "PASS: $name"
    pass=$((pass + 1))
  else
    echo "FAIL: $name (exit $status, gh asked about [$got], wanted [$wanted])"
    sed 's/^/    /' "$work/out"
    fail=$((fail + 1))
  fi
}

# Push to an existing branch, previous tip present: only the new commit.
run_case "push: fast-forward checks before..HEAD" ok "$C" -- \
  VERIFY_MODE=push EVENT_BEFORE="$B" HEAD_SHA="$C"

# Push of several commits.
run_case "push: several commits" ok "$B $C" -- \
  VERIFY_MODE=push EVENT_BEFORE="$A" HEAD_SHA="$C"

# Force push that replaced a commit still in the checkout: the new one only.
git checkout --quiet rewritten
run_case "push: force push, old tip present" ok "$D" -- \
  VERIFY_MODE=push EVENT_BEFORE="$C" HEAD_SHA="$D"

# Force push whose old tip is gone: the payload's list is used.
payload "$work/forced.json" "$D"
run_case "push: force push, old tip gone, payload lists the new commit" ok "$D" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$D" GITHUB_EVENT_PATH="$work/forced.json"

# Same, but the rewritten commit is unsigned: it must fail.
run_case "push: force push, unsigned rewritten commit fails" fail "$D" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$D" GITHUB_EVENT_PATH="$work/forced.json" UNSIGNED="$D"

# Force push that only moved the branch back: no new commit, the tip is checked.
payload "$work/rewind.json"
run_case "push: rewind checks the tip" ok "$B" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$B" GITHUB_EVENT_PATH="$work/rewind.json"

# Old tip gone, no payload, nothing to fetch from: refuse, never pass.
run_case "push: old tip gone and no payload fails closed" fail "" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$D"

# Payload at GitHub's cap may be truncated: refuse.
ids=()
for ((i = 0; i < PAYLOAD_COMMIT_CAP; i++)); do ids+=("$D"); done
payload "$work/capped.json" "${ids[@]}"
run_case "push: payload at the cap fails closed" fail "" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$D" GITHUB_EVENT_PATH="$work/capped.json"

# A payload id that is not a commit id: refuse.
# shellcheck disable=SC2016 # the command substitution is the payload under test
echo '{"commits":[{"id":"$(touch /tmp/pwned)"}]}' >"$work/bad.json"
run_case "push: invalid id in payload fails" fail "" -- \
  VERIFY_MODE=push EVENT_BEFORE="$GONE_SHA" HEAD_SHA="$D" GITHUB_EVENT_PATH="$work/bad.json"
git checkout --quiet main

# New branch: only its tip.
run_case "push: new branch checks the tip" ok "$C" -- \
  VERIFY_MODE=push EVENT_BEFORE="$ZERO_SHA" HEAD_SHA="$C"

# A before that is not a commit id: refuse.
run_case "push: invalid before fails" fail "" -- \
  VERIFY_MODE=push EVENT_BEFORE='main; echo hi' HEAD_SHA="$C"

# Release: the release commit only.
run_case "release: checks the release commit" ok "$C" -- \
  VERIFY_MODE=release HEAD_SHA="$C"

# PR: base..HEAD, and an unsigned commit fails.
run_case "pr: checks base..HEAD" ok "$B $C" -- \
  VERIFY_MODE=pr BASE_REF="$A" HEAD_SHA="$C"
run_case "pr: unsigned commit fails" fail "$B $C" -- \
  VERIFY_MODE=pr BASE_REF="$A" HEAD_SHA="$C" UNSIGNED="$B"
run_case "pr: missing base-ref fails" fail "" -- \
  VERIFY_MODE=pr HEAD_SHA="$C"

# Bad inputs.
run_case "invalid verify-mode fails" fail "" -- \
  VERIFY_MODE=nope HEAD_SHA="$C"
run_case "invalid repository fails" fail "" -- \
  VERIFY_MODE=release HEAD_SHA="$C" REPOSITORY='a/b; rm -rf /'
run_case "invalid head commit fails" fail "" -- \
  VERIFY_MODE=release HEAD_SHA=HEAD

echo ""
echo "${pass} passed, ${fail} failed"
(( fail == 0 ))
