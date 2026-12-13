#import "TNSTestCommon.h"
#include <dlfcn.h>

static NSMutableString* TNSTestOutput;

// TODO: Thread safe
bool TNSIsConfigurationDebug() {
#ifdef DEBUG
    return true;
#else
    return false;
#endif
}

bool TNSIsAddressSanitizerEnabled() {
#if __has_feature(address_sanitizer)
  return true;
#else
  return false;
#endif
}

bool TNSLeakProbeDeclineIsolates(bool decline) {
    void (*declineIsolates)(bool) =
        (void (*)(bool))dlsym(RTLD_DEFAULT, "NativeScriptLeakProbeDeclineIsolates");
    if (declineIsolates == NULL) {
        return false;
    }
    declineIsolates(decline);
    return true;
}

NSDictionary* TNSLeakProbeSnapshotSummary(void) {
  bool (*summarize)(uint64_t*, uint64_t*, uint64_t*) =
      (bool (*)(uint64_t*, uint64_t*, uint64_t*))dlsym(RTLD_DEFAULT,
                                                       "NativeScriptLeakProbeSummarizeSnapshot");
  uint64_t objects = 0;
  uint64_t bytes = 0;
  uint64_t edges = 0;
  if (summarize == NULL || !summarize(&objects, &bytes, &edges)) {
    return nil;
  }
  return @{@"objects" : @(objects), @"bytes" : @(bytes), @"edges" : @(edges)};
}

NSString* TNSGetOutput() {
    if (TNSTestOutput == nil) {
        TNSTestOutput = [NSMutableString new];
    }

    return TNSTestOutput;
}

void TNSLog(NSString* message) {
    [(NSMutableString*)TNSGetOutput() appendFormat:@"%@", message];
}

NSString* TNSStringFromDouble(double x) {
  char buffer[1024];
  snprintf(buffer, sizeof(buffer), "%.325f", x);
  return [NSString stringWithUTF8String:buffer];
}

void TNSClearOutput() {
    TNSTestOutput = nil;
}

void TNSSaveResults(NSString* result) {
    NSFileManager* fileManager = [NSFileManager defaultManager];
    NSString* documentsDirectory = [[[fileManager URLsForDirectory:NSDocumentDirectory
                                                         inDomains:NSUserDomainMask] lastObject] path];
    NSString* path = [[documentsDirectory stringByAppendingPathComponent:@"junit-result"] stringByAppendingPathExtension:@"xml"];

    [fileManager removeItemAtPath:path
                            error:nil];

    NSError* error = nil;
    [result writeToFile:path
             atomically:YES
               encoding:NSUTF8StringEncoding
                  error:&error];
    if (error) {
        @throw [NSException exceptionWithName:NSGenericException
                                       reason:error.localizedDescription
                                     userInfo:nil];
    }
}
