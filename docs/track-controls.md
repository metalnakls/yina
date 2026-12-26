# Track controls

Audio, video, and subtitle pickers contain real tracks. Explicit enable controls
turn each stream on or off; selecting an already selected row keeps that track.
Primary and secondary subtitle pickers disable the track selected in the other
picker, and secondary subtitles start off for new preferences. Missing or
conflicting secondary tracks are cleared when the track list changes.

All pickers use the track title, falling back to the MP4 metadata name when the title is blank. Subtitle labels include Forced and SDH when the stream carries those flags.

The matcher sorts sidecars by filename and then path before applying priority strings. After mpv replies to the last load, the player looks up the first successful match by external filename. An explicit choice, a saved language pair or a saved off setting takes precedence. The secondary stream stays reserved. Opening another file invalidates pending matches.

**Subtitles → Secondary Subtitle** has its own **Scale Up**, **Scale Down** and **Reset Subtitle Scale** actions. Each layer remembers its scale across files. The PiP caption panel uses both scales independently.

Subtitle visibility and language pairing keep the existing app-wide preferences.
Audio and video track selection keep the existing per-file mpv behavior. This
change does not introduce folder-specific persistence.

The subtitle-language-pairing fixture covers availability and conflict rules.
The native Playback Settings fixture checks the resulting view and layout.
