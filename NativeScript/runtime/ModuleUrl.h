#pragma once

#include <string>

#include "ns/LoaderConfig.h"
#include "ns/loader/ModuleIdentity.h"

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
using nativescript::common::platform::Loader;

struct ModuleUrl {
  bool parsed = false;
  bool http = false;  // the scheme is http or https
  std::string href;
};

// `input` parsed with the WHATWG URL parser (the one behind JS `new URL()`):
// as an absolute URL when `base` is empty, otherwise as a path- or
// scheme-relative reference against `base`.
//
// An http(s) result keeps its authority as written by whichever string
// supplied it: tooling compares module URLs against the origin string it was
// configured with, so that spelling is part of a module's identity. The
// parser's own href is used whenever the written authority would not name the
// same URL.
ModuleUrl ParseModuleUrl(const std::string& input, const std::string& base);

// The spelling the loader gives `input` as an absolute http(s) module URL:
// ParseModuleUrl's href; `input` itself when the parser rejects it but it is
// spelled as an HTTP key (fail closed: it stays HTTP); empty when `input` is
// not an http(s) URL.
std::string NormalizeHttpModuleUrl(const std::string& input);

// The WHATWG origin (`scheme://host[:port]`, default port omitted, host
// lowercased) of an absolute http(s) URL; empty for anything else. Never part
// of a module's identity, which keeps the authority as written.
std::string HttpUrlOrigin(const std::string& url);

// The key the blob URL store is looked up by for `input`, per the File API's
// blob URL resolution: the URL serialized without its fragment, a query kept.
// Empty when `input` is not an absolute blob: URL.
std::string BlobStoreUrl(const std::string& input);

}  // namespace tns
