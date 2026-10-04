#!/bin/zsh
# verify.sh [component]  Recomputes the sha256 of every output named in the manifest(s); exit 1 on any missing
# or changed file, exit 2 when a manifest is absent. Prints one line per component.
source "$(dirname "$0")/common.sh"
cd "$NATIVE_ROOT"
rc=0
for manifest in Native/manifests/${1:-*}.json; do
  [[ -f "$manifest" ]] || { echo "verify: no manifest for ${1:-any component}" >&2; exit 2; }
  python3 - "$manifest" <<'PY' || rc=1
import hashlib, json, os, sys
def _sha256(fh):  # hashlib.file_digest needs Python 3.11; Xcode's python3 is 3.9
    h = hashlib.sha256()
    for chunk in iter(lambda: fh.read(1 << 20), b""):
        h.update(chunk)
    return h
m = json.load(open(sys.argv[1]))
bad = []
# Resolve bundled script hashes back to their original relative paths before verifying the contents.
scripts = {}
if m["component"] == "rgss-assets":
    for folder in ("Assets.bundle/Preload", "Assets.bundle/Postload"):
        directory = os.path.join(m["artefact"], folder)
        if os.path.isdir(directory):
            for name in os.listdir(directory):
                rel = os.path.join(folder, name)
                scripts["script:" + hashlib.sha256(rel.encode()).hexdigest()] = rel
for rel, want in m["outputs"].items():
    rel = scripts.get(rel, rel)
    p = os.path.join(m["artefact"], rel)
    if not os.path.exists(p):
        bad.append(f"missing {rel}"); continue
    with open(p, "rb") as fh:
        if _sha256(fh).hexdigest() != want:
            bad.append(f"changed {rel}")
if bad:
    print(f"verify {m['component']}: FAILED " + "; ".join(bad[:5]))
    sys.exit(1)
print(f"verify {m['component']}: OK ({len(m['outputs'])} outputs, built {m['built_at']})")
PY
done
exit $rc
