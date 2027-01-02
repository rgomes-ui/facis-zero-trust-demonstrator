#!/usr/bin/env bash
# Build every image under deployment/docker/ for linux/amd64, labelled with the signing key's source
# (SIGNING_KEY_SOURCE, interim by default),
# push it to <registry/path>/<name>:<tag>, and append its digest reference to <images.txt>. The release
# candidate job runs this, then sign-verify.sh on the digests.
#
# With a gateway digest the image atls-gateway is not built: the one the registry already holds at that
# digest, which given-gateway.sh checked, gets the tag and its place in the list. ORAS names the oras
# binary that tags it; the manifest stays the same bytes, so the digest does too.
#
#   [ORAS=oras] scripts/supplychain/build-push.sh <registry/path> <tag> <images.txt> [<gateway digest>]
set -euo pipefail

[ $# -eq 3 ] || [ $# -eq 4 ] || { echo "usage: $0 <registry/path> <tag> <images.txt> [<gateway digest>]" >&2; exit 2; }
repository="$1" tag="$2" list="$3" gateway="${4:-}"
revision="${GITHUB_SHA:-$(git rev-parse HEAD)}"
: > "$list"
for dockerfile in deployment/docker/*/Dockerfile; do
  name="$(basename "$(dirname "$dockerfile")")"
  ref="$repository/$name:$tag"
  if [ "$name" = atls-gateway ] && [ -n "$gateway" ]; then
    "${ORAS:-oras}" tag "$repository/$name@$gateway" "$tag"
    echo "$repository/$name@$gateway" >> "$list"
    echo "given  $repository/$name@$gateway"
    continue
  fi
  docker build --platform linux/amd64 --provenance=false --sbom=false \
    --label "eu.facis.ztd.signing-key=${SIGNING_KEY_SOURCE:-interim}" --label "org.opencontainers.image.revision=$revision" \
    -f "$dockerfile" -t "$ref" .
  case "$name" in
    participant|protected-resource) python3 scripts/ci/check-runtime-files.py "$ref" "$name" ;;
  esac
  docker push -q "$ref" >/dev/null
  digest="$(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" | grep -m1 "^$repository/$name@sha256:")"
  echo "$digest" >> "$list"
  echo "pushed $digest"
done
if [ -n "$gateway" ] && ! grep -qxF "$repository/atls-gateway@$gateway" "$list"; then
  echo "::error::build-push: the given gateway $gateway is not in the list: deployment/docker/ holds no atls-gateway"
  exit 1
fi
