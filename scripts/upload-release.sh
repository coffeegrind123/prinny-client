#!/usr/bin/env bash
# Upload files to a release that already exists: upload-release.sh TAG FILE...
#
# `gh release upload` fails when the release is missing. The action used before
# created one instead, a second draft that release-update never publishes.
# Retried because GitHub sometimes answers an upload with an error page, and one
# failed upload leaves the whole release a draft.
set -euo pipefail

ATTEMPTS=5
tag=$1
shift

for ((attempt = 1; attempt <= ATTEMPTS; attempt++)); do
  if gh release upload "$tag" "$@" --clobber --repo "$GITHUB_REPOSITORY"; then
    exit 0
  fi
  if ((attempt < ATTEMPTS)); then
    echo "::warning::upload attempt $attempt failed; retrying in $((attempt * 15))s"
    sleep $((attempt * 15))
  fi
done
echo "::error::could not upload to $tag after $ATTEMPTS attempts"
exit 1
