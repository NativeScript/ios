#if defined __cplusplus
extern "C" {
#endif

bool TNSIsConfigurationDebug();

bool TNSIsAddressSanitizerEnabled();

// Isolates that start while set run without NativeScriptLeakProbe.framework,
// as in an app that does not embed it. False when the framework is absent.
bool TNSLeakProbeDeclineIsolates(bool decline);

// Takes a heap snapshot of the calling isolate and counts what
// NativeScriptLeakProbe.framework added to it: "objects", their "bytes", and
// the "edges" between them. Nil when the framework is absent.
NSDictionary* TNSLeakProbeSnapshotSummary(void);

NSString* TNSGetOutput();

void TNSLog(NSString*);

// `x` with 325 decimal places, every digit printed. Foundation's formatter
// truncates long results on some OS versions, so this formats with libc.
NSString* TNSStringFromDouble(double x);

void TNSClearOutput();

void TNSSaveResults(NSString*);

#if defined __cplusplus
}
#endif
