#pragma once

#include <string>

#include "ns/LoaderConfig.h"
#include "ns/loader/ModuleIdentity.h"

// ns/Platform.h declares a function named Log, which Helpers.h, often included
// first, defines as a macro.
#pragma push_macro("Log")
#undef Log
#include "ns/Platform.h"
#pragma pop_macro("Log")

namespace tns {

using nativescript::common::loader::CanonicalFilePath;
using nativescript::common::loader::FileUrlToPath;
using nativescript::common::loader::HasUrlScheme;
using nativescript::common::loader::ImportMetaFor;
using nativescript::common::loader::ImportMetaStrings;
using nativescript::common::loader::IsHttpRegistryKey;
using nativescript::common::loader::KeyPath;
using nativescript::common::loader::ModuleQuery;
using nativescript::common::loader::OriginToPath;
using nativescript::common::loader::ReportedModuleUrl;
using nativescript::common::platform::BlobStoreUrl;
using nativescript::common::platform::HttpUrlOrigin;
using nativescript::common::platform::ModuleUrl;
using nativescript::common::platform::NormalizeHttpModuleUrl;
using nativescript::common::platform::ParseModuleUrl;

}  // namespace tns
