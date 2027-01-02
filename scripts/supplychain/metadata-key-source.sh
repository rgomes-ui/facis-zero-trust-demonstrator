#!/usr/bin/env bash
# Where the key that signs the attestation reference metadata comes from
# (docs/attestation-provisioning.md), chosen by the variable METADATA_KEY_SOURCE of the environment,
# and the two committed certificates every check verifies against. Prints NAME=value lines for $GITHUB_ENV -
# references and paths, never key material:
#
#   METADATA_KEY          what scripts/attestation-provision/sign.sh signs with
#   METADATA_SIGNER_CERT  the signer's certificate, carried in every signature
#   METADATA_CA_CERT      the metadata CA the signer chains to: what a zone verifies against
#
#   (unset)   refused: a run without the key would leave images, and a release, whose gateway no zone
#             can be provisioned for. Unlike the image signing key there is no default.
#   interim   env://METADATA_INTERIM_KEY, docs/contracts/keys/interim-metadata-{signer,ca}.crt
#   client    env://METADATA_CLIENT_KEY, docs/contracts/keys/client-metadata-{signer,ca}.crt
#
# The key is an unencrypted PEM private key held as a secret: that is what CMC's metatool reads, so
# a key that cannot leave its store (a transit engine) is not a source here.
#
#   METADATA_KEY_SOURCE=interim|client scripts/supplychain/metadata-key-source.sh
set -euo pipefail

source="${METADATA_KEY_SOURCE:-}"
case "$source" in
  "")
    echo "::error::METADATA_KEY_SOURCE is not set in the release environment; it must be interim or client - nothing is built or signed" >&2
    exit 1 ;;
  interim|client)
    upper="$(printf '%s' "$source" | tr '[:lower:]' '[:upper:]')"
    echo "METADATA_KEY=env://METADATA_${upper}_KEY"
    echo "METADATA_SIGNER_CERT=docs/contracts/keys/$source-metadata-signer.crt"
    echo "METADATA_CA_CERT=docs/contracts/keys/$source-metadata-ca.crt" ;;
  *)
    echo "::error::METADATA_KEY_SOURCE is '$source'; it must be interim or client" >&2
    exit 1 ;;
esac
echo "METADATA_KEY_SOURCE=$source"
