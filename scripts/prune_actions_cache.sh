#!/usr/bin/env bash
# Deletes the GitHub Actions cache entries of one ref that a newer entry
# supersedes.
#
# CI saves one entry per job and commit, under a key that ends in the commit
# SHA, and a restore takes only the newest entry of a key prefix. The older
# ones are never read again. GitHub evicts nothing until the repository is over
# its 10 GiB limit, and then by last access, which takes the caches that are
# read once a day, such as the nightly Windows ones, before the stale entries
# of a busy day.
#
# A family is every key that differs only in its commit SHA. The newest
# PRUNE_KEEP entries of each family stay. A key that does not end in a commit
# SHA is left alone. A file hash inside a key, as the nimcache key has, does
# not start a new family: an entry under an old hash is read no more than one
# under an old commit.
#
# Environment:
#   GITHUB_REPOSITORY   owner/repo, set by Actions
#   GH_TOKEN            token with actions:write (actions:read is enough for DRY_RUN)
#   PRUNE_REF           optional; ref whose entries are pruned (default refs/heads/master)
#   PRUNE_KEEP          optional; entries kept per family (default 2)
#   DRY_RUN             optional; when set, lists what would be deleted and deletes nothing
set -euo pipefail

: "${GITHUB_REPOSITORY:?}"
repo=$GITHUB_REPOSITORY
ref=${PRUNE_REF:-refs/heads/master}
keep=${PRUNE_KEEP:-2}

superseded=$(
  gh api --paginate "repos/$repo/actions/caches?per_page=100&ref=$ref" --jq '.actions_caches[]' |
    jq -s -r --argjson keep "$keep" '
      map(select(.key | test("-[0-9a-f]{40}$")))
      | group_by(.key | sub("-[0-9a-f]{40}$"; "") | gsub("[0-9a-f]{64}"; "<hash>"))
      | map(sort_by(.created_at, .id) | reverse | .[$keep:])
      | flatten
      | .[] | [.id, .size_in_bytes, .key] | @tsv'
)

usage=$(gh api "repos/$repo/actions/cache/usage" --jq '.active_caches_size_in_bytes') || usage=0
usage=${usage:-0}
echo "prune caches: cache usage before this run, MB: $((usage / 1000000))"
if [ "$usage" -gt 8000000000 ]; then
  echo "::warning::prune caches: the cache is close to its 10 GiB limit, bytes in use: $usage"
fi

if [ -z "$superseded" ]; then
  echo "prune caches: nothing to delete on $ref"
  exit 0
fi

count=0
bytes=0
while IFS=$'\t' read -r id size key; do
  if [ -n "${DRY_RUN:-}" ]; then
    echo "would delete: $key"
  # A concurrent run may have deleted it first.
  elif gh api -X DELETE "repos/$repo/actions/caches/$id" > /dev/null; then
    echo "deleted: $key"
  else
    echo "::warning::prune caches: could not delete: $key"
    continue
  fi
  count=$((count + 1))
  bytes=$((bytes + size))
done <<< "$superseded"

echo "prune caches: ${DRY_RUN:+would have }deleted $count entries, $((bytes / 1000000)) MB, on $ref"
