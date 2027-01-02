#!/usr/bin/env bash
# The gateway image a run of release.yml is given by its digest instead of building it (the input
# gateway_digest): what must hold before the run builds or signs any image. A build writes the commit
# into the image, so a rebuilt gateway has another digest than the one that was measured; the measured
# image itself is released instead. sign-verify.sh later signs every image of the list, this one too,
# so an image that was not checked here would leave with a good signature. Refused unless
#
#   - the digest is sha256:<64 lower-case hex digits>;
#   - the measurement record of every zone the run signs metadata for (deployment/attestation) names
#     <registry/path>/atls-gateway at that digest, the reference the release will list: a zone's install
#     compares the record's whole reference with the image it is about to run (scripts/lifecycle.sh);
#   - the registry holds it there, and the admission provider's own code (cmd/imageverify)
#     accepts it there: signed for that repository with the selected source's key, an SBOM of that
#     repository at that digest, the mock attestation, one linux/amd64 image. Another image's digest,
#     or that of a signature stored beside the gateway, fails here;
#   - scripts/attestation-provision/check-measurement.sh passes: record, zone pin and zone file agree,
#     and the rootfs digest the metadata carries is the one measured from the image.
#
#   [SIGNING_PUBLIC_KEY=docs/contracts/keys/<source>-cosign.pub] [IMAGEVERIFY_FLAGS=...] \
#     [ATTESTATION_PROVISION=<built attestation-provision>] [ORAS=oras] \
#     scripts/supplychain/given-gateway.sh <registry/path> <sha256:digest>
#
# Run from the repository root. ZONES_ROOT reads the zones' files under another root (tests only).
# Needs go, jq, and what check-measurement.sh needs: oras, python3 with PyYAML, and root or sudo -n.
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: $0 <registry/path> <sha256:digest>" >&2; exit 2; }
repository="$1/atls-gateway" digest="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
public="${SIGNING_PUBLIC_KEY:-docs/contracts/keys/interim-cosign.pub}"
zones="${ZONES_ROOT:-.}"
refuse() { echo "::error::given-gateway: $* - no image is built or signed"; exit 1; }

[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || refuse "$(printf '%q' "$digest") is not a digest (sha256:<64 lower-case hex digits>)"
for config in "$zones"/deployment/attestation/*.json; do
  zone="$(basename "$config" .json)"
  named="$(jq -r '.image | strings' "$zones/deployment/train/measurements/trust.facis.cloud/$zone/atls-gateway.json")" || named=""
  [ "$named" = "$repository@$digest" ] \
    || refuse "the measurement record of $zone names ${named:-no image}, not the given $repository@$digest: measure the image and commit its values for every zone first"
done
# shellcheck disable=SC2086 # the flags are a word list on purpose
go run ./cmd/imageverify -key "$public" -repository "$repository" ${IMAGEVERIFY_FLAGS:-} "$repository@$digest" \
  || refuse "$repository@$digest is not a signed and attested gateway image (the reason is above)"
"$here/../attestation-provision/check-measurement.sh" --root "$zones" ${ATTESTATION_PROVISION:+--provision "$ATTESTATION_PROVISION"} \
  || refuse "the metadata this commit gives is not that of $digest (the failed check is above)"
echo "given-gateway: $repository@$digest is signed, attested and the image every zone's metadata describes"
