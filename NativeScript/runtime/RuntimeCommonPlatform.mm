// The link-time platform functions of the runtime-common core.
//
// ns/Platform.h declares a function named Log, which Helpers.h defines as a
// macro, so it is included first and the definition below names it in
// parentheses.
#include "ns/Platform.h"
#include "ns/http/ModuleTransport.h"

#import <Foundation/Foundation.h>

#include <string>
#include <string_view>

#include "Helpers.h"
#include "HttpLoader.h"
#include "ModuleUrl.h"
#include "Runtime.h"
#include "RuntimeConfig.h"

namespace nativescript::common::platform {

namespace {

tns::LogCategory ToLogCategory(TraceCategory category) {
  switch (category) {
    case TraceCategory::kEsm:
      return tns::LogCategory::Esm;
    case TraceCategory::kFetch:
      return tns::LogCategory::Fetch;
  }
  return tns::LogCategory::Esm;
}

}  // namespace

void(Log)(std::string_view message) {
  const std::string line(message);
  Log(@"%s", line.c_str());
}

bool TraceEnabled(TraceCategory category) {
  return tns::LogCategoryEnabled(ToLogCategory(category));
}

void Trace(TraceCategory category, std::string_view message) {
  const tns::LogCategory logCategory = ToLogCategory(category);
  if (tns::LogCategoryEnabled(logCategory)) {
    const std::string line(message);
    tns::EmitDebugLog(logCategory, "%s", line.c_str());
  }
}

std::string NormalizeHttpModuleUrl(const std::string& input) {
  return tns::NormalizeHttpModuleUrl(input);
}

std::string HttpUrlOrigin(const std::string& url) { return tns::HttpUrlOrigin(url); }

// Runs once, under the core's state mutex, on whichever thread first needs the
// loader; it reads app config and launch arguments only.
http::HttpLoaderConfig ReadHttpLoaderConfig() {
  http::HttpLoaderConfig config;
  config.isDebug = RuntimeConfig.IsDebug;
  @autoreleasepool {
    id security = tns::Runtime::GetAppConfigValue("security");
    if ([security isKindOfClass:[NSDictionary class]]) {
      id allowRemote = ((NSDictionary*)security)[@"allowRemoteModules"];
      if ([allowRemote respondsToSelector:@selector(boolValue)]) {
        config.allowRemoteModules = [allowRemote boolValue];
      }
      config.remoteModuleAllowlist =
          tns::RemoteModuleAllowlistItems(((NSDictionary*)security)[@"remoteModuleAllowlist"]);
    }

    id moduleHttpCache = tns::Runtime::GetAppConfigValue("moduleHttpCache");
    if ([moduleHttpCache isKindOfClass:[NSNumber class]] && ![moduleHttpCache boolValue]) {
      config.moduleHttpCacheAtStartup = false;
    }
    if ([[NSProcessInfo processInfo].arguments containsObject:@"--nativescript-no-module-cache"]) {
      config.moduleHttpCacheAtStartup = false;
    }
  }
  return config;
}

http::ModuleTransport& HttpTransport() { return tns::ModuleHttpTransport(); }

}  // namespace nativescript::common::platform
