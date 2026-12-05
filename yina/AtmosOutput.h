#import <AudioToolbox/AudioToolbox.h>
#import <dlfcn.h>

// WebKit uses this optional AudioToolbox SPI for the macOS Media Capabilities
// spatialRendering query. Ask about the selected output instead of matching
// product names. A missing function or unknown response disables the feature.
static inline bool YINAOutputSupportsSpatialMovies(CFStringRef _Nullable deviceUID) {
  struct SpatialPreferences {
    Boolean headTracked, prefersLossy, alwaysSpatialize, padding[5];
    UInt32 maximumChannels, count, sources[3];
  };
  typedef OSStatus (*Query)(CFStringRef, UInt32, struct SpatialPreferences *);
  Query query = (Query)dlsym(RTLD_DEFAULT, "AudioGetDeviceSpatialPreferencesForContentType");
  struct SpatialPreferences preferences = {0};
  if (!query || query(deviceUID, 'moov', &preferences) != noErr || preferences.count > 3)
    return false;
  for (UInt32 i = 0; i < preferences.count; ++i) {
    if (preferences.sources[i] == 'mlti') return true;
  }
  return false;
}
