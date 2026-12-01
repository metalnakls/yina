# Playback engines on macOS

## YINA

Keep mpv for the existing Metal renderer, MKV handling, styled subtitles and dual subtitle tracks. The clearest energy risk in the current code is software fallback during damaged 4K HEVC playback. YINA already gives VideoToolbox a recovery window before moving decoding to the CPU. The repository has measurements of work avoided during hidden rendering. A matched whole-player energy comparison with another engine remains open. [Decoder policy](../../yina/MPVController.swift) · [Hidden rendering check](../performance/hidden-rendering-comparison-2026-11-08.txt)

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
