#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>
#import <string.h>
#import <stdio.h>
#import "PiPBridge.h"

static void check(Class cls, const char *name, const char *result,
                  const char *const *arguments, unsigned count) {
  Method method = class_getInstanceMethod(cls, sel_registerName(name));
  if (!method || method_getNumberOfArguments(method) != count + 2) {
    fprintf(stderr, "Missing or incompatible %s\n", name); exit(1);
  }
  char type[256];
  method_getReturnType(method, type, sizeof(type));
  if (strcmp(type, result)) { fprintf(stderr, "Return type mismatch: %s (%s)\n", name, type); exit(1); }
  for (unsigned index = 0; index < count; index++) {
    method_getArgumentType(method, index + 2, type, sizeof(type));
    if (strcmp(type, arguments[index])) {
      fprintf(stderr, "Argument type mismatch: %s (%s)\n", name, type); exit(1);
    }
  }
}
#define CHECK0(cls, selector, result) check(cls, selector, @encode(result), NULL, 0)
#define CHECK1(cls, selector, result, arg) do { const char *args[] = { arg }; check(cls, selector, @encode(result), args, 1); } while (0)
int main(void) {
  Class controller = [PIPViewController class];
  Class state = [PIPMutablePlaybackState class];
  CHECK0(controller, "init", id);
  CHECK0(controller, "delegate", id);
  CHECK1(controller, "setDelegate:", void, @encode(id));
  CHECK1(controller, "setPlaying:", void, @encode(bool));
  CHECK1(controller, "setAspectRatio:", void, @encode(NSSize));
  CHECK1(controller, "setReplacementWindow:", void, @encode(id));
  CHECK1(controller, "setReplacementRect:", void, @encode(NSRect));
  CHECK1(controller, "presentViewControllerAsPictureInPicture:", void, @encode(id));
  CHECK1(controller, "updatePlaybackStateUsingBlock:", void, "@?");
  CHECK1(state, "setContentDuration:", void, @encode(NSTimeInterval));
  CHECK1(state, "setContentType:", void, @encode(NSInteger));
  const char *rate[] = { @encode(double), @encode(NSTimeInterval), @encode(NSInteger) };
  check(state, "setPlaybackRate:elapsedTime:timeControlStatus:", @encode(void), rate, 3);
  Protocol *delegate = @protocol(PIPViewControllerDelegate);
  const char *callbacks[] = { "pipWillClose:", "pipDidClose:", "pipActionPlay:",
                              "pipActionPause:", "pipActionStop:", "pipAction:skipInterval:" };
  for (unsigned index = 0; index < sizeof(callbacks) / sizeof(callbacks[0]); index++) {
    struct objc_method_description callback = protocol_getMethodDescription(
      delegate, sel_registerName(callbacks[index]), NO, YES);
    if (!callback.name || !callback.types) {
      fprintf(stderr, "Missing PiP delegate callback %s\n", callbacks[index]); exit(1);
    }
  }
  puts("PASS: native PiP selectors, delegate callbacks and Objective-C argument encodings");
  return 0;
}
