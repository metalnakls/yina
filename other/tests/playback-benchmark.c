// Launch no windows and leave the user's profile untouched. Link the exact
// libmpv embedded in the app, with decoding and presentation separated.
#include <mpv/client.h>
#include <mach/mach.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <string.h>

static double memory(void) {
  task_vm_info_data_t vm;
  mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
  assert(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS);
  return vm.phys_footprint / 1048576.0;
}

static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }
static double cpu(void) { return clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) / 1e9; }

static void restart(mpv_handle *h) {
  double deadline = now() + 10;
  while (now() < deadline) {
    mpv_event *e = mpv_wait_event(h, 0.1);
    assert(e->event_id != MPV_EVENT_SHUTDOWN);
    if (e->event_id == MPV_EVENT_END_FILE)
      assert(((mpv_event_end_file *)e->data)->reason == MPV_END_FILE_REASON_STOP);
    if (e->event_id == MPV_EVENT_PLAYBACK_RESTART) return;
  }
  assert(0 && "timed out waiting for video");
}

static mpv_handle *player(const char *dir) {
  mpv_handle *h = mpv_create();
  assert(h);
  const char *options[][2] = {
    {"config","no"}, {"load-scripts","no"}, {"ytdl","no"}, {"vo","null"}, {"ao","null"},
    {"pause","yes"}, {"resume-playback","yes"}, {"watch-later-dir",dir},
    {"save-position-on-quit","yes"}, {"terminal","no"}
  };
  for (int i = 0; i < sizeof(options)/sizeof(*options); ++i)
    assert(mpv_set_option_string(h, options[i][0], options[i][1]) >= 0);
  assert(mpv_initialize(h) >= 0);
  return h;
}

static double load(mpv_handle *h, const char *path) {
  const char *command[] = {"loadfile", path, NULL};
  double start = now();
  assert(mpv_command(h, command) >= 0);
  restart(h);
  return (now() - start) * 1000;
}

static double position(mpv_handle *h) {
  double value;
  assert(mpv_get_property(h, "time-pos", MPV_FORMAT_DOUBLE, &value) >= 0);
  return value;
}

int main(int argc, char **argv) {
  assert(argc == 4);
  double started = now();
  mpv_handle *h = player(argv[1]);
  load(h, argv[2]);
  double first = (now() - started) * 1000;
  double before = memory(), total = 0;
  for (int i = 0; i < 10; ++i) total += load(h, argv[2 + (i % 2)]);
  double delta = memory() - before;
  const char *seek[] = {"seek", "2.375", "absolute+exact", NULL};
  const char *save[] = {"write-watch-later-config", NULL};
  assert(mpv_command(h, seek) >= 0);
  restart(h);
  assert(mpv_command(h, save) >= 0);
  // Mirror the full close -> idle -> quit boundary before reading back.
  const char *stop[] = {"stop", NULL}, *quit[] = {"quit", NULL};
  assert(mpv_command(h, stop) >= 0);
  int idle = 0;
  double deadline = now() + 10;
  while (!idle && now() < deadline) {
    mpv_wait_event(h, 0.02);
    assert(mpv_get_property(h, "idle-active", MPV_FORMAT_FLAG, &idle) >= 0);
  }
  assert(idle);
  assert(mpv_set_property_string(h, "save-position-on-quit", "no") >= 0);
  assert(mpv_command(h, quit) >= 0);
  mpv_terminate_destroy(h);
  h = player(argv[1]);
  load(h, argv[2]);
  assert(position(h) < 0.05);
  load(h, argv[3]);
  double error = (position(h) - 2.375) * 1000;
  assert(error >= -1 && error <= 1);
  double t = now(), c = cpu();
  usleep(500000);
  double idleCPU = 100 * (cpu() - c) / (now() - t);
  int paused = 0;
  assert(mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &paused) >= 0);
  t = now(); c = cpu();
  while (position(h) < 3.375 && now() - t < 10) usleep(10000);
  assert(position(h) >= 3.375);
  double active = 100 * (cpu() - c) / (now() - t);
  int64_t drops = 0;
  assert(mpv_get_property(h, "frame-drop-count", MPV_FORMAT_INT64, &drops) >= 0);
  printf("engine first restart %.1f ms, mean reload %.1f ms, footprint change after 10 opens %+.2f MiB, resume error %.2f ms, idle CPU %.1f%%, active CPU %.1f%%, null VO drops %lld\n",
         first, total/10, delta, error, idleCPU, active, (long long)drops);
  mpv_terminate_destroy(h);
}
