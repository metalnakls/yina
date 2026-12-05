#define MPV_ENABLE_DEPRECATED 0

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#import <mpv/client.h>
#import <mpv/render.h>
#import <mpv/render_gl.h>
#import <mpv/render_mtl.h>

#import <libavcodec/avcodec.h>
#import <libavformat/avformat.h>
#import <libavutil/avutil.h>
#import <libswscale/swscale.h>
#pragma clang diagnostic pop

#import <stdio.h>
#import <stdlib.h>
#import "FixedFontManager.h"
#import "ObjcUtils.h"
#import "FFmpegController.h"
#import "AudioGainScan.h"
#import "AtmosOutput.h"

#import <CommonCrypto/CommonCrypto.h>

#import <Availability.h>

#pragma mark - CoreDisplay.framework

extern CFDictionaryRef _Nullable CoreDisplay_DisplayCreateInfoDictionary(CGDirectDisplayID display);
