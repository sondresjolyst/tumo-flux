#!/usr/bin/env bash
set -euo pipefail

: "${PR_BRANCH:?}" "${PR_TITLE:?}"

# A fork can open a pull request from a branch with the same name.
open_prs=$(gh pr list --head "${PR_BRANCH}" --state open --json isCrossRepository \
    --jq 'map(select(.isCrossRepository | not)) | length')
if [[ "${open_prs}" -gt 0 ]]; then
    echo "A pull request for ${PR_BRANCH} is already open."
    exit 0
fi

echo "Create PR"
gh pr create --head "${PR_BRANCH}" --base main --title "${PR_TITLE}" \
    --body "**automatic pull request**" --label "enhancement"
