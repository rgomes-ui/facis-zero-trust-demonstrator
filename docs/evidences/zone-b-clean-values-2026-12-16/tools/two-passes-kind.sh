#!/usr/bin/env bash
# Both passes of run.sh on a throwaway kind cluster, with the real Helm and kubectl: the first without the token store's
# hooks, the second with them, and what must be refused.
#
#   two-passes-kind.sh <kubeconfig> <packages> <new output directory>
#
# The cluster is the one that `KEEP=1 redeploy.sh` of ../../m3-releases-redeploy-kind-2026-12-17 leaves behind. It prints
# the kubeconfig; the packages are in `package/` beside it. Only a cluster on this machine's loopback address is used.
#
# run.sh runs from scratch clones of the present commit, in which a kind cluster forces three changes, all committed there:
#   isolated     the hashes of this cluster's packages, and the value that lets ztd-resource serve without its cloud API
#   production   also: this cluster's identity and start revisions in place of zone B's, and a stand-in for the routes,
#                which need zone A. Everything else that run.sh does on zone B is what runs here
#   no-hook      isolated, with one line changed: the normal hooks are expected and --no-hooks is given
# The stand-in admission webhook refuses one real write, once, with the provider's own message.
set -euo pipefail
[ $# -eq 3 ] || { sed -n 2,17p "$0" >&2; exit 64; }
[ ! -e "$3" ] || { echo "$3 exists" >&2; exit 64; }
here=$(cd "$(dirname "$0")/.." && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
record=${here#"$root"/}
[ -z "$(git -C "$root" status --porcelain)" ] || { echo "commit first: the clones hold commits only" >&2; exit 64; }
mkdir -p "$3"; out=$(cd "$3" && pwd -P); chmod 700 "$out"
ground=$(cd "$2" && pwd -P)
cp "$1" "$out/kubeconfig"; chmod 600 "$out/kubeconfig"
export KUBECONFIG=$out/kubeconfig ZTD_CONTEXT=zerotrust-b ZTD_PACKAGES=$out/packages
unset ZTD_ISOLATED ZTD_FIRST_PASS
releases="ztd-resource ztd-participant ztd-connector ztd-guard ztd-token-store ztd-edge"
case $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}') in
  https://127.0.0.1:*) ;;
  *) echo "not a cluster of this machine" >&2; exit 64 ;;
esac
kubectl config rename-context "$(kubectl config current-context)" zerotrust-b > /dev/null
k() { kubectl --context zerotrust-b -n ztd-m3-b "$@"; }
h() { helm --kube-context zerotrust-b -n ztd-m3-b "$@"; }

failures=0 webhook=
: > "$out/verdict.txt"
say() { printf '%s\n' "$1" | tee -a "$out/verdict.txt"; }
pass() { say "PASS  $1"; }
fail() { say "FAIL  $1"; failures=$((failures + 1)); }
judge() { if [ "$1" = yes ]; then pass "$2"; else fail "$2: $3"; fi; }
ended() {
  rc=$?
  for d in "$out"/*/watch; do [ ! -d "$d" ] || touch "$d/stop"; done
  [ -z "$webhook" ] || kill "$webhook" 2> /dev/null || true
  k delete validatingwebhookconfiguration ztd-rehearsal --ignore-not-found > /dev/null 2>&1 || true
  [ "$rc" = 0 ] || { say "FAIL  stopped early, exit $rc"; failures=$((failures + 1)); }
  if [ "$failures" = 0 ]; then say "verdict: all checks passed"; else say "verdict: $failures check(s) failed"; exit 1; fi
}
trap ended EXIT

# ------------------------------------------------------------------------------------------------ ground and clones
say "commit $(git -C "$root" rev-parse HEAD); Helm $(helm version --short); Kubernetes $(kubectl version -o json | jq -r .serverVersion.gitVersion); $(date -u +%FT%TZ)"
mkdir "$out/packages"
for r in $releases; do cp "$ground/$r/"*.tgz "$out/packages/$r.tgz"; done
id=$(kubectl get namespace kube-system -o jsonpath='{.metadata.uid}' | tr -d '\n' | shasum -a 256 | cut -d' ' -f1)
start=$(for r in $releases; do h status "$r" -o json | jq -r .version; done | xargs)
git clone -q -c advice.detachedHead=false "$root" "$out/isolated"
change() { git -C "$1" -c user.name=rehearsal -c user.email=rehearsal@localhost commit -qam "$2"; }
(cd "$out/packages" && shasum -a 256 ./*.tgz | sed 's|\./||') > "$out/isolated/$record/packages.sha256"
python3 - "$out/isolated/$record/values/ztd-resource.values.yaml" << 'PY'
import sys, yaml
values = yaml.safe_load(open(sys.argv[1]))
values.setdefault("env", {})["PROTECTED_RESOURCE_ADAPTER_MODE"] = "sample"
yaml.safe_dump(values, open(sys.argv[1], "w"), sort_keys=False)
PY
change "$out/isolated" "This cluster's packages"
git clone -q -c advice.detachedHead=false "$out/isolated" "$out/production"
git clone -q -c advice.detachedHead=false "$out/isolated" "$out/no-hook"
python3 - "$id" "$start" "$out/production/$record/tools/run.sh" "$out/no-hook/$record/tools/run.sh" << 'PY'
import re, sys
def edit(name, *pairs):
    text = open(name).read()
    for old, new in pairs:
        text, n = re.subn(old, new, text, flags=re.M)
        assert n == 1, (name, old, n)
    open(name, "w").write(text)
identity, start, production, no_hook = sys.argv[1:]
edit(production, (r"^production_id=\w+$", "production_id=" + identity), (r'from="9 6 6 4 12 6"', 'from="%s"' % start))
edit(no_hook, (r'^    \[ "\$normal_hooks" = yes \] \|\| hooks=\(--no-hooks\)$', "    hooks=(--no-hooks)"))
PY
cat > "$out/production/$record/tools/check-routes.sh" << 'SH'
#!/usr/bin/env bash
mkdir -p "$1"; echo "routes: a stand-in, this cluster has no zone A"
SH
change "$out/production" "This cluster in place of zone B"
change "$out/no-hook" "The hooks are expected and not run"
git -C "$out/production" diff HEAD~1 > "$out/production.diff"
git -C "$out/no-hook" diff HEAD~1 > "$out/no-hook.diff"

kubectl create namespace gatekeeper-system --dry-run=client -o yaml | kubectl apply -f - > /dev/null
kubectl apply -f - > /dev/null << 'YAML'
apiVersion: apps/v1
kind: Deployment
metadata: {name: ztd-admission-provider, namespace: gatekeeper-system}
spec:
  replicas: 2
  selector: {matchLabels: {app: provider}}
  template:
    metadata: {labels: {app: provider}}
    spec: {containers: [{name: stand-in, image: "registry.k8s.io/pause:3.10"}]}
---
apiVersion: v1
kind: Service
metadata: {name: ztd-admission-provider, namespace: gatekeeper-system}
spec: {selector: {app: provider}, ports: [{port: 8090}]}
YAML
kubectl -n gatekeeper-system rollout status deploy/ztd-admission-provider --timeout=3m > /dev/null

# run TREE WORK ARGUMENT...: one step of that clone's run.sh; what it prints goes to <work>.out
run() {
  local tree=$1 work=$2; shift 2
  echo "\$ run.sh $*" >> "$out/$work.out"
  ZTD_APPROVED_COMMIT=$(git -C "$out/$tree" rev-parse HEAD) ZTD_WORK=$out/$work "$out/$tree/$record/tools/run.sh" "$@" >> "$out/$work.out" 2>&1
}
watching() { # TREE WORK
  ZTD_APPROVED_COMMIT=$(git -C "$out/$1" rev-parse HEAD) ZTD_WORK=$out/$2 "$out/$1/$record/tools/run.sh" watch > "$out/$2.watch" 2>&1 &
  for _ in $(seq 100); do [ ! -e "$out/$2/watch/state.json" ] || return 0; sleep 0.2; done
  echo "the watch of $2 did not start" >&2; return 1
}
# refused TEXT TREE WORK ARGUMENT...: the step must stop, and say so
refused() {
  local text=$1 work=$3; shift
  if run "$@"; then echo "not refused"; elif grep -qF -- "$text" <<< "$(tail -4 "$out/$work.out")"; then echo yes; else tail -3 "$out/$work.out" | paste -sd' ' -; fi
}
last_run() { h status ztd-token-store -o json | jq -r '[.version, (.hooks[] | select(.name == "ztd-token-store-migrate") | .last_run.phase // "none" | if . == "" then "none" else . end)] | join(" ")'; }
schema_uids() { k get serviceaccount,networkpolicy ztd-token-store-schema -o json | jq -r '[.items[].metadata.uid] | sort | join(" ")'; }
new_uids() { # BEFORE: two UIDs, neither of them in BEFORE
  local now; now=$(schema_uids)
  [ "$(wc -w <<< "$now")" -eq 2 ] && [ "$(wc -w <<< "$1")" -eq 2 ] && ! grep -qwF -e "${now% *}" -e "${now#* }" <<< "$1"
}
hook_pods() { jq -r '[.events[] | select(.owners == ["Job ztd-token-store-migrate"]) | .uid] | unique | length' "$out/$1/watch/state.json"; }
other_pods() { jq -r '[.events[] | select(.owners != ["Job ztd-token-store-migrate"]) | .name] | unique | length' "$out/$1/watch/state.json"; }
all_six() { # TREE WORK: before, the six upgrades, end
  run "$1" "$2" before || return 1
  for r in $releases; do run "$1" "$2" upgrade "$r" || return 1; done
  run "$1" "$2" end
}

# ------------------------------------------------------------------------------------------------ the two passes
say "== first pass, as on zone B: from revisions $start, no ZTD_FIRST_PASS"
schema=$(schema_uids) began=$SECONDS
watching production first
if all_six production first; then pass "first pass: six releases upgraded and verified, $((SECONDS - began)) s"; else fail "first pass: $(tail -3 "$out/first.out" | paste -sd' ' -)"; exit 1; fi
judge "$([ "$(grep -c 'UPGRADE ztd-token-store .*--no-hooks$' "$out/first/run.log")" = 1 ] && [ "$(grep -c -- 'UPGRADE .*--no-hooks' "$out/first/run.log")" = 1 ] && echo yes)" \
  "first pass: --no-hooks for the token store, and for no other" "$(grep UPGRADE "$out/first/run.log")"
judge "$([ "$(last_run | cut -d' ' -f2)" = none ] && [ "$(hook_pods first)" = 0 ] && [ "$(schema_uids)" = "$schema" ] && echo yes)" \
  "first pass: Helm records no run of the migration hook, no pod of it was seen, the two schema objects keep their UIDs" "$(last_run), $(hook_pods first) pods"

say "== second pass: what is refused before anything is written"
after=$(for r in $releases; do cat "$out/first/done-$r"; done | xargs)
for c in running other-cluster unverified other-values other-revision second unknown; do cp -R "$out/first" "$out/as-$c"; done
rm "$out/as-running/watch/stop" "$out/as-unverified/done-ztd-edge"
echo 0000 > "$out/as-other-cluster/cluster"
echo 99 > "$out/as-other-revision/done-ztd-guard"
# The commit before this cluster's packages and values: the clone holds it, and it deployed something else
echo "$(git -C "$out/production" rev-parse HEAD~2) 0" > "$out/as-other-values/before-passed"
echo yes > "$out/as-second/normal-hooks"
rm "$out/as-unknown/normal-hooks"
try() { # NAME TEXT TREE FIRST-PASS: `before` of a run of its own
  ( if [ -n "$4" ]; then export ZTD_FIRST_PASS=$4; fi
    [ "$3" = production ] || export ZTD_ISOLATED=1
    [ "$3" != production ] || watching "$3" "no-$1"
    refused "$2" "$3" "no-$1" before > "$out/no-$1.answer"
    [ ! -d "$out/no-$1/watch" ] || touch "$out/no-$1/watch/stop" ) &
  tries="$tries $!"
}
tries=
try none "revisions $after, approved for $start" production ""
try itself "ZTD_FIRST_PASS is this ZTD_WORK" production "$out/no-itself"
try running "the first pass did not end" production "$out/as-running"
try other-cluster "the first pass did not run on this cluster" production "$out/as-other-cluster"
try unverified "the first pass did not verify ztd-edge" production "$out/as-unverified"
try other-values "the first pass deployed other packages or values" production "$out/as-other-values"
try other-revision "approved for $(echo "$after" | awk '{$4 = 99; print}')" production "$out/as-other-revision"
try second "ZTD_FIRST_PASS is itself a second pass" production "$out/as-second"
try unknown "ZTD_FIRST_PASS does not say which pass it was" production "$out/as-unknown"
try isolated "this is not zone B: ZTD_FIRST_PASS is refused" isolated "$out/first"
for p in $tries; do wait "$p" || true; done
for c in none itself running other-cluster unverified other-values other-revision second unknown isolated; do
  judge "$(cat "$out/no-$c.answer")" "refused, first pass '$c': $(grep -h '^STOP' "$out/no-$c.out" | tail -1)" "$(cat "$out/no-$c.answer")"
done
judge "$([ "$(for r in $releases; do h status "$r" -o json | jq -r .version; done | xargs)" = "$after" ] && echo yes)" "the ten refusals wrote no revision" "revisions moved"

say "== second pass: from revisions $after, with ZTD_FIRST_PASS"
began=$SECONDS
export ZTD_FIRST_PASS=$out/first
watching production second
nothing_says() { # STEP...: of the second pass, without the variable and without the file
  unset ZTD_FIRST_PASS
  mv "$out/second/normal-hooks" "$out/normal-hooks.away"
  refused "which says for which pass, is gone" production second "$@"
  mv "$out/normal-hooks.away" "$out/second/normal-hooks"
}
second() {
  run production second before || return 1
  for r in $releases; do
    if [ "$r" = ztd-token-store ]; then
      unset ZTD_FIRST_PASS
      answer=$(refused "'before' passed for the other pass" production second upgrade "$r")
      judge "$answer" "refused, ZTD_FIRST_PASS forgotten for the token store: it would have run with --no-hooks" "$answer"
      export ZTD_FIRST_PASS=$out/first
      answer=$(nothing_says upgrade "$r")
      judge "$answer" "refused, the same with the file normal-hooks gone too: nothing says any more that this is the second pass" "$answer"
    fi
    run production second upgrade "$r" || return 1
  done
  answer=$(nothing_says end)
  judge "$answer" "refused, 'end' in the same state" "$answer"
  run production second end
}
last_line() { grep -F 'PASS end: the token store was upgraded ' "$out/$1/run.log" | tail -1; }
if second; then pass "second pass: six releases upgraded and verified, $((SECONDS - began)) s"; else fail "second pass: $(tail -3 "$out/second.out" | paste -sd' ' -)"; exit 1; fi
unset ZTD_FIRST_PASS
judge "$([[ $(last_line first) == *"upgraded with --no-hooks;"* && $(last_line second) == *"with the normal hooks, and its migration hook is proven;"* ]] && echo yes)" \
  "'end' says which pass it was, in both" "$(last_line first) / $(last_line second)"
judge "$([ "$(grep -c 'UPGRADE ztd-' "$out/second/run.log")" = 6 ] && ! grep -q 'UPGRADE .*--no-hooks' "$out/second/run.log" && echo yes)" "second pass: six upgrades, none with --no-hooks" "$(grep UPGRADE "$out/second/run.log")"
judge "$([ "$(last_run)" = "$(cat "$out/second/done-ztd-token-store") Succeeded" ] && [ "$(hook_pods second)" = 1 ] && [ "$(other_pods second)" = 0 ] && new_uids "$schema" && echo yes)" \
  "second pass: $(grep -m1 '^migration hook: ' "$out/second/run.log"); no other pod was born or gone; the two schema objects are new" "$(last_run), $(hook_pods second) pods, $(other_pods second) others"
judge "$(cmp -s "$out/second/migrate-status-ready.json" "$out/second/migrate-status-after.json" && echo yes)" "second pass: migrate status answers the same before and after the hook, byte for byte" "it differs"
if python3 "$here/tools/compare-snapshots.py" --hooks-ran "$out/first/snapshot-before.jsonl" "$out/second/snapshot-end.jsonl" > "$out/both.txt"; then
  pass "both passes: $(grep '^objects ' "$out/both.txt"); none added, lost, recreated or changed but the hook's own two"
else fail "both passes: $(grep '^FAIL' "$out/both.txt" | head -3 | paste -sd' ' -)"; fi

# ------------------------------------------------------------------------------------------------ the token store alone
# The steps below need only the token store. The four releases that come before it are marked as done by this run.
export ZTD_ISOLATED=1
alone() { # TREE WORK
  watching "$1" "$2" && run "$1" "$2" before || return 1
  for r in ztd-resource ztd-participant ztd-connector ztd-guard; do cp "$out/$2/expected-$r" "$out/$2/done-$r"; done
}

say "== control: the hooks are expected and do not run"
alone no-hook control
answer=$(refused "the migration hook is not proven" no-hook control upgrade ztd-token-store)
judge "$answer" "control: $(grep '^the migration hook: ' "$out/control/run.log")" "$answer"
judge "$([ ! -e "$out/control/done-ztd-token-store" ] && python3 "$here/tools/compare-snapshots.py" --hooks-ran "$out/control/snapshot-before.jsonl" "$out/control/snapshot-ztd-token-store.jsonl" > /dev/null && echo yes)" \
  "control: the snapshots before and after that upgrade do pass, and the release was not accepted" "$(ls "$out/control")"

say "== a label added by hand to the schema ServiceAccount: the hook would remove it"
k label serviceaccount ztd-token-store-schema rehearsal=added > /dev/null
watching isolated label
answer=$(refused "a schema object drifted" isolated label before)
k label serviceaccount ztd-token-store-schema rehearsal- > /dev/null
judge "$answer" "before: $(grep '^live holds more' "$out/label/run.log")" "$answer"

address=$(docker network inspect kind -f '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' | grep -v : | head -1)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=stand-in -addext "subjectAltName=IP:$address" -keyout "$out/webhook.key" -out "$out/webhook.crt" 2> /dev/null
cat > "$out/webhook.py" << 'PY'
# Refuses, once, the write named in <dir>/refuse ("UPDATE Deployment" or "CREATE Job"); a dry run always passes.
import http.server, json, os, ssl, sys
folder, address = sys.argv[1:]
class Review(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        asked = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["request"]
        what, refuse = "%s %s" % (asked["operation"], asked["kind"]["kind"]), False
        if asked["name"].startswith("ztd-token-store") and not asked.get("dryRun") and os.path.exists(folder + "/refuse"):
            refuse = open(folder + "/refuse").read().strip() == what
        if refuse:
            os.remove(folder + "/refuse")
        print(what, asked["name"], "dry run" if asked.get("dryRun") else "real", "refused" if refuse else "allowed", flush=True)
        answer = {"uid": asked["uid"], "allowed": not refuse}
        if refuse:
            answer["status"] = {"code": 403, "message": "[ztd-verified-images] ADM-PROVIDER-DOWN: verification did not finish within 1s"}
        body = json.dumps({"apiVersion": "admission.k8s.io/v1", "kind": "AdmissionReview", "response": answer}).encode()
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *_): pass
server = http.server.ThreadingHTTPServer((address, 9443), Review)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); tls.load_cert_chain(folder + "/webhook.crt", folder + "/webhook.key")
server.socket = tls.wrap_socket(server.socket, server_side=True)
server.serve_forever()
PY
python3 "$out/webhook.py" "$out" "$address" > "$out/webhook.log" 2>&1 &
webhook=$!
kubectl apply -f - > /dev/null << YAML
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: ztd-rehearsal}
webhooks:
  - name: validation.gatekeeper.sh
    admissionReviewVersions: [v1]
    sideEffects: None
    failurePolicy: Ignore
    timeoutSeconds: 5
    clientConfig: {url: "https://$address:9443/", caBundle: $(base64 < "$out/webhook.crt" | tr -d '\n')}
    namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: ztd-m3-b}}
    rules:
      - {apiGroups: [apps], apiVersions: [v1], resources: [deployments], operations: [UPDATE]}
      - {apiGroups: [batch], apiVersions: [v1], resources: [jobs], operations: [CREATE]}
YAML

of_the_hook=app.kubernetes.io/name=ztd-token-store,app.kubernetes.io/component=schema
# A finalizer keeps the hook's next pod for a while after its Job is deleted, as a slow garbage collector would.
slow_pod() {
  local pod=
  until [ -n "$pod" ]; do pod=$(k get pods -l "$of_the_hook" -o name); sleep 0.3; done
  k patch "$pod" --type=json -p '[{"op":"add","path":"/metadata/finalizers/-","value":"rehearsal.invalid/slow"}]' > "$out/slow-pod.txt" 2>&1
  sleep 30
  k get "$pod" -o json | jq '.metadata.finalizers -= ["rehearsal.invalid/slow"] | {metadata: {finalizers: .metadata.finalizers}}' > "$out/slow-pod.json"
  k patch "$pod" --type=merge --patch-file "$out/slow-pod.json" >> "$out/slow-pod.txt" 2>&1
}

# repeated NAME WRITE PODS: the provider times out once, on that write; `check` allows the repeat and the repeat passes
repeated() {
  say "== the admission provider times out once, on: $2"
  alone isolated "$1" || { fail "$1: before: $(tail -3 "$out/$1.out" | paste -sd' ' -)"; return; }
  echo "$2" > "$out/refuse"
  [ "$3" != 2 ] || { slow_pod & }
  answer=$(refused "the upgrade failed; next: check ztd-token-store" isolated "$1" upgrade ztd-token-store)
  judge "$answer" "upgrade stopped: $(h history ztd-token-store -o json | jq -r '.[-1].description' | tr '\n' ' ' | cut -c1-400)" "$answer"
  if [ "$3" = 2 ]; then
    left=$(k get jobs,pods -l "$of_the_hook" -o name | paste -sd' ' -)
    judge "$(grep -qE '^pod/ztd-token-store-migrate-[a-z0-9]+$' <<< "$left" && echo yes)" "the Job is gone and its finished pod is not yet, when 'check' begins: $left" "${left:-nothing left}"
  fi
  answer=$(refused "one 'repeat' is possible" isolated "$1" check ztd-token-store)
  judge "$answer" "check: the live objects are unchanged, one repeat is possible" "$answer"
  if run isolated "$1" repeat ztd-token-store; then pass "repeat: $(grep -m1 '^migration hook: ' "$out/$1/run.log")"; else fail "repeat: $(tail -3 "$out/$1.out" | paste -sd' ' -)"; fi
  judge "$([ "$(hook_pods "$1")" = "$3" ] && [ "$(last_run)" = "$(cat "$out/$1/expected-ztd-token-store") Succeeded" ] && echo yes)" "the hook's pods in both tries: $3" "$(hook_pods "$1"), $(last_run)"
}
repeated refused-deployment "UPDATE Deployment" 2
repeated refused-job "CREATE Job" 1
