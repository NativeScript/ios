#include "SymbolLoader.h"
#include <Foundation/Foundation.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <os/log.h>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <mutex>
#include "InlineFunctionTable.h"
#include "UnfairLock.h"

namespace tns {

// Unified logging: create a dedicated log for the SymbolLoader
static os_log_t ns_symbolloader_log() {
    // Function-local static initialization is thread-safe in C++11+.
    static os_log_t log = os_log_create("@nativescript/ios", "SymbolLoader");
    return log;
}

// Changes whenever dyld loads an image.
static uint64_t loadedImagesGeneration() {
  static std::atomic<uint64_t> generation{0};
  static const bool registered = [] {
    _dyld_register_func_for_add_image([](const struct mach_header*, intptr_t) {
      generation.fetch_add(1, std::memory_order_release);
    });
    return true;
  }();
  (void)registered;
  return generation.load(std::memory_order_acquire);
}

class SymbolResolver {
 public:
  virtual void* loadFunctionSymbol(const char* symbolName) = 0;
  virtual void* loadDataSymbol(const char* symbolName) = 0;
  virtual bool load() = 0;
  virtual bool isLoaded() = 0;
  virtual ~SymbolResolver() {}
};

class CFBundleSymbolResolver : public SymbolResolver {
 public:
  CFBundleSymbolResolver(CFBundleRef bundle) : _bundle(bundle) {}

  virtual void* loadFunctionSymbol(const char* symbolName) override {
    CFStringRef cfName = CFStringCreateWithCStringNoCopy(kCFAllocatorDefault, symbolName,
                                                         kCFStringEncodingUTF8, kCFAllocatorNull);
    void* functionPointer = CFBundleGetFunctionPointerForName(this->_bundle, cfName);
    CFRelease(cfName);
    return functionPointer;
  }

  virtual void* loadDataSymbol(const char* symbolName) override {
    CFStringRef cfName = CFStringCreateWithCStringNoCopy(kCFAllocatorDefault, symbolName,
                                                         kCFStringEncodingUTF8, kCFAllocatorNull);
    void* dataPointer = CFBundleGetDataPointerForName(this->_bundle, cfName);
    CFRelease(cfName);
    return dataPointer;
  }

  virtual bool load() override {
    if (_loaded.load(std::memory_order_acquire)) {
      return true;
    }
    CFErrorRef error = nullptr;
    bool loaded = CFBundleLoadExecutableAndReturnError(this->_bundle, &error);
    if (error) {
      os_log_error(ns_symbolloader_log(), "%{public}s", [[(NSError*)error localizedDescription] UTF8String]);
    }

    if (loaded) {
      _loaded.store(true, std::memory_order_release);
    }
    return loaded;
  }

  virtual bool isLoaded() override {
    if (_loaded.load(std::memory_order_acquire)) {
      return true;
    }
    // A miss makes dyld search the file system, and a binding can ask about
    // every member of the framework.
    uint64_t generation = loadedImagesGeneration();
    if (_unloadedGeneration.load(std::memory_order_relaxed) == generation) {
      return false;
    }
    // CFBundleIsExecutableLoaded misses a framework that was loaded as another
    // one's dependency.
    void* handle = dlopen(this->executablePath().UTF8String, RTLD_LAZY | RTLD_NOLOAD);
    if (handle == nullptr) {
      _unloadedGeneration.store(generation, std::memory_order_relaxed);
      return false;
    }
    dlclose(handle);
    _loaded.store(true, std::memory_order_release);
    return true;
  }

 private:
  // Not CFBundleCopyExecutableURL, which needs the file: in the dyld shared
  // cache there is none.
  NSString* executablePath() const {
    CFURLRef url = CFBundleCopyBundleURL(this->_bundle);
    NSString* path = [(NSURL*)url path];
    CFRelease(url);
    return
        [path stringByAppendingPathComponent:path.lastPathComponent.stringByDeletingPathExtension];
  }

  CFBundleRef _bundle;
  std::atomic<bool> _loaded{false};
  // The loadedImagesGeneration() at which the framework was last not loaded.
  std::atomic<uint64_t> _unloadedGeneration{UINT64_MAX};
};

class DlSymbolResolver : public SymbolResolver {
 public:
  DlSymbolResolver(void* libraryHandle) : _libraryHandle(libraryHandle) {}

  virtual void* loadFunctionSymbol(const char* symbolName) override {
    return dlsym(this->_libraryHandle, symbolName);
  }

  virtual void* loadDataSymbol(const char* symbolName) override {
    return dlsym(this->_libraryHandle, symbolName);
  }

  virtual bool load() override { return !!this->_libraryHandle; }

  virtual bool isLoaded() override { return !!this->_libraryHandle; }

 private:
  void* _libraryHandle;
};

#if !TARGET_IPHONE_SIMULATOR
// Mac Catalyst, or an iOS app running on an Apple silicon Mac ("Designed for iPad").
static bool isRunningOnMac() {
  static const bool runningOnMac = [] {
    NSProcessInfo* info = [NSProcessInfo processInfo];
    if (info.isMacCatalystApp) {
      return true;
    }
    if (@available(iOS 14.0, *)) {
      return (bool)info.isiOSAppOnMac;
    }
    return false;
  }();
  return runningOnMac;
}
#endif

SymbolLoader& SymbolLoader::instance() {
  static SymbolLoader loader;
  return loader;
}

// Guards _cache. The resolvers themselves stay usable outside the lock: they
// are heap-allocated, owned by the map, and never erased.
static UnfairMutex cacheMutex;

SymbolResolver* SymbolLoader::resolveModule(const ModuleMeta* module) {
  if (!module) {
    return nullptr;
  }

  {
    std::lock_guard<UnfairMutex> lock(cacheMutex);
    auto it = this->_cache.find(module);
    if (it != this->_cache.end()) {
      return it->second.get();
    }
  }

  std::unique_ptr<SymbolResolver> resolver;
  if (module->isFramework()) {
    NSString* frameworkPathStr = [NSString stringWithFormat:@"%s.framework", module->getName()];
    CFBundleRef bundle = nullptr;
    NSURL* baseUrl = nil;
    if (module->isSystem()) {
#if TARGET_IPHONE_SIMULATOR
      NSBundle* foundation = [NSBundle bundleForClass:[NSString class]];
      NSString* foundationPath = [foundation bundlePath];
      NSString* basePathStr = [foundationPath
          substringToIndex:[foundationPath rangeOfString:@"Foundation.framework"].location];
      baseUrl = [NSURL fileURLWithPath:basePathStr isDirectory:YES];
#else
      // On a Mac the iOS frameworks live under /System/iOSSupport; a /System/Library copy
      // is the macOS variant or lacks the iOS symbols. Frameworks shared with macOS
      // (Foundation, CoreGraphics, ...) exist only under /System/Library.
      if (isRunningOnMac()) {
        NSURL* iOSSupportUrl =
            [NSURL fileURLWithPath:@"/System/iOSSupport/System/Library/Frameworks"
                       isDirectory:YES];
        NSURL* bundleUrl = [NSURL URLWithString:frameworkPathStr relativeToURL:iOSSupportUrl];
        bundle = CFBundleCreate(kCFAllocatorDefault, (CFURLRef)bundleUrl);
      }
      baseUrl = [NSURL fileURLWithPath:@"/System/Library/Frameworks" isDirectory:YES];
#endif
    } else {
      baseUrl = [[NSBundle mainBundle] privateFrameworksURL];
    }

    if (!bundle) {
      NSURL* bundleUrl = [NSURL URLWithString:frameworkPathStr relativeToURL:baseUrl];
      bundle = CFBundleCreate(kCFAllocatorDefault, (CFURLRef)bundleUrl);
    }
    if (bundle) {
      resolver = std::make_unique<CFBundleSymbolResolver>(bundle);
    }
  } else if (module->libraries->count == 1) {
    if (module->isSystem()) {
      // NSObject is in /usr/lib/libobjc.dylib, so we get that
      NSString* libsPath = [[NSBundle bundleForClass:[NSObject class]] bundlePath];
      NSString* libraryPath =
          [NSString stringWithFormat:@"%@/lib%s.dylib", libsPath,
                                     module->libraries->first()->value().getName()];

      if (void* library = dlopen(libraryPath.UTF8String, RTLD_LAZY | RTLD_LOCAL)) {
        resolver = std::make_unique<DlSymbolResolver>(library);
      } else if (const char* libraryError = dlerror()) {
        os_log_debug(ns_symbolloader_log(), "NativeScript could not load library %{public}s, error: %{public}s", libraryPath.UTF8String, libraryError);
      }
    }
  }

  // The lock is not held across CFBundleCreate/dlopen above — dlopen runs
  // image initializers that could call back into the loader. On a lost race
  // the first cached resolver wins and the duplicate is destroyed.
  std::lock_guard<UnfairMutex> lock(cacheMutex);
  return this->_cache.emplace(module, std::move(resolver)).first->second.get();
}

static void* loadInlineFunction(const char* name) {
  const TNSInlineFunction* end = TNSInlineFunctions + TNSInlineFunctionCount;
  const TNSInlineFunction* it = std::lower_bound(
      TNSInlineFunctions, end, name, [](const TNSInlineFunction& entry, const char* name) {
        return strcmp(entry.name, name) < 0;
      });
  return it != end && strcmp(it->name, name) == 0 ? it->function : nullptr;
}

void* SymbolLoader::loadFunctionSymbol(const ModuleMeta* module, const char* symbolName) {
  // The table holds SDK functions only; a non-system module's function of the
  // same name is its own.
  if (module != nullptr && module->isSystem()) {
    if (void* inlineFunction = loadInlineFunction(symbolName)) {
      return inlineFunction;
    }
  }

  if (auto resolver = this->resolveModule(module)) {
    return resolver->loadFunctionSymbol(symbolName);
  }

  return dlsym(RTLD_DEFAULT, symbolName);
}

void* SymbolLoader::loadDataSymbol(const ModuleMeta* module, const char* symbolName) {
  if (auto resolver = this->resolveModule(module)) {
    return resolver->loadDataSymbol(symbolName);
  }

  return dlsym(RTLD_DEFAULT, symbolName);
}

bool SymbolLoader::ensureModule(const ModuleMeta* module) {
  if (auto resolver = this->resolveModule(module)) {
    return resolver->load();
  }

  return false;
}

bool SymbolLoader::isUnloadedSystemFramework(const ModuleMeta* module) {
  // Resolving a library module, unlike a framework, loads it.
  if (!module || !module->isFramework() || !module->isSystem()) {
    return false;
  }
  SymbolResolver* resolver = this->resolveModule(module);
  return resolver != nullptr && !resolver->isLoaded();
}
}
