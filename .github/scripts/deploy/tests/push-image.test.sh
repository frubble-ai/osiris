#!/usr/bin/env bash
# Runs push-image.sh against fake gcloud, curl, docker and trivy commands, and checks what it did
# with each answer the registry can give: push on a true miss, scan on a hit, abort on anything else.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../push-image.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bin="$work/bin"
mkdir -p "$bin"

# The fakes log every call; curl answers what FAKE_CURL_STATUS and FAKE_CURL_BODY say, or fails
# like a network error when FAKE_CURL_EXIT is set.
cat >"$bin/gcloud" <<'FAKE'
#!/usr/bin/env bash
echo "gcloud $*" >>"$CALLS"
if [ "${1:-}" = auth ] && [ "${2:-}" = print-access-token ]; then echo fake-token; fi
FAKE
cat >"$bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
cat >/dev/null || true
[ -z "${FAKE_CURL_EXIT:-}" ] || exit "$FAKE_CURL_EXIT"
out=""
while [ $# -gt 0 ]; do
  [ "$1" = -o ] && out="$2"
  shift
done
printf '%s' "${FAKE_CURL_BODY:-}" >"$out"
printf '%s' "$FAKE_CURL_STATUS"
FAKE
for fake in docker trivy; do
  printf '#!/usr/bin/env bash\necho "%s $*" >>"$CALLS"\n' "$fake" >"$bin/$fake"
done
chmod +x "$bin"/*

failures=0

# run <name> <expected exit: ok|fail> <expected: push|scan|none> -- the fake's answer is in the env,
# and IMAGE_UNDER_TEST names the image (default: a single-segment one).
run() {
  local name="$1" want_exit="$2" want_call="$3" got_exit=0
  : >"$work/calls"
  PATH="$bin:$PATH" CALLS="$work/calls" \
    IMAGE="${IMAGE_UNDER_TEST:-us-central1-docker.pkg.dev/proj/repo/frubble-osiris:abc123}" \
    LOCAL_IMAGE="frubble-osiris:abc123" IMAGE_TAR="$work/image.tar" \
    "$script" >"$work/out" 2>&1 || got_exit=$?

  local pushed=false scanned=false
  grep -q '^docker push' "$work/calls" && pushed=true
  grep -q '^trivy image' "$work/calls" && scanned=true

  local ok=true
  case "$want_exit" in
    ok) [ "$got_exit" -eq 0 ] || ok=false ;;
    fail) [ "$got_exit" -ne 0 ] || ok=false ;;
  esac
  case "$want_call" in
    push) { $pushed && ! $scanned; } || ok=false ;;
    scan) { $scanned && ! $pushed; } || ok=false ;;
    none) { ! $pushed && ! $scanned; } || ok=false ;;
  esac

  if $ok; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $got_exit, pushed=$pushed, scanned=$scanned)"
    sed 's/^/     /' "$work/out"
    failures=$((failures + 1))
  fi
}

miss='{"error":{"code":404,"message":"Tag not found","status":"NOT_FOUND"}}'
denied_with_text='{"error":{"code":403,"message":"Permission denied (the resource may be NOT_FOUND or not exist)","status":"PERMISSION_DENIED"}}'

FAKE_CURL_STATUS=404 FAKE_CURL_BODY="$miss" run "an exact miss pushes the image" ok push
FAKE_CURL_STATUS=200 FAKE_CURL_BODY='{"name":"tag"}' run "an existing tag is scanned, not pushed over" ok scan
FAKE_CURL_STATUS=403 FAKE_CURL_BODY="$denied_with_text" run "a permission error that says NOT_FOUND aborts" fail none
FAKE_CURL_STATUS=404 FAKE_CURL_BODY="$denied_with_text" run "a 404 whose status is not NOT_FOUND aborts" fail none
FAKE_CURL_STATUS=404 FAKE_CURL_BODY='<html>not found</html>' run "a 404 that is not the API's JSON aborts" fail none
FAKE_CURL_STATUS=404 FAKE_CURL_BODY='' run "a 404 with no body aborts" fail none
FAKE_CURL_STATUS=401 FAKE_CURL_BODY='{"error":{"status":"UNAUTHENTICATED"}}' run "an auth error aborts" fail none
FAKE_CURL_STATUS=503 FAKE_CURL_BODY='{"error":{"status":"UNAVAILABLE"}}' run "a server error aborts" fail none
FAKE_CURL_STATUS=000 FAKE_CURL_EXIT=7 run "a network failure aborts" fail none

# What the lookup asked: the URL for a nested image name, and no token on the command line.
asked_for() {
  local name="$1" url="$2"
  if grep -qF -- "$url" "$work/calls" && ! grep -q 'fake-token' <(grep '^curl' "$work/calls"); then
    echo "ok   $name"
  else
    echo "FAIL $name"
    sed 's/^/     /' "$work/calls"
    failures=$((failures + 1))
  fi
}

IMAGE_UNDER_TEST="europe-west1-docker.pkg.dev/proj/repo/team/app:v1" \
  FAKE_CURL_STATUS=404 FAKE_CURL_BODY="$miss" run "a nested image name is looked up and pushed" ok push
asked_for "the lookup URL has the location, the nested image as team%2Fapp, and the tag; the token is not an argument" \
  "https://artifactregistry.googleapis.com/v1/projects/proj/locations/europe-west1/repositories/repo/packages/team%2Fapp/tags/v1"

# An IMAGE the script cannot place on Artifact Registry stops before any lookup or push.
export FAKE_CURL_STATUS=404 FAKE_CURL_BODY="$miss"
for bad in \
  "ghcr.io/proj/repo/app:abc" \
  "us-central1-docker.pkg.dev/proj/repo/app" \
  "us-central1-docker.pkg.dev/proj/repo/app:" \
  "us-central1-docker.pkg.dev/proj/app:abc" \
  "us-central1-docker.pkg.dev/proj:abc" \
  "us-central1-docker.pkg.dev//repo/app:abc"; do
  IMAGE_UNDER_TEST="$bad" run "refuses $bad" fail none
  ! grep -q '^curl' "$work/calls" || { echo "FAIL refuses $bad: it still asked the registry"; failures=$((failures + 1)); }
done

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
