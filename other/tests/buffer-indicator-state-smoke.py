#!/usr/bin/env python3
"""Exercise the production playback activity projection and OSC hold offscreen."""
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[2]
def method(source, signature):
    start = source.index('  ' + signature)
    return source[start:source.index('\n  }', start) + 4]
button = (repo / 'yina/PlaybackButton.swift').read_text()
state = button[button.index('enum PlaybackButtonState:'):button.index('\n/// A read-only projection')]
core = (repo / 'yina/PlayerCore.swift').read_text()
window = (repo / 'yina/MainWindowController.swift').read_text()
fixture = r'''
import Foundation
struct State { var active = true }
struct PlaybackTransport {
 var state = State(), effectivePaused = false, isSeeking = false, eof = false, isOpening = false
}
// STATE
final class Controls {
 var button: PlaybackButtonState = .ready(.play)
 func update(from transport: PlaybackTransport, buffering: Bool = false, cache: Bool = false) { button = PlaybackButtonState(transport, buffering: buffering, cache: cache) }
}
final class Info { var isRemotePlayback = false, pausedForCache = false }
final class Window {
 var loaded = true, changes = 0
 func seekStateDidChange() { changes += 1 }
}
final class Player {
 var mediaPreparationPending = false, transport = PlaybackTransport(), isWaitingForRemoteMedia = false, isWaitingForPlayback = false
 let info = Info(), mainWindow = Window(), playbackControls = Controls()
 // ACTIVITY
 func update() { publishPlaybackActivity() }
}
final class OSC {
 let player = Player()
 var visible = false, timer = true
 func showUI() { visible = true }
 func destroyTimer() { timer = false }
 func updateTimer() { timer = true }
 // OSC
}
@main struct Test {
 static func main() {
  let osc = OSC(), p = osc.player
  p.mediaPreparationPending = true; p.update()
  precondition(p.playbackControls.button.showsActivity)
  p.mediaPreparationPending = false; p.transport.isOpening = true; p.update()
  precondition(p.playbackControls.button == .buffering(.pause))
  osc.seekStateDidChange(); precondition(osc.visible && !osc.timer)
  p.transport.isOpening = false; p.info.pausedForCache = true; p.update()
  precondition(p.playbackControls.button == .cache(.pause))
  precondition(p.playbackControls.button.displayed(showSeeking: true, showBuffering: false) == .ready(.pause))
  p.transport.isSeeking = true; p.update()
  precondition(p.playbackControls.button == .seeking(.pause))
  precondition(p.playbackControls.button.displayed(showSeeking: false) == .ready(.pause))
  p.transport.isSeeking = false; p.info.pausedForCache = false; p.isWaitingForPlayback = true; p.update()
  precondition(p.playbackControls.button == .buffering(.pause))
  p.isWaitingForPlayback = false; p.isWaitingForRemoteMedia = true; p.update()
  precondition(p.playbackControls.button == .buffering(.pause))
  p.isWaitingForRemoteMedia = false; p.update()
  precondition(!p.playbackControls.button.showsActivity)
  osc.seekStateDidChange(); precondition(osc.timer)
  p.info.pausedForCache = true; p.transport.eof = true; p.update()
  precondition(!p.playbackControls.button.showsActivity, "EOF must clear cache activity")
  p.transport.eof = false; p.transport.state.active = false; p.update()
  precondition(!p.playbackControls.button.showsActivity, "stopped playback must clear cache activity")
  print("PASS: opening, cache, seek preference, delayed resume, reconnect, recovery, EOF and stop")
 }
}
'''.replace('// STATE', state).replace('// ACTIVITY', method(core, 'private func publishPlaybackActivity()')).replace('// OSC', method(window, 'func seekStateDidChange()'))
with tempfile.TemporaryDirectory(prefix='yina-buffer-state-') as d:
    path = Path(d)
    (path / 'test.swift').write_text(fixture)
    subprocess.run(['xcrun', 'swiftc', '-parse-as-library', '-module-cache-path', str(path / 'modules'), str(path / 'test.swift'), '-o', str(path / 'test')], check=True)
    subprocess.run([str(path / 'test')], check=True, timeout=10)
