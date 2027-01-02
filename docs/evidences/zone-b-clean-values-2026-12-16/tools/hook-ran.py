# hook-ran.py <watch state before the upgrade> <watch state now> <helm status json> <revision> <image>: did the token
# store's migration hook run in this revision? PASS needs two sources that do not know of each other: Helm's own record of
# the hook in that revision, and the watch of the pods, which saw, since the upgrade began, exactly one pod of the hook's
# Job, with the image that serves, leave with 0.
import json
import sys

JOB = "ztd-token-store-migrate"
with open(sys.argv[1]) as f:
    earlier = {e["uid"] for e in json.load(f)["events"]}
with open(sys.argv[2]) as f:
    events = json.load(f)["events"]
with open(sys.argv[3]) as f:
    release = json.load(f)
revision, image = int(sys.argv[4]), sys.argv[5]


def refuse(why):
    sys.exit("the migration hook: " + why)


if release.get("version") != revision:
    refuse("the release is at revision %s, not %d" % (release.get("version"), revision))
runs = [h.get("last_run") or {} for h in release.get("hooks") or [] if h.get("name") == JOB]
if len(runs) != 1:
    refuse("Helm records %d of it" % len(runs))
if runs[0].get("phase") != "Succeeded":
    refuse("Helm did not run it to success in revision %d: %s" % (revision, runs[0].get("phase") or "no run recorded"))
seen = [e for e in events if e["owners"] == ["Job " + JOB] and e["uid"] not in earlier]
pods = sorted({"%s %s" % (e["name"], e["uid"]) for e in seen})
if len(pods) != 1:
    refuse("the watch saw %d pods of it, not 1" % len(pods))
images = sorted({str(e.get("image")) for e in seen})
if images != [image]:
    refuse("its pod ran %s, not the image that serves" % ", ".join(images))
exits = sorted({e["exit"] for e in seen if e.get("exit") is not None})
if exits != [0]:
    refuse("its pod was not seen to leave with 0: %s" % (exits or "no exit code"))
print("migration hook: ran once in revision %d, pod %s, exit 0, with the image that serves" % (revision, pods[0]))
