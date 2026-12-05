#ifndef RuntimeConfig_h
#define RuntimeConfig_h

#include <sys/types.h>
#include <string>

struct RuntimeConfig {
    std::string BaseDir;
    std::string ApplicationPath;
    void* MetadataPtr;
    bool IsDebug;
    bool LogToSystemConsole;
};

extern struct RuntimeConfig RuntimeConfig;

namespace tns {

// Rebuilds the runtime-common LoaderConfig from RuntimeConfig. Call whenever
// RuntimeConfig is written, before the main runtime that reads it starts.
void RefreshLoaderConfig();

}  // namespace tns

#endif /* RuntimeConfig_h */
