#!/usr/bin/env bash
# Release notes for a version tag: the commits since the previous version tag,
# without the version bump itself. Usage: tool/release-notes.sh v0.9.2
set -euo pipefail
tag=$1
repo=${GITHUB_REPOSITORY:-StephenBrown2/supercharger_bingo}
prev=$(git describe --tags --abbrev=0 --match 'v*' "$tag^" 2>/dev/null || true)

echo '## Changes'
echo
git log --reverse --no-merges --format='- %s' "${prev:+$prev..}$tag" |
  grep -v '^- chore: release ' || true
echo
echo 'The Android APKs are signed with the release key. The iOS and macOS builds are unsigned.'
if [ -n "$prev" ]; then
  echo
  echo "**Full changelog**: https://github.com/$repo/compare/$prev...$tag"
fi
