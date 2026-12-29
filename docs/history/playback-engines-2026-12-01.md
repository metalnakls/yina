# Playback engines on macOS

## YINA

Keep mpv for the existing Metal renderer, MKV handling, styled subtitles and dual subtitle tracks. The clearest energy risk in the current code is software fallback during damaged 4K HEVC playback. YINA already gives VideoToolbox a recovery window before moving decoding to the CPU. The repository has measurements of work avoided during hidden rendering. A matched whole-player energy comparison with another engine remains open. [Decoder policy](../../yina/MPVController.swift) · [Hidden rendering check](../performance/hidden-rendering-comparison-2026-11-08.txt)

## Native HDR output (2026-12-29)

**Try Apple as the last step for plain video.** Keep mpv in charge of
opening files and handling playback. The potential saving is avoiding
full-resolution Metal color and scaling passes when macOS can present
the decoder's own image. Hardware decode already works in yina.
[Apple's rendering guidance](https://developer.apple.com/documentation/xcode/improving-your-app-s-rendering-efficiency)
favors a sample-buffer layer for efficient video playback.

### Same HEVC stream in two containers

The comparison used the [three 4K PQ frames from Meridian](perf-investigation.md#film-comparison)
as a silent Main 10 MP4 and remuxed the identical video stream into MKV.
On macOS 27.4 with the existing configuration the following happened.

| Path | Result |
| --- | --- |
| MP4 → AVPlayer | The [player layer](https://developer.apple.com/documentation/avfoundation/avplayerlayer/isreadyfordisplay) became ready at 3840 × 2160. Playback advanced. AVAssetReader returned 10-bit `x420` with P3-D65 and PQ. |
| MKV → AVPlayer | AVURLAsset found no playable video track. The player item failed with error −11828. |
| MKV → bundled FFmpeg → VideoToolbox → AVSampleBufferDisplayLayer | All three frames were 3840 × 2160 `x420` IOSurfaces tagged P3-D65 and PQ with a BT.2020 matrix. The native layer reported ready. The renderer reported no error or flush request. |

The last test passed each decoded pixel buffer directly into
`CMSampleBufferCreateReadyWithImageBuffer` at a paused timebase.
The offscreen renderer returned no displayed buffer for comparison.
The visible Apple view used the matching MP4 frames from AVAssetReader.
On both observed selections its renderer reported active rendering and
returned a displayed pixel buffer. The checks did not establish whether
macOS copied pixels internally or how much power continuous playback uses.

### Moving Dolby Vision MKV

A second file contained HEVC Main 10 with Dolby Vision Profile 8.1 in
Matroska. The Mac reported HEVC hardware support. AVPlayer still failed
with −11828 and AVFoundation returned no readable video track.

With the bundled FFmpeg demuxer and VideoToolbox the offscreen sample
buffer renderer accepted 48 consecutive frames at 23.976 fps without
backpressure. All 48 used the original 10-bit IOSurface at enqueue and
carried BT.2020 and PQ. FFmpeg exposed the Dolby Vision RPU and parsed
metadata on every frame. The propagated pixel buffer attachments did
not confirm their delivery to the renderer. This establishes an HDR
input path only. Displayed output, audio, subtitles and battery use
remain unverified. Keep Profile 8.1 on Metal.

### What would ship well

- First compare the native layer with **bilinear chroma** on the same
  moving film at fixed brightness. Track energy per minute, startup,
  seek latency, audio drift, dropped frames and memory after switching
  episodes. A win over the current Lanczos path alone is insufficient.
- [mpv #18954](https://github.com/mpv-player/mpv/pull/18954) proposes
  a standalone video output. It expects VideoToolbox frames and has
  its own window integration and overlay layer. yina embeds libmpv
  through [its Metal render API](../../other/metal-deps/patches/mpv-metal-macos.patch).
  It would need a frame handoff inside that integration to keep one
  decoder and playback clock. The experiment above used the underlying
  FFmpeg libraries directly. The proposed driver was not installed.
- Begin with unfiltered SDR or HDR10. Keep Metal for picture adjustments
  and Dolby Vision until each profile has a verified path. The RFC's
  Profile 5 conversion is hardware-specific. Apple's [Profile 8.4 guidance](https://developer.apple.com/av-foundation/Incorporating-HDR-video-with-Dolby-Vision-into-your-apps.pdf#page=5)
  requires the per-frame metadata to survive.
- Preserve both subtitle tracks and their appearance. Test frame-accurate
  seeks and HDR capture. Keep the existing PiP host until the real system
  transition works in both directions. If a new filter requires Metal
  the switch should preserve the displayed frame and audio clock.
- AVPlayer remains a candidate for simple MP4 or MOV playback after
  checking actual asset and track support. A second transport would also
  need matching resume, subtitles, audio selection and recovery behavior.

## Other players

| Player | Published implementation |
| --- | --- |
| Infuse | Firecore described its own playback engine built on components including FFmpeg. The developer first built it to improve performance on Apple TV. [Firecore](https://community.firecore.com/t/what-player-does-infuse-use/38003) |
| Elmedia and IINA | Elmedia's 2024 library disclosure lists libmpv and FFmpeg. IINA's source shows direct libmpv integration. [Elmedia](https://electronicassist.freshdesk.com/support/solutions/articles/44002278678-third-party-libraries-used-by-elmedia-player) · [IINA](https://github.com/iina/iina/blob/develop/iina/MPVController.swift) |
| VLC | VLCKit makes VLC's engine available to Apple-platform apps. It supports hardware decoding and a wide range of formats and streams. [VideoLAN](https://www.videolan.org/vlc/libvlc.html) |
| Movist Pro | The developer offers a choice of QuickTime and FFmpeg decoders. The product page leaves its MKV container handling unspecified. [Movist Pro](https://movistprime.com/en/) |
| KSPlayer | Its architecture combines an AVPlayer path with an engine using FFmpeg and VideoToolbox. The project separately advertises support for MKV through AVPlayer as a paid feature. [Architecture](https://github.com/kingslay/KSPlayer/blob/main/Documents/KSPlayer%E5%8E%9F%E7%90%86%E8%AF%A6%E8%A7%A3.md) · [Feature list](https://github.com/kingslay/KSPlayer) |

## MKV on this Mac

On macOS 27.3 build 26C5047e we generated one second of H.264 video at 320 × 180 and 24 fps. FFmpeg copied the same compressed video from MP4 to MKV. Outside the sandbox, AVURLAsset reported the MP4 playable and AVAssetImageGenerator decoded a frame. For MKV it reported unplayable and image generation returned “Cannot Open.” The test used the Mac's existing configuration.

A MediaExtension format reader can supply MKV tracks to an opted-in AVFoundation app. Users enable the extension in System Settings. QuickLook Video publishes a working implementation and its playback limitations. Another approach is to repackage compatible streams as HLS and hand them to AVPlayer, as GMPlayer describes. Each approach needs its own verification for seeking, audio tracks, subtitles and HDR. [Apple format-reader sample](https://developer.apple.com/documentation/mediaextension/supporting-custom-media-formats-and-decoders) · [QuickLook Video](https://github.com/Marginal/QuickLookVideo) · [GMPlayer](https://github.com/gastonmorixe/GMPlayer)

## Picture in Picture

Apple supplies system PiP for AVPlayer-backed playback on macOS. YINA presents an existing mpv Metal view. AVKit's public sample-buffer initializer takes an AVSampleBufferDisplayLayer, and Apple DTS reported in June 2026 that sample-buffer PiP was supported only on iOS despite the broader SDK annotations. A supported migration would need a compatible content source and end-to-end playback verification. [AVPlayerView](https://developer.apple.com/documentation/avkit/avplayerview) · [Sample-buffer API](https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller/contentsource-swift.class/init(samplebufferdisplaylayer:playbackdelegate:)) · [Apple DTS](https://developer.apple.com/forums/thread/830764)
