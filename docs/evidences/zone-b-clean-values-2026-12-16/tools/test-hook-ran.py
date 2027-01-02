# test-hook-ran.py : no cluster. What hook-ran.py says when the migration hook ran, and of every way in which it did not.
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
IMAGE, OTHER = "registry/token-store@sha256:1", "registry/token-store@sha256:2"
JOB = "ztd-token-store-migrate"


def pod(uid="uid-1", code=0, image=IMAGE, owner="Job " + JOB):
    seen = {"name": "pod-" + uid, "uid": uid, "owners": [owner], "image": image}
    return [dict(seen, type="ADDED", exit=None), dict(seen, type="MODIFIED", exit=code), dict(seen, type="DELETED", exit=code)]


def helm(version=14, phase="Succeeded", jobs=1):
    run = {"started_at": "2027-01-01T00:00:00Z", "completed_at": "2027-01-01T00:00:09Z", "phase": phase}
    others = [{"name": "ztd-token-store-schema", "kind": "ServiceAccount", "last_run": run}, {"name": "ztd-token-store-drop", "kind": "Job", "last_run": {}}]
    return {"name": "ztd-token-store", "version": version, "hooks": others + [{"name": JOB, "kind": "Job", "last_run": run}] * jobs}


NEVER = helm()
NEVER["hooks"][-1] = {"name": JOB, "kind": "Job", "last_run": {"phase": ""}}
NO_RECORD = helm()
del NO_RECORD["hooks"][-1]["last_run"]
RAN = "migration hook: ran once in revision 14, pod pod-uid-1 uid-1, exit 0, with the image that serves"
# what it shows, the events before the upgrade, those since, Helm's record, the answer
CASES = [(name, [], events, release, want) for name, events, release, want in [
    ("the hook ran", pod(), helm(), RAN),
    ("another release's pod came and went too: the gate's to refuse", pod() + pod("uid-9", owner="Job other"), helm(), RAN),
    ("it did not run: --no-hooks", [], NEVER, "Helm did not run it to success in revision 14: no run recorded"),
    ("Helm keeps no record of a run", pod(), NO_RECORD, "Helm did not run it to success in revision 14: no run recorded"),
    ("Helm says that it ran, and no pod was seen", [], helm(), "the watch saw 0 pods of it, not 1"),
    ("a pod was seen, and Helm says that it failed", pod(code=1), helm(phase="Failed"), "Helm did not run it to success in revision 14: Failed"),
    ("its pod left with 1", pod(code=1), helm(), "its pod was not seen to leave with 0: [1]"),
    ("its pod was not seen to end", pod()[:1], helm(), "its pod was not seen to leave with 0: no exit code"),
    ("two pods, the second left with 0", pod(code=1) + pod("uid-2"), helm(), "the watch saw 2 pods of it, not 1"),
    ("its pod ran another image", pod(image=OTHER), helm(), "its pod ran %s, not the image that serves" % OTHER),
    ("its pod's image is not known", pod(image=None), helm(), "its pod ran None, not the image that serves"),
    ("the record is another revision's", pod(), helm(version=13), "the release is at revision 13, not 14"),
    ("the release has no such hook", pod(), helm(jobs=0), "Helm records 0 of it"),
]] + [
    ("a repeat: it ran in the failed upgrade too", pod("uid-0"), pod(), helm(), RAN),
    ("a repeat: it ran only in the failed upgrade", pod("uid-0"), [], helm(), "the watch saw 0 pods of it, not 1"),
]
wrong = 0
for name, before, events, release, want in CASES:
    with tempfile.TemporaryDirectory() as folder:
        for part, held in (("before", {"events": before}), ("state", {"events": before + events}), ("release", release)):
            with open("%s/%s" % (folder, part), "w") as f:
                json.dump(held, f)
        run = subprocess.run([sys.executable, HERE + "/hook-ran.py", folder + "/before", folder + "/state", folder + "/release", "14", IMAGE],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True)
    passes = want == RAN
    good = run.returncode == (0 if passes else 1) and (run.stdout.strip() if passes else run.stderr.strip()) == (want if passes else "the migration hook: " + want)
    wrong += not good
    print("%-64s %s%s" % (name, "PASS" if run.returncode == 0 else "refused: " + run.stderr.strip()[len("the migration hook: "):], "" if good else "   WRONG, expected " + want))
print("RESULT:", "%d wrong" % wrong if wrong else "PASS, %d cases" % len(CASES))
sys.exit(bool(wrong))
