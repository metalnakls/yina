// An in-memory seekable stream. Generate frames on demand so the fixture itself
// does not allocate the full 125 seconds when measuring the process footprint.
#include <mpv/client.h>
#include <mpv/stream_cb.h>
#include <assert.h>
#include <mach/mach.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define MIB 1048576
static char header[100];
static const char marker[] = "FRAME\n";
static int64_t frameSize, headerSize, length, offset;
static int slow, delayed;

static int64_t readVideo(void *cookie, char *bytes, uint64_t count) {
  int64_t n = count < (uint64_t)(length - offset) ? (int64_t)count : length - offset;
  if (!n) return 0;
  if (slow && !delayed && offset > 2 * MIB) {
    usleep(300000);
    delayed = 1;
  }
  memset(bytes, 128, n);
  if (offset < headerSize) {
    int64_t remaining = headerSize - offset;
    memcpy(bytes, header + offset, remaining < n ? remaining : n);
  }
  int64_t frame = offset < headerSize ? 0 : (offset - headerSize) / frameSize;
  for (int64_t i = headerSize + frame * frameSize - offset; i < n; i += frameSize) {
    for (int k = 0; k < sizeof(marker) - 1; ++k)
      if (i + k >= 0 && i + k < n) bytes[i + k] = marker[k];
  }
  offset += n;
  return n;
}

static int64_t seekVideo(void *cookie, int64_t pos) {
  if (pos < 0 || pos > length) return -1;
  return offset = pos;
}
static int64_t sizeVideo(void *cookie) { return length; }
static void closeVideo(void *cookie) {}
static int openVideo(void *user, char *uri, mpv_stream_cb_info *stream) {
  stream->read_fn = readVideo;
  stream->seek_fn = seekVideo;
  stream->size_fn = sizeVideo;
  stream->close_fn = closeVideo;
  return 0;
}

static double footprint(void) {
  task_vm_info_data_t vm;
  mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
  assert(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n) == KERN_SUCCESS);
  return (double)vm.phys_footprint / MIB;
}
static int64_t forwardBytes(mpv_handle *h) {
  mpv_node node = {0};
  if (mpv_get_property(h, "demuxer-cache-state", MPV_FORMAT_NODE, &node) < 0) return 0;
  assert(node.format == MPV_FORMAT_NODE_MAP);
  int64_t result = 0;
  for (int i = 0; i < node.u.list->num; ++i) {
    mpv_node value = node.u.list->values[i];
    if (!strcmp(node.u.list->keys[i], "fw-bytes") && value.format == MPV_FORMAT_INT64)
      result = value.u.int64;
  }
  mpv_free_node_contents(&node);
  return result;
}
static void restart(mpv_handle *h) {
  int64_t deadline = mpv_get_time_us(h) + 20000000;
  while (mpv_get_time_us(h) < deadline) {
    mpv_event *event = mpv_wait_event(h, 0.1);
    assert(event->event_id != MPV_EVENT_END_FILE);
    if (event->event_id == MPV_EVENT_PLAYBACK_RESTART) return;
  }
  assert(0 && "Playback did not restart");
}

int main(int argc, char **argv) {
  assert(argc == 4);
  int width = !strcmp(argv[3], "high-bitrate") ? 640 : 320;
  slow = !strcmp(argv[3], "remote");
  headerSize = snprintf(header, sizeof(header), "YUV4MPEG2 W%d H%d F24:1 Ip A1:1 C420jpeg\n", width, width * 9 / 16);
  frameSize = width * (width * 9 / 16) * 3 / 2 + sizeof(marker) - 1;
  length = headerSize + frameSize * 24 * 125;
  mpv_handle *h = mpv_create();
  assert(h);
  char cap[32];
  snprintf(cap, sizeof(cap), "%sKiB", argv[1]);
  const char *options[][2] = {
    {"config","no"}, {"load-scripts","no"}, {"ytdl","no"}, {"vo","null"}, {"ao","null"},
    {"pause","yes"}, {"resume-playback","no"}, {"save-position-on-quit","no"}, {"terminal","no"},
    {"cache","yes"}, {"cache-on-disk","no"}, {"demuxer-max-bytes",cap}
  };
  for (int i = 0; i < sizeof(options) / sizeof(*options); ++i)
    assert(mpv_set_option_string(h, options[i][0], options[i][1]) >= 0);
  assert(mpv_stream_cb_add_ro(h, "fixture", NULL, openVideo) >= 0);
  assert(mpv_initialize(h) >= 0);
  double seconds = atoi(argv[2]);
  assert(mpv_set_property(h, "cache-secs", MPV_FORMAT_DOUBLE, &seconds) >= 0);
  double start = footprint();
  const char *load[] = {"loadfile", "fixture://cache.y4m", NULL};
  assert(mpv_command(h, load) >= 0);
  restart(h);
  int64_t limit = (int64_t)atoi(argv[1]) * 1024;
  int64_t expected = frameSize * 24 * seconds;
  if (expected > limit) expected = limit;
  int64_t deadline = mpv_get_time_us(h) + 20000000;
  while (forwardBytes(h) < expected * 0.95 && mpv_get_time_us(h) < deadline) usleep(20000);
  usleep(300000);
  int64_t bytes = forwardBytes(h);
  printf("%s: %.2f MiB buffered, %.2f MiB footprint increase\n", argv[3], (double)bytes/MIB, footprint() - start);
  assert(bytes >= expected * 0.95 && bytes <= expected + 2 * MIB);
  const char *seek[] = {"seek", "112.5", "absolute+exact", NULL};
  assert(mpv_command(h, seek) >= 0);
  restart(h);
  double pos = 0;
  assert(mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &pos) >= 0);
  assert(pos >= 112.45 && pos <= 112.55);
  mpv_terminate_destroy(h);
  assert(!slow || delayed);
}
