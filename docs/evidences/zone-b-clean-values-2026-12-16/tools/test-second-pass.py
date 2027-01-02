# test-second-pass.py : no cluster. Which pass is this, and is that the first one? The functions `cluster` and `first_pass`
# of run.sh, as they are there, with a kubectl and a git that answer from here. Then what check-hooks.py says of the two
# objects that the normal hooks make again. That the steps do call them is for two-passes-kind.sh, which runs the steps.
import copy
import hashlib
import json
import os
import subprocess
import sys
import tempfile

import yaml

HERE = os.path.dirname(os.path.abspath(__file__))
ZONE = hashlib.sha256(b"zone-b").hexdigest()
SCRIPT = r"""
set -euo pipefail
eval "$(sed -n -e '/^stop() /p' -e '/^releases=/p' -e '/^cluster() {/,/^}/p' -e '/^first_pass() {/,/^}/p' "$RUN")"
kubectl() { printf zone-b; }
git() { echo "the same packages and values"; }
here=. context=zerotrust-b approved=commit production_id=$ZONE work=$WORK first=$FIRST
cluster
if [ "$STEP" = before ] && [ -n "$first" ]; then first_pass; echo "second pass, from $from"; else echo "normal hooks: $normal_hooks"; fi
"""
RELEASES = "ztd-resource ztd-participant ztd-connector ztd-guard ztd-token-store ztd-edge".split()
PASSED = {"cluster": ZONE, "stored": "", "before-passed": "commit 0"}
FIRST = dict(PASSED, **{"normal-hooks": "no", "watch/stop": ""}, **{"done-" + r: str(n) for n, r in enumerate(RELEASES, 10)})
GONE = "'before' ran here and its file normal-hooks, which says for which pass, is gone or empty: the run ends here"
OTHER = "'before' passed for the other pass: ZTD_FIRST_PASS was set or unset since"


def without(held, *names):
    return {k: v for k, v in held.items() if k not in names}


def folder(path, held):
    for name, text in held.items():
        os.makedirs(os.path.dirname(os.path.join(path, name)), exist_ok=True)
        with open(os.path.join(path, name), "w") as f:
            f.write(text and text + "\n")


# what it shows, the step, this run's files, the first pass's files when ZTD_FIRST_PASS is set, the answer
PASSES = [
    ("before, no ZTD_FIRST_PASS: a first pass", "before", {}, None, "normal hooks: no"),
    ("before, with the first pass", "before", {}, FIRST, "second pass, from 10 11 12 13 14 15"),
    ("a step of the first pass", "upgrade", dict(PASSED, **{"normal-hooks": "no"}), None, "normal hooks: no"),
    ("a step of the second pass", "upgrade", dict(PASSED, **{"normal-hooks": "yes"}), FIRST, "normal hooks: yes"),
    ("the first pass, ZTD_FIRST_PASS set since", "upgrade", dict(PASSED, **{"normal-hooks": "no"}), FIRST, OTHER),
    ("the second pass, ZTD_FIRST_PASS unset since", "upgrade", dict(PASSED, **{"normal-hooks": "yes"}), None, OTHER),
    ("the file is gone, and ZTD_FIRST_PASS is unset", "upgrade", PASSED, None, GONE),
    ("the file is gone, and ZTD_FIRST_PASS is set", "upgrade", PASSED, FIRST, GONE),
    ("the file is gone, and so is before-passed", "end", without(PASSED, "before-passed"), None, GONE),
    ("the file is gone, and so is the directory stored", "end", without(PASSED, "stored"), None, GONE),
    ("the file is empty", "upgrade", dict(PASSED, **{"normal-hooks": ""}), None, GONE),
    ("the first pass is a second", "before", {}, dict(FIRST, **{"normal-hooks": "yes"}), "ZTD_FIRST_PASS is itself a second pass"),
    ("the first pass has no such file", "before", {}, without(FIRST, "normal-hooks"), "ZTD_FIRST_PASS does not say which pass it was: its file normal-hooks is gone or empty"),
    ("the first pass did not end", "before", {}, without(FIRST, "watch/stop"), "the first pass did not end"),
]


def hook(kind, name, events, **fields):
    return dict({"apiVersion": "v1", "kind": kind, "metadata": {"name": name, "labels": {"a": "b"}, "annotations": {"helm.sh/hook": events}}}, **fields)


JOB = {"template": {"spec": {"containers": [{"image": "registry/token-store@sha256:1"}]}}}
HOOKS = [
    hook("NetworkPolicy", "ztd-token-store-schema", "pre-install,pre-upgrade,pre-delete", spec={"policyTypes": ["Egress"]}),
    hook("ServiceAccount", "ztd-token-store-schema", "pre-install,pre-upgrade"),
    hook("Job", "ztd-token-store-migrate", "pre-install,pre-upgrade", spec=JOB),
    hook("Job", "ztd-token-store-drop", "pre-delete", spec=JOB),
]
MORE = "live holds more than the recorded hook, and the hook would remove it: ['ServiceAccount /%s']"
SAME = "schema ServiceAccount and NetworkPolicy: as recorded"
# what was done to the live ServiceAccount, the answer before a second pass
OBJECTS = [
    ("nothing but what the server sets", {"uid": "1", "managedFields": [{}], "creationTimestamp": "x"}, SAME),
    ("no finalizers, said with an empty list", {"finalizers": []}, SAME),
    ("a label added by hand", {"labels": {"a": "b", "c": "d"}}, MORE % "labels"),
    ("an owner added", {"ownerReferences": [{"kind": "Deployment", "name": "x", "uid": "1"}]}, MORE % "ownerReferences"),
    ("a finalizer added", {"finalizers": ["example.org/keep"]}, MORE % "finalizers"),
]


def answer(command, **more):
    run = subprocess.run(command, env=dict(os.environ, **more), stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    return (run.stdout if run.returncode == 0 else run.stderr).strip().split("STOP: ")[-1], run.returncode


wrong = 0


def judge(name, got, code, want, passes):
    global wrong
    good = got == want and (code == 0) == passes
    wrong += not good
    print("%-48s %s%s" % (name, ("" if code == 0 else "refused: ") + got, "" if good else "   WRONG, expected " + want))


with tempfile.TemporaryDirectory() as top:
    for n, (name, step, held, first, want) in enumerate(PASSES):
        work, one = "%s/%d/work" % (top, n), "%s/%d/first" % (top, n)
        os.makedirs(work)
        folder(work, held)
        folder(one, first or {})
        got, code = answer(["bash", "-c", SCRIPT], RUN=HERE + "/run.sh", ZONE=ZONE, WORK=work, FIRST=one if first else "", STEP=step, ZTD_ISOLATED="")
        judge(name, got, code, want, want.startswith(("normal hooks", "second pass")))
    with open(top + "/hooks.yaml", "w") as f:
        yaml.safe_dump_all(HOOKS, f)
    for name, metadata, want in OBJECTS:
        live = copy.deepcopy(HOOKS[:2])
        live[1]["metadata"].update(metadata)
        with open(top + "/live.json", "w") as f:
            json.dump({"items": live}, f)
        got, code = answer([sys.executable, HERE + "/check-hooks.py", top + "/hooks.yaml", top + "/live.json", "--recreated"])
        judge(name, got, code, want, want == SAME)
print("RESULT:", "%d wrong" % wrong if wrong else "PASS, %d cases" % (len(PASSES) + len(OBJECTS)))
sys.exit(bool(wrong))
