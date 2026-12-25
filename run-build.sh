#!/usr/bin/env bash
set -euo pipefail

: "${GH_TOKEN:?Set GH_TOKEN to a GitHub token with Actions write permission}"

curl --fail --silent --show-error \
  --request POST \
  --header "Accept: application/vnd.github+json" \
  --header "Authorization: Bearer ${GH_TOKEN}" \
  --header "X-GitHub-Api-Version: 2022-11-28" \
  --data '{"ref":"main"}' \
  "https://api.github.com/repos/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/actions/workflows/build-image.yml/dispatches"

printf 'Build workflow dispatched on main. Check the Actions tab for status and the image artifact.\n'
