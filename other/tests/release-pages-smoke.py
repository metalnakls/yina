#!/usr/bin/env python3
"""Exercise the release clock and Pages staging locally. No remote writes or fetching."""
from datetime import datetime
from pathlib import Path
import subprocess
import tempfile
from zoneinfo import ZoneInfo

repo = Path(__file__).resolve().parents[2]
def output(*args):
    return subprocess.check_output(args, cwd=repo, text=True).strip()

moscow = ZoneInfo("Europe/Moscow")
for start, expected in [
    ("01:59:31", "02:00"), ("02:00:00", "02:02"), ("02:29:01", "02:32"),
    ("02:49:59", "02:52"), ("02:59:00", "03:02"), ("00:59:01", "01:00"),
    ("10:59:55", "11:02"), ("20:59:59", "21:02"), ("23:59:00", "00:00")
]:
    moment = datetime.fromisoformat("2026-01-01T" + start).replace(tzinfo=moscow)
    timestamp = output("bash", "-c", 'source other/even-git-time.sh; next_even_git_timestamp "$1"',
                       "clock", str(int(moment.timestamp())))
    epoch, offset = timestamp.split()
    actual = datetime.fromtimestamp(int(epoch), moscow)
    assert actual > moment and actual.strftime("%H:%M:%S") == expected + ":00" and offset == "+0300"
print("PASS: future Moscow commit timestamps, skipped minutes and hour boundaries")

def state():
    index = Path(output("git", "rev-parse", "--path-format=absolute", "--git-path", "index"))
    return (output("git", "rev-parse", "HEAD", "yina/gh-pages"), index.read_bytes(),
            output("git", "worktree", "list", "--porcelain"))

with tempfile.TemporaryDirectory(prefix="yina-pages-test-") as directory:
    subprocess.run(["tmutil", "addexclusion", directory], check=True)
    assert "[Excluded]" in output("tmutil", "isexcluded", directory)
    feed = Path(directory) / "appcast.xml"
    before = state()
    def stage():
        report = output("other/publish_appcast.sh", "--dry-run", str(feed), directory, "yina")
        assert list(Path(directory).iterdir()) == [feed]
        assert state() == before
        return set(report.splitlines())
    feed.write_bytes(subprocess.check_output(["git", "show", "yina/gh-pages:appcast.xml"], cwd=repo))
    baseline = stage()
    feed.write_text("<rss><channel><title>Generated update</title></channel></rss>\n")
    assert stage() == baseline.union({"M\tappcast-beta.xml", "M\tappcast.xml"})
print("PASS: only feed paths changed, HEAD, worktrees, Pages ref and working index preserved")
