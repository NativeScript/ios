#include "ModuleUrl.h"

#include <string_view>

#include "RuntimeConfig.h"
#include "ada/ada.h"

namespace tns {

namespace {

bool StartsWith(const std::string& s, const char* prefix) {
  const size_t n = std::char_traits<char>::length(prefix);
  return s.size() >= n && s.compare(0, n, prefix) == 0;
}

bool HasHttpScheme(const ada::url_aggregator& url) {
  return url.type == ada::scheme::type::HTTP ||
         url.type == ada::scheme::type::HTTPS;
}

// The authority (userinfo, host, port) of an absolute or scheme-relative URL
// exactly as written, or empty when `url` does not spell one plainly.
std::string WrittenAuthority(const std::string& url) {
  size_t start = 0;
  if (StartsWith(url, "//")) {
    start = 2;
  } else {
    const size_t colon = url.find(':');
    if (colon == std::string::npos || url.compare(colon, 3, "://") != 0) {
      return std::string();
    }
    start = colon + 3;
  }
  const size_t end = url.find_first_of("/?#", start);
  std::string authority =
      url.substr(start, end == std::string::npos ? end : end - start);
  for (const char c : authority) {
    if (static_cast<unsigned char>(c) <= 0x20 || c == '\\') {
      return std::string();
    }
  }
  return authority;
}

}  // namespace

bool IsHttpRegistryKey(const std::string& key) {
  if (key.compare(0, 4, "http") != 0) {
    return false;
  }
  const size_t schemeEnd = key.size() > 4 && key[4] == 's' ? 5 : 4;
  return key.compare(schemeEnd, 3, "://") == 0;
}

std::string HttpUrlOrigin(const std::string& url) {
  auto parsed = ada::parse<ada::url_aggregator>(url, nullptr);
  if (!parsed || !HasHttpScheme(*parsed)) {
    return std::string();
  }
  return parsed->get_origin();
}

ModuleUrl ParseModuleUrl(const std::string& input, const std::string& base) {
  ModuleUrl result;
  ada::result<ada::url_aggregator> url;
  if (base.empty()) {
    url = ada::parse<ada::url_aggregator>(input, nullptr);
  } else {
    auto baseUrl = ada::parse<ada::url_aggregator>(base, nullptr);
    if (!baseUrl) {
      return result;
    }
    url = ada::parse<ada::url_aggregator>(input, &baseUrl.value());
  }
  if (!url) {
    return result;
  }
  result.parsed = true;
  result.http = HasHttpScheme(*url);
  result.href = std::string(url->get_href());
  if (!result.http) {
    return result;
  }

  const std::string authority =
      WrittenAuthority(base.empty() || StartsWith(input, "//") ? input : base);
  if (authority.empty()) {
    return result;
  }
  const std::string_view href = url->get_href();
  const size_t authorityStart = url->get_protocol().size() + 2;
  const size_t pathnameStart = url->get_components().pathname_start;
  if (href.substr(authorityStart, pathnameStart - authorityStart) ==
      authority) {
    return result;
  }
  // Everything after the authority comes from the parser's own href: its
  // getters drop an empty query's '?' and an empty fragment's '#'.
  const std::string written = std::string(url->get_protocol()) + "//" +
                              authority +
                              std::string(href.substr(pathnameStart));
  auto reparsed = ada::parse<ada::url_aggregator>(written, nullptr);
  if (reparsed && reparsed->get_href() == href) {
    result.href = written;
  }
  return result;
}

std::string NormalizeHttpModuleUrl(const std::string& input) {
  // Fast reject only: the parser drops leading C0 controls and spaces, after
  // which an http(s) URL (or an HTTP key) starts with 'h' or 'H'.
  size_t first = 0;
  while (first < input.size() &&
         static_cast<unsigned char>(input[first]) <= 0x20) {
    first++;
  }
  if (first == input.size() || (input[first] != 'h' && input[first] != 'H')) {
    return std::string();
  }
  const ModuleUrl url = ParseModuleUrl(input, std::string());
  if (url.parsed) {
    return url.http ? url.href : std::string();
  }
  return IsHttpRegistryKey(input) ? input : std::string();
}

std::string BlobStoreUrl(const std::string& input) {
  // Fast reject only, as in NormalizeHttpModuleUrl.
  size_t first = 0;
  while (first < input.size() &&
         static_cast<unsigned char>(input[first]) <= 0x20) {
    first++;
  }
  if (first == input.size() || (input[first] != 'b' && input[first] != 'B')) {
    return std::string();
  }
  auto url = ada::parse<ada::url_aggregator>(input, nullptr);
  if (!url || url->get_protocol() != "blob:") {
    return std::string();
  }
  url->set_hash("");
  return std::string(url->get_href());
}

bool HasUrlScheme(const std::string& s) {
  const size_t colon = s.find(':');
  if (colon == 0 || colon == std::string::npos) {
    return false;
  }
  const size_t slash = s.find('/');
  if (slash != std::string::npos && slash < colon) {
    return false;
  }
  for (size_t i = 0; i < colon; i++) {
    const char c = s[i];
    const bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '+' || c == '-' || c == '.';
    if (!ok) {
      return false;
    }
  }
  return true;
}

std::string ReportedModuleUrl(const std::string& keyOrPath) {
  if (keyOrPath.empty()) {
    return "file:///app/";
  }
  // Before the scheme test: the loader reads strings as http(s) URLs that the
  // scheme test rejects (leading whitespace), and those must never be
  // prefixed with file://.
  const std::string http = NormalizeHttpModuleUrl(keyOrPath);
  if (!http.empty()) {
    return http;
  }
  if (HasUrlScheme(keyOrPath)) {
    return keyOrPath;
  }
  // Every occurrence, as tns::ReplaceAll removes it everywhere else; a
  // file module key's query is not part of its path and is kept whole.
  std::string path = FileModulePath(keyOrPath);
  const std::string query = keyOrPath.substr(path.size());
  const std::string& baseDir = RuntimeConfig.BaseDir;
  if (!baseDir.empty()) {
    for (size_t pos = path.find(baseDir); pos != std::string::npos;
         pos = path.find(baseDir, pos)) {
      path.erase(pos, baseDir.size());
    }
  }
  return "file://" + path + query;
}

std::string ModuleQuery(const std::string& specifier) {
  if (specifier.find('?') == std::string::npos) {
    return std::string();
  }
  static const auto base = ada::parse<ada::url_aggregator>("file:///", nullptr);
  auto url = ada::parse<ada::url_aggregator>(specifier, &base.value());
  if (url) {
    if (!url->has_search()) {
      return std::string();
    }
    const std::string_view search = url->get_search();
    return search.empty() ? std::string("?") : std::string(search);
  }
  // A specifier the parser rejects (`//host:port/x.mjs?v=1` against a file
  // base) can still name a file; its query must not be lost, or two queries
  // would share one instance.
  const size_t query = specifier.find('?');
  const size_t fragment = specifier.find('#');
  if (fragment != std::string::npos && fragment < query) {
    return std::string();
  }
  return specifier.substr(
      query, fragment == std::string::npos ? fragment : fragment - query);
}

std::string FileModulePath(const std::string& keyOrUrl) {
  // The inverse of ReportedModuleUrl's spelling, which writes the path
  // verbatim (not percent-encoded, so a '#' is part of it) after `file://`
  // and appends only a key's query.
  if (StartsWith(keyOrUrl, "file://")) {
    const std::string rest =
        keyOrUrl.substr(std::char_traits<char>::length("file://"));
    return rest.substr(0, rest.find('?'));
  }
  if (keyOrUrl.empty() || HasUrlScheme(keyOrUrl) ||
      IsHttpRegistryKey(keyOrUrl)) {
    return std::string();
  }
  return keyOrUrl.substr(0, keyOrUrl.find('?'));
}

}  // namespace tns
