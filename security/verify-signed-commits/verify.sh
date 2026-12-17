#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, firestoned
# SPDX-License-Identifier: MIT
#
# Verifies, through the GitHub API, that every commit a PR, push or release
# brings in is signed and verified.
#
# Inputs (environment, never interpolated into the script):
#   VERIFY_MODE        pr | push | release
#   BASE_REF           pr mode: the ref the PR is compared against
#   EVENT_BEFORE       push mode: github.event.before, the branch's previous tip
#   HEAD_SHA           github.sha
#   REPOSITORY         github.repository (owner/name)
#   GITHUB_EVENT_PATH  set by the runner: the event payload
#   GH_TOKEN           read by gh

set -euo pipefail

readonly SHA_RE='^[0-9a-f]{40}([0-9a-f]{24})?$'
readonly ZERO_SHA_RE='^0+$'
readonly REPOSITORY_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
# GitHub lists at most this many commits in a push event's payload.
readonly PAYLOAD_COMMIT_CAP=2048

die() {
  echo "ERROR: $*" >&2
  exit 1
}

is_sha() {
  [[ "$1" =~ $SHA_RE ]]
}

has_commit() {
  git cat-file -e "${1}^{commit}" 2>/dev/null
}

# The commits a push event's payload lists: those reachable from the new tip
# and not from the previous one, the same set as before..after.
commits_from_event() {
  [[ -n "${GITHUB_EVENT_PATH:-}" && -r "$GITHUB_EVENT_PATH" ]] \
    || die "the push event payload (GITHUB_EVENT_PATH) is not readable"
  command -v jq >/dev/null || die "jq is required to read the push event payload"

  local count
  count=$(jq '.commits | length' "$GITHUB_EVENT_PATH")
  if (( count >= PAYLOAD_COMMIT_CAP )); then
    die "the push event lists ${count} commits, GitHub's cap, so the list may be truncated"
  fi
  if (( count == 0 )); then
    # A push that only moves the branch back adds no commit; still check the tip.
    echo "$HEAD_SHA"
    return
  fi

  local id
  while read -r id; do
    is_sha "$id" || die "the push event payload holds an invalid commit id: ${id}"
    echo "$id"
  done < <(jq -r '.commits[].id' "$GITHUB_EVENT_PATH")
}

commits_in_push() {
  local before="${EVENT_BEFORE:-}"

  if [[ -z "$before" || "$before" =~ $ZERO_SHA_RE ]]; then
    echo "New branch: verifying only its tip" >&2
    echo "$HEAD_SHA"
    return
  fi
  is_sha "$before" || die "github.event.before is not a commit id: ${before}"

  if has_commit "$before"; then
    git rev-list "${before}..${HEAD_SHA}"
    return
  fi

  # A force push replaced the previous tip (or the clone is shallow), so it
  # is not in this checkout and before..HEAD cannot be computed locally.
  echo "The previous tip ${before} is not in this checkout (force push or shallow clone)" >&2

  if [[ -n "${GITHUB_EVENT_PATH:-}" && -r "$GITHUB_EVENT_PATH" ]]; then
    echo "Using the commits the push event lists" >&2
    commits_from_event
    return
  fi

  echo "No push event payload; fetching the previous tip" >&2
  if git fetch --quiet --no-tags origin "$before" 2>/dev/null && has_commit "$before"; then
    git rev-list "${before}..${HEAD_SHA}"
    return
  fi

  die "cannot tell which commits the push added: ${before} is neither in the checkout, in the event payload nor fetchable"
}

main() {
  [[ "${REPOSITORY:-}" =~ $REPOSITORY_RE ]] || die "invalid repository: ${REPOSITORY:-<unset>}"
  is_sha "${HEAD_SHA:-}" || die "invalid head commit: ${HEAD_SHA:-<unset>}"

  local commits
  case "${VERIFY_MODE:-}" in
    release)
      echo "=== Verifying release commit ==="
      commits="$HEAD_SHA"
      ;;
    pr)
      [[ -n "${BASE_REF:-}" ]] || die "pr mode needs base-ref"
      echo "=== Commits to verify in PR ==="
      commits=$(git rev-list "${BASE_REF}..HEAD")
      ;;
    push)
      echo "=== Commits to verify in push ==="
      commits=$(commits_in_push)
      ;;
    *)
      die "Invalid verify-mode: ${VERIFY_MODE:-<unset>}"
      ;;
  esac

  if [[ -z "$commits" ]]; then
    echo "No commits to verify"
    return 0
  fi

  local commit
  for commit in $commits; do
    if has_commit "$commit"; then
      git show --no-patch --format="%H %an <%ae> %s" "$commit"
    else
      echo "$commit (not in this checkout)"
    fi
  done
  echo ""

  local unsigned=() result verified reason
  for commit in $commits; do
    echo "Checking commit: $commit"
    result=$(gh api "repos/${REPOSITORY}/commits/${commit}" \
      --jq '.commit.verification | "\(.verified) \(.reason)"') \
      || die "GitHub API lookup failed for ${commit}"
    read -r verified reason <<<"$result"

    if [[ "$verified" == "true" ]]; then
      echo "✓ Commit $commit is signed and verified"
    else
      echo "✗ Commit $commit is NOT signed or not verified (reason: ${reason})"
      unsigned+=("$commit")
    fi
  done

  echo ""
  if (( ${#unsigned[@]} > 0 )); then
    echo "=========================================="
    echo "ERROR: Found unsigned commits:"
    echo "=========================================="
    printf '%s\n' "${unsigned[@]}"
    echo ""
    echo "All commits must be signed with GPG or SSH keys."
    echo "See CONTRIBUTING.md for setup instructions."
    echo ""
    echo "GitHub shows commit signatures with a 'Verified' badge."
    echo "Check: https://github.com/${REPOSITORY}/commits"
    echo ""
    exit 1
  fi

  echo "=========================================="
  echo "✓ All commits are properly signed and verified"
  echo "=========================================="
}

main "$@"
