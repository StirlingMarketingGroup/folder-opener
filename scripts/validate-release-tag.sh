#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

die() {
  echo "::error::$*" >&2
  exit 1
}

sha="${GITHUB_SHA:-}"
[ -n "$sha" ] || die "Missing GITHUB_SHA"

if [ "$#" -eq 0 ]; then
  repo="${GITHUB_REPOSITORY:-}"
  tag="${WORKFLOW_RUN_HEAD_BRANCH:-}"
  [ "${GITHUB_EVENT_NAME:-}" = "workflow_run" ] || die "Unsupported event: ${GITHUB_EVENT_NAME:-}"
  [ "${GITHUB_REF:-}" = "refs/heads/master" ] || die "Releases require refs/heads/master"
  [ -n "$repo" ] || die "Missing GITHUB_REPOSITORY"
  [ "${WORKFLOW_RUN_EVENT:-}" = "push" ] || die "Triggering workflow_run must be push"
  [ "${WORKFLOW_RUN_CONCLUSION:-}" = "success" ] || die "Triggering workflow_run did not succeed"
  [ "${WORKFLOW_RUN_PATH:-}" = ".github/workflows/release-tag.yml" ] || die "Untrusted triggering workflow path"
  [ "${WORKFLOW_RUN_REPO:-}" = "$repo" ] || die "Refusing foreign source repository"
  [ "${WORKFLOW_RUN_HEAD_REPO:-}" = "$repo" ] || die "Refusing foreign head repository"

  [ "${WORKFLOW_RUN_HEAD_SHA:-}" = "$sha" ] || die "Triggering head_sha does not match trusted master commit"
elif [ "$#" -eq 1 ] && [ "$1" = "--verify-tag" ]; then
  tag="${RELEASE_TAG:-}"
else
  die "Usage: $0 [--verify-tag]"
fi

version_pattern='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
[[ "$tag" =~ $version_pattern ]] || die "Expected a release tag such as v1.2.3"
resolved="$(git rev-parse --verify --quiet "refs/tags/${tag}^{commit}")" \
  || die "Tag $tag is missing or does not identify a commit"
[ "$resolved" = "$sha" ] || die "Tag $tag points to $resolved, expected $sha"

if [ "$#" -eq 0 ]; then
  printf 'release_tag=%s\n' "$tag" >> "$GITHUB_OUTPUT"
fi
echo "Validated release tag $tag at $sha"
