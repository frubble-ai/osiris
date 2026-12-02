#!/usr/bin/env bash
# Pushes the built image to Artifact Registry unless its tag is already there.
# A tag is pushed once and never pushed over: a re-run of a commit reuses the
# image its first run pushed. That image passed the scan of its own run, not
# this one, so it is scanned again here with the current rules before it is
# allowed to deploy.
set -euo pipefail
: "${IMAGE:?registry path and tag}" "${LOCAL_IMAGE:?tag the build job used}" "${IMAGE_TAR:?path to the image tarball}"

# IMAGE is composed in the workflow from GCP_REGISTRY; unset, it still passes
# the guard above as "/frubble-osiris:<sha>" and fails later with an empty host.
registry="${IMAGE%%/*}"
if [ -z "$registry" ] || [ "$registry" = "$IMAGE" ]; then
  echo "::error::IMAGE has no registry host: '$IMAGE'. Is GCP_REGISTRY set on the environment?"
  exit 1
fi

gcloud auth configure-docker "$registry" --quiet

# IMAGE is <location>-docker.pkg.dev/<project>/<repository>/<image>[/<more>]:<tag>.
case "$registry" in
  *-docker.pkg.dev) location="${registry%-docker.pkg.dev}" ;;
  *)
    echo "::error::IMAGE is not on Artifact Registry: '$IMAGE'"
    exit 1
    ;;
esac
path="${IMAGE#*/}"
# The tag is what follows the colon in the last path segment; without one the image has no tag.
case "${path##*/}" in
  *:?*) ;;
  *)
    echo "::error::IMAGE has no tag: '$IMAGE'"
    exit 1
    ;;
esac
tag="${path##*:}"
path="${path%:*}"
project="${path%%/*}"
path="${path#*/}"
repository="${path%%/*}"
package="${path#*/}"
if [ -z "$project" ] || [ -z "$repository" ] || [ -z "$package" ] || [ "$package" = "$path" ]; then
  echo "::error::IMAGE is not <registry>/<project>/<repository>/<image>:<tag>: '$IMAGE'"
  exit 1
fi

# The tag is looked up through the Artifact Registry API, so the answer is a status code and a
# JSON error, not text that gcloud words. The tag is absent only when the API says so: 404 with
# error.status NOT_FOUND. Anything else (a denied call, an expired token, a 5xx, no answer, a
# body that is not the API's) could hide a tag that is there, and a push over it would replace the
# image a previous run deployed, so it stops the job.
lookup=$(mktemp)
trap 'rm -f "$lookup"' EXIT
url="https://artifactregistry.googleapis.com/v1/projects/${project}/locations/${location}/repositories/${repository}/packages/${package//\//%2F}/tags/${tag}"
token=$(gcloud auth print-access-token)
# The token goes through stdin, so it is not on the command line.
if ! status=$(printf 'header = "Authorization: Bearer %s"\n' "$token" \
  | curl -sS --max-time 30 -K - -o "$lookup" -w '%{http_code}' "$url"); then
  echo "::error::could not ask the registry whether $IMAGE is already there"
  exit 1
fi

case "$status" in
  200)
    echo "$IMAGE is already in the registry; scanning it instead of pushing"
    trivy image --severity CRITICAL --exit-code 1 "$IMAGE"
    exit 0
    ;;
  404)
    if ! jq -e '.error.status == "NOT_FOUND"' "$lookup" >/dev/null 2>&1; then
      echo "::error::the registry answered 404 without NOT_FOUND for $IMAGE; not treating the tag as absent"
      cat "$lookup" >&2
      exit 1
    fi
    ;;
  *)
    echo "::error::could not tell whether $IMAGE is already in the registry (HTTP $status)"
    cat "$lookup" >&2
    exit 1
    ;;
esac

docker load --input "$IMAGE_TAR"
docker tag "$LOCAL_IMAGE" "$IMAGE"
docker push "$IMAGE"
