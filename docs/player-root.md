# Main player root

`MainWindowController` installs `PlayerRootView` as the native window's SwiftUI
content. The root fills the window. It places the video backdrop beneath a SwiftUI PiP
placeholder and puts the interactive controls overlay on top.
The window and titlebar remain AppKit-owned. The overlay contains the existing
floating and docked controls, sidebars and titlebar integration. Empty overlay
space yields pointer input to the video. The magnification gesture belongs to
the common root so it remains reachable from either layer.

The PiP transition owner sets `PiPPlaceholderState.isVisible` when the video
leaves or returns to the source window. SwiftUI draws the black placeholder,
centered system symbol and localized hint from that state. It has no hit target
while hidden and sits below the controls overlay when visible.

The controller keeps one mpv `VideoView` inside the backdrop's document view.
System PiP moves that same video view to its own host and returns it to its
original container. The SwiftUI root does not create, replace or reclaim it.
The controller materializes the hosting hierarchy before starting the renderer.
The hosting view has no sizing contribution or safe-area inset, preserving
full-window video and native window size. Floating control constraints stay
inside the overlay hierarchy; its viewport has the same size as the video.

`python3 other/tests/player-root-smoke.py` exercises the production root in an
unseen resizable window: portrait and landscape sizing, native control hits,
uncovered-video input, PiP placeholder rendering and order, and reattachment while resizing.
The fixture does not establish live Metal rendering, native blur, fullscreen,
PiP presentation, gestures, drag behavior or accessibility on the real app.

The signed December 1 build `202612010456` played a generated H.264 MKV using VideoToolbox. The system PiP host presented 79 frames during the capture. After Return to Player the original source window was onscreen and its playback clock advanced.
