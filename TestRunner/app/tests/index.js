// Inform the test results runner that the runtime is up.
console.log('Application Start!');

// The report delivery deadline (REPORT_DEADLINE_SECONDS) counts from launch.
var appStartMs = Date.now();

require("../Infrastructure/simulator");
global.utf8 = require("../Infrastructure/utf8")

global.UNUSED = function (param) {
};

var args = NSProcessInfo.processInfo.arguments;
var logjunit = args.containsObject("-logjunit");

// Provides an output channel for jasmine JUnit test result xml.
global.__JUnitSaveResults = function (text) {
    TNSSaveResults(text);

    if (logjunit) {
        text.split('\n').forEach(function (line) {
            console.log("TKUnit: " + line);
        });
    }

    var reportUrl = NSProcessInfo.processInfo.environment.objectForKey("REPORT_BASEURL");
    if (!reportUrl) {
        return;
    }

    // The results host (TestRunnerTests.swift) waits on this single POST; if it
    // is lost the whole run times out. Retry hard, but stop early enough that a
    // final delivery_failed sentinel can still reach the host before its wait
    // budget (which also covers the suite itself) expires.
    var maxAttempts = 10;
    var retryDelayMs = 5000;
    var requestTimeoutS = 30;
    var deadlineSeconds = parseInt(NSProcessInfo.processInfo.environment.objectForKey("REPORT_DEADLINE_SECONDS"), 10) || 540;
    var deadlineMs = appStartMs + deadlineSeconds * 1000;

    var sessionConfig = NSURLSessionConfiguration.defaultSessionConfiguration;
    sessionConfig.timeoutIntervalForRequest = requestTimeoutS;
    var session = NSURLSession.sessionWithConfigurationDelegateDelegateQueue(sessionConfig, null, NSOperationQueue.mainQueue);

    function post(url, body, onFailure) {
        var urlRequest = NSMutableURLRequest.requestWithURL(NSURL.URLWithString(url));
        urlRequest.HTTPMethod = "POST";
        urlRequest.setValueForHTTPHeaderField("Content-Type", "application/xml");
        urlRequest.HTTPBody = NSString.stringWithString(body).dataUsingEncoding(4);
        var dataTask = session.dataTaskWithRequestCompletionHandler(urlRequest, (data, response, error) => {
            if (error) {
                onFailure("error: " + error.localizedDescription);
            } else if (!response || response.statusCode < 200 || response.statusCode >= 300) {
                onFailure("status: " + (response ? response.statusCode : "none"));
            }
        });
        dataTask.resume();
    }

    // Best-effort sentinel so the host can fail immediately with a delivery
    // diagnostic instead of waiting out its full timeout.
    function sendDeliveryFailed(attempts, reason) {
        post(reportUrl + "/delivery_failed",
            "junit report delivery failed after " + attempts + " attempts; last failure " + reason,
            function () { });
    }

    function attemptReport(attempt) {
        post(reportUrl, text, function (reason) {
            console.log("junit report POST failed (attempt " + attempt + "/" + maxAttempts + ", " + reason + ")");
            if (attempt >= maxAttempts) {
                sendDeliveryFailed(attempt, reason);
                return;
            }
            setTimeout(function () {
                // Deadline is checked when the timer fires, not when it is
                // scheduled: under load timers run late, and a retry started
                // past this window would eat the sentinel's slot.
                var worstCaseRetryMs = 2 * requestTimeoutS * 1000;
                if (Date.now() + worstCaseRetryMs <= deadlineMs) {
                    attemptReport(attempt + 1);
                } else {
                    sendDeliveryFailed(attempt, reason);
                }
            }, retryDelayMs);
        });
    }

    // The first attempt intentionally has no deadline guard: even past the
    // deadline a one-shot report is still the most valuable outcome, and a
    // late fulfill is harmless to the host.
    attemptReport(1);
};

// resourcePath, not bundlePath: a Mac Catalyst bundle keeps app/ under Contents/Resources.
global.__approot = NSString.stringWithString(NSBundle.mainBundle.resourcePath).stringByResolvingSymlinksInPath;

var jasmineBoot = require("../Infrastructure/Jasmine/boot");

require("./Marshalling/Primitives/Function");
require("./Marshalling/Primitives/Static");
require("./Marshalling/Primitives/Instance");
require("./Marshalling/Primitives/Derived");
//
require("./Marshalling/ObjCTypesTests");
require("./Marshalling/ConstantsTests");
require("./Marshalling/RecordTests");
require("./Marshalling/VectorTests");
require("./Marshalling/MatrixTests");
require("./Marshalling/NSStringTests");
require("./Marshalling/PointerTests");
require("./Marshalling/ReferenceTests");
require("./Marshalling/FunctionPointerTests");
require("./Marshalling/EnumTests");
require("./Marshalling/ProtocolTests");
//
require("./Inheritance/InheritanceTests");
require("./Inheritance/ProtocolImplementationTests");
require("./Inheritance/TypeScriptTests");
require("./Inheritance/ESClassTests");
//
require("./MethodCallsTests");
require("./StaleWrapperCacheTests");
require("./VersionDiffTests");
require("./ObjCConstructors");
//
require("./MetadataTests");
//
require("./ApiTests");
require("./SuperAliasTests");
require("./ProtocolBindingTests");
require("./LazyCategoryModuleTests");
require("./ProxyReceiverTests");
require("./InvalidReceiverTests");
require("./NsRuntimeTests");
require("./NsWorkerThreadsTests");
require("./NsInspectorTests");
require("./NsUrlTests");
require("./NsInteropTests");
require("./NsNativeTests");
require("./GCFinalizerTests");
require("./NativeCallbackSelfTests");
require("./JSAccessorEncodingTests");
require("./JSAccessorReceiverTests");
require("./KeyValueObservedInstanceTests");
require("./WrapperLifetimeTests");
require("./WrapperLifetimeModesTests");
require("./WrapperLifetimeWeakCollectionsTests");
require("./WrapperLifetimeLeaksTests");
require("./NativeMemberGuardTests");
require("./BlockCacheRaceTests");
require("./IsolateTeardownCallbackTests");
require("./AdapterWalkTests");
require("./WorkerConcurrentStartupTests");
require("./WorkerOptionsTests");
require("./WorkerResourceLimitsTests");
require("./HeapGrowthTests");
require("./MessagingTests");
require("./DeclarationConflicts");
//
require("./Promises");
require("./Modules");
//
require("./RuntimeImplementedAPIs");

require("./Timers");
require("./AnimationFrameTests");
require("./EventLoopTests");

require("./URL");
require("./URLSearchParams");
require("./UrlSearchParamsTests");
require("./URLPattern");

// HTTP ESM Loader tests
require("./HttpEsmLoaderTests");

// What import() settles with, per importer kind and specifier shape
require("./DynamicImportTests");

// Module keys, script origins and import.meta strings
require("./ModuleIdentityTests");

// File modules of 32 KiB or more load and compile off the JS thread
require("./FileModuleLoadTests");

// Remote Module Security tests
require("./RemoteModuleSecurityTests");

// Node built-in and optional module resolution tests (ESM)
require("./NodeBuiltinsAndOptionalModulesTests.mjs");

// require(esm) exports interop (Node's populateCJSExportsFromESM cascade)
require("./EsmInteropTests");

// ns:module / node:module createRequire and the pumping require
require("./CreateRequireTests");

// require() through the runtime-common CommonJS core: module objects,
// require.resolve / require.main, formats and worker entry names
require("./RequireCoreTests");

// Loader defects found by the Android parity port (NativeScript/ios#443)
require("./LoaderHardeningTests");

// Exception handling tests
require("./ExceptionHandlingTests");

// WHATWG error events (error/unhandledrejection/rejectionhandled, reportError)
require("./ErrorEventsTests");

// AbortController/AbortSignal (abort/timeout/any) on top of EventTarget
require("./AbortSignalTests");

// interop.escapeException + JS<->native boundary hardening (Phase 3)
require("./EscapeExceptionTests");

// Runtime builtins keep working when app code replaces the intrinsics they use
require("./PrimordialsTests");
require("./InspectTests");
require("./ConsoleTests");
require("./RunScriptStringTests");

require("./PerformanceTests");

// The ns:/node: builtin modules
require("./NsUtilTests");

// Node-API addon surface
require("./NapiTests");
require("./NapiCoverageTests");

// Worker-isolate scoping of extended objc class names
require("./ExtendedClassNamingTests");

// Worker wrapper reachability across GC (strong while running, collectable after)
require("./WorkerLifetimeTests");

// terminate() landing inside a worker's entry script
require("./WorkerTerminateTests");

// interop.setExternalSize and the runtime's own external memory charges
require("./ExternalMemoryTests");

// The runtime's launch-time JIT decision on Mac Catalyst
require("./CatalystJitTests");

// Objects a worker autoreleases while booting drain before its run loop starts
require("./WorkerAutoreleasePoolTests");

// Tests common for all runtimes (git submodule of NativeScript/common-runtime-tests-app).
require("../shared/index").runAllTests();

// (Optional) Custom testing for various optional sdk's and frameworks
// These can be turned on manually to verify if needed anytime
//require("./sdks/MusicKit");

jasmineBoot.execute();

UIApplicationMain(0, null, null, null);
