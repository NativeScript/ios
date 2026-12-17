#include "utils.h"
#include <Foundation/Foundation.h>
#include <MobileCoreServices/MobileCoreServices.h>
#include <codecvt>
#include <locale>
#include <tuple>
#include "Helpers.h"
#include "JsV8InspectorClient.h"
#include "ns/JsError.h"
#include "ns/loader/CommonJs.h"
#include "ns/loader/LoaderState.h"

using namespace v8;

std::string v8_inspector::GetMIMEType(std::string filePath) {
  NSString* nsFilePath = [NSString stringWithUTF8String:filePath.c_str()];
  NSString* fullPath = [nsFilePath stringByExpandingTildeInPath];

  NSFileManager* fileManager = [NSFileManager defaultManager];
  BOOL isDirectory;
  if (![fileManager fileExistsAtPath:fullPath isDirectory:&isDirectory] || isDirectory) {
    return std::string();
  }

  NSString* fileExtension = [fullPath pathExtension];
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  CFStringRef uti = UTTypeCreatePreferredIdentifierForTag(kUTTagClassFilenameExtension,
                                                          (__bridge CFStringRef)fileExtension, nil);
  if (uti == nil) {
    return std::string();
  }

  NSString* mimeType =
      (__bridge NSString*)UTTypeCopyPreferredTagWithClass(uti, kUTTagClassMIMEType);
  if (mimeType == nil) {
    return std::string();
  }

  std::string result = [mimeType UTF8String];
  return result;
}

std::string v8_inspector::ToStdString(const StringView& value) {
  // Build the std::u16string directly. The previous version went via
  // std::vector<uint16_t> + a copy-construct into u16string, which on
  // Xcode 26.x's libc++ tripped the `char_traits<unsigned short>`
  // deprecation through the construct-from-iterator path. Writing
  // char16_t straight into the destination avoids the
  // non-standard char-traits specialization entirely.
  std::u16string value16;
  value16.resize(value.length());
  for (size_t i = 0; i < value.length(); i++) {
    if (value.is8Bit()) {
      value16[i] = static_cast<char16_t>(value.characters8()[i]);
    } else {
      value16[i] = static_cast<char16_t>(value.characters16()[i]);
    }
  }

#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
  // FIXME: std::codecvt_utf8_utf16 is deprecated
  std::wstring_convert<std::codecvt_utf8_utf16<char16_t>, char16_t> convert;
  std::string result = convert.to_bytes(value16);

  return result;
}

Local<v8::Function> v8_inspector::GetDebuggerFunction(Local<Context> context, std::string domain,
                                                      std::string functionName,
                                                      Local<Object>& domainDebugger) {
  auto it = JsV8InspectorClient::Domains.find(domain);
  if (it == JsV8InspectorClient::Domains.end()) {
    return Local<v8::Function>();
  }

  Isolate* isolate = v8::Isolate::GetCurrent();
  domainDebugger = it->second->Get(isolate);

  Local<Value> value;
  bool success =
      domainDebugger->Get(context, tns::ToV8String(isolate, functionName)).ToLocal(&value);
  if (success && !value.IsEmpty() && value->IsFunction()) {
    return value.As<v8::Function>();
  }

  return Local<v8::Function>();
}

Local<v8::Function> v8_inspector::GetDebuggerFunctionFromObject(Local<Context> context,
                                                                const Local<Object>& object,
                                                                Local<Object>& domainDebugger) {
  Isolate* isolate = v8::Isolate::GetCurrent();
  auto method = object->Get(context, tns::ToV8String(isolate, "method")).ToLocalChecked();
  auto methodString = tns::ToString(isolate, method);
  auto domainSeparatorIndex = methodString.find(".");
  auto domain = methodString.substr(0, domainSeparatorIndex);
  auto domainMethod = methodString.substr(domainSeparatorIndex + 1, methodString.size());

  if (domain.size() > 0) {
    return v8_inspector::GetDebuggerFunction(context, domain, domainMethod, domainDebugger);
  }

  return Local<v8::Function>();
}

void v8_inspector::InstallConsoleRequire(Local<Context> context, Local<Object> commandLineAPI) {
  namespace loader = nativescript::common::loader;
  Isolate* isolate = Isolate::GetCurrent();
  const std::shared_ptr<const nativescript::common::LoaderConfig> config =
      loader::CaptureLoaderConfig(isolate);
  if (config == nullptr || loader::IsClosing(isolate)) {
    return;
  }
  HandleScope scope(isolate);
  TryCatch tc(isolate);
  try {
    Local<v8::Function> require = loader::RequireFunctionFor(
        context, config->appRoot,
        loader::ModuleEvaluationOptions::Require(loader::ModuleEvaluationPolicy::kSyncStrict));
    std::ignore =
        commandLineAPI->CreateDataProperty(context, tns::ToV8String(isolate, "require"), require);
  } catch (const nativescript::common::JsError&) {
  } catch (const nativescript::common::Terminated&) {
  }
}
