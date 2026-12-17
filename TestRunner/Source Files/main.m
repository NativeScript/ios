#import <NativeScript/NativeScript.h>

extern char startOfMetadataSection __asm("section$start$__DATA$__TNSMetadata");
NativeScript* nativescript;

// Checked by RunScriptStringTests.js. Has to run before the main application: a call made from a
// spec already has a V8 context entered.
static void RunHostScripts(void) {
    NSArray<NSString*>* scripts = @[
        @"globalThis.__runScriptString = { errors: [], globalRequire: globalThis.require };"
         "globalThis.__runScriptString.onError = (event) => {"
         "  event.preventDefault();"
         "  globalThis.__runScriptString.errors.push(event.error);"
         "};"
         "addEventListener('error', globalThis.__runScriptString.onError);"
         "delete globalThis.require;",
        @"var runScriptStringVar = [1, 2, 3].map(x => x * 2).join();"
         "function runScriptStringFunction() {}"
         "globalThis.__runScriptString.result = runScriptStringVar;"
         "globalThis.__runScriptString.receiver = this;"
         "globalThis.__runScriptString.hadGlobalRequire = 'require' in globalThis;"
         "globalThis.__runScriptString.required = require('./package.json');",
        @"throw new RangeError('thrown by a host script');",
        @"this is not a script",
        @"globalThis.require = globalThis.__runScriptString.globalRequire;"
         "removeEventListener('error', globalThis.__runScriptString.onError);",
    ];
    for (NSString* script in scripts) {
        [nativescript runScriptString:script runLoop:NO];
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        void* metadataPtr = &startOfMetadataSection;

        NSString* baseDir = [[NSBundle mainBundle] resourcePath];

        bool isDebug =
#ifdef DEBUG
            true;
#else
            false;
#endif

        Config* config = [[Config alloc] init];
        config.IsDebug = isDebug;
        config.LogToSystemConsole = YES;
        config.MetadataPtr = metadataPtr;
        config.BaseDir = baseDir;
        config.ArgumentsCount = argc;
        config.Arguments = argv;

        nativescript = [[NativeScript alloc] initWithConfig:config];
        RunHostScripts();
        [nativescript runMainApplication];

        return 0;
    }
}
