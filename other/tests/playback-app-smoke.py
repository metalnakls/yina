#!/usr/bin/env python3
"""Opt-in real app test. Opens isolated windows, never controls an existing player."""
from pathlib import Path
import json
import os
import socket
import subprocess
import tempfile
import time

if os.environ.get("YINA_RUN_APP_SMOKE") != "1":
    raise SystemExit("Obtain permission for visible windows first, then set YINA_RUN_APP_SMOKE=1")
repo = Path(__file__).resolve().parents[2]
app = Path(os.environ.get("YINA_TEST_APP", "/Applications/yina.app"))
build = repo / "build"
if not subprocess.check_output(["tmutil", "isexcluded", build], text=True).startswith("[Excluded]"):
    raise SystemExit("Use the existing excluded build directory")

with tempfile.TemporaryDirectory(dir=build, prefix="live-") as directory:
    tmp = Path(directory)
    watch = tmp / "watch"
    watch.mkdir()
    media = tmp / "episode.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=45",
                    "-an", "-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", media], check=True)
    helper = tmp / "child"
    source = tmp / "main.swift"
    source.write_text("""
import AppKit
let pid = pid_t(CommandLine.arguments[1])!
guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "tsmc.yina" else { exit(2) }
if CommandLine.arguments[2] == "quit" { exit(app.terminate() ? 0 : 1) }
let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
for row in windows where (row[kCGWindowOwnerPID as String] as? Int32) == pid {
  if let bounds = row[kCGWindowBounds as String] as? [String:NSNumber],
     let w = bounds["Width"], let h = bounds["Height"], w.intValue > 100 && h.intValue > 60 {
    print(row[kCGWindowLayer as String] ?? 0, w.intValue, h.intValue)
  }
}
""")
    subprocess.run(["xcrun", "swiftc", "-module-cache-path", build / "ModuleCache.noindex", source, "-o", helper], check=True)

    def play(pip):
        sock = tmp / ("pip.sock" if pip else "normal.sock")
        start = time.monotonic()
        args = [app / "Contents/MacOS/yina", "--clean-start", "--mpv-input-ipc-server=" + str(sock),
                "--mpv-watch-later-directory=" + str(watch), "--mpv-resume-playback=yes",
                "--mpv-save-position-on-quit=yes", "--mpv-ao=null"]
        if pip:
            args.append("--pip")
        child = subprocess.Popen([*args, media], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                 env={**os.environ, "TMPDIR": str(tmp)})
        try:
            while not sock.exists() and child.poll() is None and time.monotonic() - start < 30:
                time.sleep(.025)
            with socket.socket(socket.AF_UNIX) as conn:
                conn.settimeout(8)
                conn.connect(str(sock))
                stream = conn.makefile("rb")
                seq = 0

                def command(*args):
                    nonlocal seq
                    seq += 1
                    conn.sendall((json.dumps(dict(command=args, request_id=seq)) + "\n").encode())
                    while True:
                        row = json.loads(stream.readline())
                        if row.get("request_id") == seq:
                            return row.get("data")

                def get(name):
                    return command("get_property", name)

                def wait_position(target):
                    deadline = time.monotonic() + 25
                    while time.monotonic() < deadline:
                        pos = get("time-pos")
                        if pos is not None and pos >= target and not get("seeking") and get("vo-configured"):
                            return pos
                        time.sleep(.025)
                    raise RuntimeError(f"No playback at {target}, last observed {pos}")

                first = wait_position(0)
                startup = time.monotonic() - start
                assert Path(get("path")).resolve() == media.resolve()
                assert Path(get("watch-later-directory")).resolve() == watch.resolve()
                if not pip:
                    wait_position(.3)
                    command("set_property", "pause", True)
                    command("seek", 19.375, "absolute+exact")
                    stop = wait_position(19.37)
                    assert abs(stop - 19.375) < .043 and get("pause")
                else:
                    assert abs(first - 19.375) < .5, first
                    wait_position(first + 2)
                windows = subprocess.check_output([helper, str(child.pid), "windows"], text=True).strip()
                print(f"pip={pip}, launch to configured video {startup:.3f}s, first position {first:.3f}, "
                      f"last {get('time-pos')}, drops {get('frame-drop-count')}, windows (layer width height) {windows}", flush=True)
                stream.close()
        finally:
            if child.poll() is None:
                subprocess.run([helper, str(child.pid), "quit"], timeout=8, check=False)
            try:
                child.wait(timeout=12)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
                raise
            assert child.returncode == 0, child.returncode

    play(False)
    assert any("start=19.375" in f.read_text() for f in watch.iterdir() if f.is_file()), "Quit lost checkpoint"
    play(True)
