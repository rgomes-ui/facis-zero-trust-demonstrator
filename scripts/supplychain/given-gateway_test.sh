#!/usr/bin/env bash
# Cases for the gateway image a release is given by its digest (given-gateway.sh, and build-push.sh with
# a fourth argument). Against a real registry, with the real cosign, oras, cmd/imageverify,
# attestation-provision and check-measurement.sh: a gateway that is signed, attested, recorded and
# measured is accepted, and each of these is refused for its own reason - a digest that is not one,
# another image's digest (unrecorded, recorded, and copied into the gateway's repository with its
# signature), the digest of the gateway's own signature, an image that is unsigned, signed by another
# key, signed but not attested or for another platform, a zone whose record or pin names another image
# or whose record names the image in another repository,
# and metadata whose rootfs digest is not the image's. Then build-push.sh with a stand-in docker: the
# given gateway is not built, its tag names the same digest, and the list holds it.
#
#   REGISTRY=localhost:5000 [ORAS=oras] [COSIGN=cosign] scripts/supplychain/given-gateway_test.sh
#
# The registry is plain http (a registry:2 on the runner); the key is made for the run. Needs go, jq,
# python3 with PyYAML, and root or sudo -n (the measurement).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export ORAS="${ORAS:-oras}" COSIGN="${COSIGN:-cosign}" COSIGN_PASSWORD="" DOCKER=false
prefix="${REGISTRY:?set REGISTRY to a plain-http test registry}/given-gateway-test"
cd "$root"

failures=0
fail() { echo "FAIL  $1 ($2)"; [ -s "$work/log" ] && sed 's/^/        /' "$work/log"; failures=$((failures + 1)); }
check() { local name=$1; shift; if "$@" >"$work/log" 2>&1; then echo "ok    $name"; else fail "$name" "the check did not hold"; fi; }
refused() { # name reason command...   (refused, and for this reason: a failure for another is a failure)
  local name=$1 reason=$2; shift 2
  if "$@" >"$work/log" 2>&1; then fail "$name" "accepted, want refused"
  elif grep -qE -- "$reason" "$work/log"; then echo "ok    $name"
  else fail "$name" "refused, but not with '$reason'"; fi
}

go build -o "$work/attestation-provision" ./cmd/attestation-provision
go run ./cmd/mockattest -profile sw > "$work/mock.json"
for key in signer other; do (cd "$work" && "$COSIGN" generate-key-pair --output-key-prefix "$key" >/dev/null 2>&1); done

image() { # repository content [architecture]   -> pushes a one-file image, prints its digest
  local dir; dir="$(mktemp -d "$work/image.XXXXXX")"
  python3 -P - "$dir" "$2" "${3:-amd64}" <<'PY'
import gzip, hashlib, io, json, sys, tarfile
out, content, arch = sys.argv[1:]
layer = io.BytesIO()
with tarfile.open(fileobj=layer, mode="w") as t:
    f = tarfile.TarInfo("atls-gateway")
    f.size, f.mode = len(content), 0o755
    t.addfile(f, io.BytesIO(content.encode()))
open(out + "/layer.tar.gz", "wb").write(gzip.compress(layer.getvalue(), mtime=0))
json.dump({"architecture": arch, "os": "linux", "config": {}, "rootfs": {"type": "layers",
           "diff_ids": ["sha256:" + hashlib.sha256(layer.getvalue()).hexdigest()]}}, open(out + "/config.json", "w"))
PY
  (cd "$dir" && "$ORAS" push --plain-http --format go-template='{{.digest}}' "$prefix/$1:built" \
    --config config.json:application/vnd.oci.image.config.v1+json layer.tar.gz:application/vnd.oci.image.layer.v1.tar+gzip)
}
attest() { # repository digest [key]
  printf '{"bomFormat":"CycloneDX","specVersion":"1.6","metadata":{"component":{"type":"container","name":"%s","version":"%s"}},"components":[]}\n' \
    "$prefix/$1" "$2" > "$work/sbom.json"
  COSIGN_KEY="$work/${3:-signer}.key" "$here/sign-attest.sh" "$prefix/$1@$2" "$work/sbom.json" "$work/mock.json" >"$work/log" 2>&1 \
    || { cat "$work/log"; exit 1; }
}
rootfs() { # digest   -> the rootfs digest measured from the gateway image
  local dir run=(); dir="$(mktemp -d "$work/layout.XXXXXX")"
  [ "$(id -u)" = 0 ] || run=(sudo -n)
  "$ORAS" copy --from-plain-http --to-oci-layout "$prefix/atls-gateway@$1" "$dir/layout" >/dev/null
  tar -C "$dir/layout" -cf "$dir/image.tar" oci-layout index.json blobs
  "${run[@]}" "$work/attestation-provision" rootfs --image-archive "$dir/image.tar" --digest "$1"
}
zone() { # zone digest rootfs   -> what a measurement commits for the zone: pin, zone file, record
  local config="$work/zones/deployment/attestation/$1.json" records="$work/zones/deployment/train/measurements/trust.facis.cloud/$1"
  mkdir -p "$(dirname "$config")" "$work/zones/deployment/helm/ztd/zones" "$records"
  jq --arg rootfs "$3" '.components[0].rootfs_sha256 = $rootfs' "deployment/attestation/$1.json" > "$config"
  printf 'atlsGateway:\n  values:\n    image:\n      repository: %s\n      digest: %s\n' "$prefix/atls-gateway" "$2" \
    > "$work/zones/deployment/helm/ztd/zones/$1.yaml"
  "$work/attestation-provision" record --zone "$config" --component atls-gateway --image "$prefix/atls-gateway@$2" \
    --identity "spiffe://$1.trust.facis.cloud/gateway" --commit 0000000 > "$records/atls-gateway.json"
}
zones() { local config; for config in deployment/attestation/*.json; do zone "$(basename "$config" .json)" "$1" "$2"; done; }
given() { # digest
  SIGNING_PUBLIC_KEY="$work/signer.pub" IMAGEVERIFY_FLAGS="-insecure-plain-http-registry $REGISTRY" ZONES_ROOT="$work/zones" \
    ATTESTATION_PROVISION="$work/attestation-provision" "$here/given-gateway.sh" "$prefix" "$1"
}

measured="$(image atls-gateway measured)"
attest atls-gateway "$measured"
value="$(rootfs "$measured")"
zones "$measured" "$value"
check "a gateway that is signed, attested, recorded and measured is accepted" given "$measured"
check "and it was measured in every zone" test "$(grep -c 'PASS .*the pinned image measures' "$work/log")" = "$(find deployment/attestation -name '*.json' | wc -l)"
attest atls-gateway "$measured"
check "signed and attested a second time, as the release does, it is still accepted" given "$measured"

for digest in "" latest "${measured#sha256:}" "${measured%?}" "${measured}0" "sha256:$(printf 'A%.0s' {1..64})" "$measured " \
  "$measured"$'\n'"$measured" "\$(touch $work/ran)"; do
  refused "$(printf 'a malformed digest is refused: %q' "$digest")" "is not a digest" given "$digest"
done
check "and nothing in it was run" test ! -e "$work/ran"

# Another image: unrecorded; recorded, but not in the gateway's repository; and copied there with the
# signature and the attestations of its own repository.
other="$(image orce orce)"
attest orce "$other"
refused "another image's digest is refused" "the measurement record of zone-a names $prefix/atls-gateway@$measured, not the given $prefix/atls-gateway@$other" given "$other"
zones "$other" "$value"
refused "another image's digest is refused when the records name it" "is not a signed and attested gateway image" given "$other"
"$ORAS" copy --from-plain-http --to-plain-http "$prefix/orce@$other" "$prefix/atls-gateway:copied" >/dev/null
for kind in sig att; do
  "$ORAS" copy --from-plain-http --to-plain-http "$prefix/orce:${other/:/-}.$kind" "$prefix/atls-gateway:${other/:/-}.$kind" >/dev/null
done
refused "another image copied into the gateway's repository with its signature is refused" "REFUSED .*$other: ADM-UNSIGNED" given "$other"
signature="$("$ORAS" resolve --plain-http "$prefix/atls-gateway:${measured/:/-}.sig")"
zones "$signature" "$value"
refused "the digest of the gateway's own signature is refused" "REFUSED .*$signature: ADM-UNSIGNED" given "$signature"

unsigned="$(image atls-gateway unsigned)"
zones "$unsigned" "$(rootfs "$unsigned")"
refused "an unsigned gateway is refused" "REFUSED .*$unsigned: ADM-UNSIGNED" given "$unsigned"
attest atls-gateway "$unsigned" other
refused "a gateway signed by another key is refused" "REFUSED .*$unsigned: ADM-UNSIGNED" given "$unsigned"
bare="$(image atls-gateway bare)"
zones "$bare" "$(rootfs "$bare")"
"$COSIGN" sign --yes --key "$work/signer.key" --tlog-upload=false --new-bundle-format=false "$prefix/atls-gateway@$bare" >/dev/null 2>&1
refused "a signed gateway without its attestations is refused" "REFUSED .*$bare: ADM-SBOM-MISSING" given "$bare"
arm="$(image atls-gateway arm arm64)"
attest atls-gateway "$arm"
zones "$arm" "$(rootfs "$arm")"
refused "a gateway for another platform is refused" "REFUSED .*$arm: ADM-ARCH-UNSUPPORTED" given "$arm"

# The image is the right one; what this commit says about it is not.
zones "$measured" "$value"
zone zone-b "$unsigned" "$value"
refused "a zone whose record names another image is refused" "the measurement record of zone-b names $prefix/atls-gateway@$unsigned" given "$measured"
zones "$measured" "$value"
rm "$work/zones/deployment/train/measurements/trust.facis.cloud/zone-b/atls-gateway.json"
refused "a zone without a record is refused" "the measurement record of zone-b names no image" given "$measured"
zones "$measured" "$value"
sed -i.bak "s#given-gateway-test/#elsewhere/#" "$work/zones/deployment/train/measurements/trust.facis.cloud/zone-b/atls-gateway.json"
refused "a zone whose record names the same digest in another repository is refused" \
  "the measurement record of zone-b names $REGISTRY/elsewhere/atls-gateway@$measured" given "$measured"
zones "$measured" "$value"
sed -i.bak "s/$measured/$unsigned/" "$work/zones/deployment/helm/ztd/zones/zone-b.yaml"
refused "a zone that pins another image than its record is refused" "FAIL  zone-b: record image" given "$measured"
zones "$measured" "$(rootfs "$unsigned")"
refused "metadata whose rootfs digest is not the image's is refused" "FAIL  zone-a: rootfs_sha256 .the pinned image measures $value" given "$measured"
check "and the run is told that the metadata is not the image's" test "$(grep -c "::error::given-gateway: the metadata this commit gives is not that of $measured" "$work/log")" = 1

# build-push.sh: a stand-in docker that only records what it is asked for.
mkdir -p "$work/bin" "$work/tree/deployment/docker/atls-gateway" "$work/tree/deployment/docker/orce"
touch "$work/tree/deployment/docker/atls-gateway/Dockerfile" "$work/tree/deployment/docker/orce/Dockerfile"
built="sha256:$(printf 'b%.0s' {1..64})"
cat > "$work/bin/docker" <<SH
#!/usr/bin/env bash
echo "\$*" >> "$work/docker.log"
[ "\$1" != inspect ] || { ref="\${*: -1}"; echo "\${ref%:*}@$built"; }
SH
chmod +x "$work/bin/docker"
build_push() { # [gateway digest]
  : > "$work/docker.log"
  (cd "$work/tree" && PATH="$work/bin:$PATH" GITHUB_SHA=0 "$here/build-push.sh" "$prefix" 9.9.9 images.txt "$@")
}
check "a given gateway is released without being built" build_push "$measured"
check "docker builds the other image only" test "$(grep -c '^build' "$work/docker.log") $(grep -c atls-gateway "$work/docker.log")" = "1 0"
check "the list holds the given gateway and the built image" diff "$work/tree/images.txt" \
  <(printf '%s\n' "$prefix/atls-gateway@$measured" "$prefix/orce@$built")
check "the release's tag names the given digest" test "$("$ORAS" resolve --plain-http "$prefix/atls-gateway:9.9.9")" = "$measured"
check "without a digest the gateway is built, as on a push" build_push ""
check "and the list holds the one this run built" grep -qxF "$prefix/atls-gateway@$built" "$work/tree/images.txt"
refused "a digest the registry does not hold stops the run" "$built" build_push "$built"
rm -r "$work/tree/deployment/docker/atls-gateway"
refused "a given gateway that no longer has a place in the list stops the run" "is not in the list" build_push "$measured"

[ "$failures" -eq 0 ] || { echo "$failures case(s) failed"; exit 1; }
echo "every case passed"
