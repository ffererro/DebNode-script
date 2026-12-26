#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 GITHUB_OWNER GITHUB_REPO [RELEASE_TAG]" >&2
  exit 2
fi
owner="$1" repo="$2" tag="${3:-runtime-assets-v1}"
command -v curl >/dev/null || { echo "Install curl first." >&2; exit 1; }
command -v gh >/dev/null || { echo "Install and authenticate GitHub CLI (gh) first." >&2; exit 1; }
gh auth status >/dev/null
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# One-time migration of the large mask bundle. New node installs fetch it from
# the user's GitHub Release, not from the source distribution host.
curl -fLsS --proto '=https' --proto-redir '=https' --retry 3 --max-time 900 \
  'https://script.yaroslav8133.ru:2053/mask/streamhub-site.tar.xz' \
  -o "$work/streamhub-site.tar.xz"

if gh release view "$tag" --repo "$owner/$repo" >/dev/null 2>&1; then
  gh release upload "$tag" "$work/streamhub-site.tar.xz" --clobber --repo "$owner/$repo"
else
  gh release create "$tag" "$work/streamhub-site.tar.xz" --title "Runtime assets" \
    --notes "StreamHub mask bundle for this fork." --repo "$owner/$repo"
fi
echo "Uploaded mask bundle to $owner/$repo ($tag)."
