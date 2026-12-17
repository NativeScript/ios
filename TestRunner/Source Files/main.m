#import <NativeScript/NativeScript.h>

extern char startOfMetadataSection __asm("section$start$__DATA$__TNSMetadata");
NativeScript* nativescript;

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
        // Checked by RunScriptStringTests.js. Has to run from here: a call made from a spec
        // already has a V8 context entered.
        [nativescript runScriptString:@"globalThis.__runScriptStringResult = [1, 2, 3].map(x => x * 2).join();"
                              runLoop:NO];
        [nativescript runMainApplication];

        return 0;
    }
}
