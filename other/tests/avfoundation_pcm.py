"""Compile the production PCM state and callbacks without the compressed sink."""
import os
from pathlib import Path


def source_part(source, start, end):
    return source[source.index(start):source.index(end, source.index(start))]


def pcm_source():
    root = Path(os.environ.get('YINA_TEST_MPV_SOURCE', 'build/metal-deps/sources/mpv'))
    source = (root / 'audio/out/ao_avfoundation.m').read_text()
    state = source_part(source, 'struct priv {', '    // Compressed AC3')
    state += '    bool paused;\n};\nstatic char queue_key;\n'
    times = source_part(source, 'static int64_t CMTimeGetNanoseconds', '#if TARGET_OS_OSX')
    callbacks = source_part(source, 'static void feed(struct ao *ao)', 'static void start(struct ao *ao)')
    observer = source_part(source, '@interface AVObserver', '@interface AVPLoader')
    observer_impl = source_part(source, '@implementation AVObserver', 'static int init(')
    return state, times, callbacks, observer, observer_impl
