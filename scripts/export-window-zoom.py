"""Print the reusable SwiftUI source at this checkout's exact Git revision."""
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
def git(*args):
    return subprocess.check_output(["git", *args], cwd=root, text=True)

revision = git("rev-parse", "HEAD").strip()
swift = "OBScene/WindowZoom.swift"
if git("diff", "HEAD", "--", swift, "LICENSE", "scripts/export-window-zoom.py"):
    raise SystemExit("Commit the original zoom source before exporting.")
print("// Generated. Edit the original at https://github.com/EthanSK/OBScene/blob/" + revision + "/" + swift)
print("// Reproduce in that checkout with python3 scripts/export-window-zoom.py")
for line in git("show", revision + ":LICENSE").splitlines():
    print(("// " + line).rstrip())
print(git("show", revision + ":" + swift), end="")
