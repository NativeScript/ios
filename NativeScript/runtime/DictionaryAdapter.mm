#include "DictionaryAdapter.h"
#import <Foundation/NSString.h>
#include "ArgConverter.h"
#include "Caches.h"
#include "DataWrapper.h"
#include "Helpers.h"
#include "Interop.h"
#include "IsolateWrapper.h"
#include "NativeScriptException.h"

using namespace v8;
using namespace tns;

// Walks keys converted when the enumeration started, so it needs neither the
// isolate's Locker nor the adapter. It copies the adapter's wrapper: building
// one from the isolate reads the isolate, which may be disposed by then.
@interface DictionaryAdapterKeyEnumerator : NSEnumerator

- (instancetype)initWithKeys:(NSArray*)keys wrapper:(const IsolateWrapper&)wrapper;

@end

@implementation DictionaryAdapterKeyEnumerator {
  IsolateWrapper* wrapper_;
  NSArray* keys_;
  NSUInteger index_;
}

- (instancetype)initWithKeys:(NSArray*)keys wrapper:(const IsolateWrapper&)wrapper {
  self = [super init];
  if (self) {
    wrapper_ = new IsolateWrapper(wrapper);
    keys_ = [keys retain];
  }

  return self;
}

- (id)nextObject {
  // The adapter reads every value as nil once its isolate is torn down, so the
  // walk ends there rather than handing out keys without values.
  if (index_ >= [keys_ count] || !wrapper_->IsAlive()) {
    return nil;
  }
  return [keys_ objectAtIndex:index_++];
}

- (void)dealloc {
  delete wrapper_;
  [keys_ release];

  [super dealloc];
}

@end

// With the isolate locked and `context` entered. A failure to list the keys is
// reported and reads as no keys.
static NSArray* ReadKeys(Isolate* isolate, Local<Context> context, Local<Object> object) {
  Local<v8::Array> names;
  uint32_t stride = 1;
  if (object->IsMap()) {
    // Alternating keys and values.
    names = object.As<Map>()->AsArray();
    stride = 2;
  } else {
    TryCatch tc(isolate);
    if (!object->GetOwnPropertyNames(context).ToLocal(&names)) {
      // Callers hold V8 scopes, so a branded escape cannot be @thrown here.
      ArgConverter::HandleBoundaryException(context, tc);
      return @[];
    }
  }

  uint32_t length = names->Length();
  NSMutableArray* keys = [NSMutableArray arrayWithCapacity:length / stride];
  for (uint32_t i = 0; i < length; i += stride) {
    HandleScope handle_scope(isolate);
    // A Map key whose conversion to a string throws reads as "".
    TryCatch tc(isolate);
    Local<Value> name;
    if (!names->Get(context, i).ToLocal(&name)) {
      break;
    }
    [keys addObject:tns::ToNSString(isolate, name)];
  }
  return keys;
}

@implementation DictionaryAdapter {
  IsolateWrapper* wrapper_;
  std::shared_ptr<Persistent<Value>> object_;
  // The wrapper this adapter attached to the JS object, or nullptr when the
  // field was already taken. The adapter owns the claim exclusively --
  // retirement paths leave adapter claims attached -- so -dealloc frees it in
  // both isolate states; the field compare below guards the isolate-alive
  // path against a slot someone else overwrote.
  ObjCDataWrapper* dataWrapper_;
  // The Proxy target holding dataWrapper_ when object_ is a Proxy: a Proxy
  // revoked later no longer leads to it, and the claim must still be found.
  Persistent<Value>* claimTarget_;
}

- (instancetype)initWithJSObject:(Local<Object>)jsObject isolate:(Isolate*)isolate {
  if (self) {
    self->wrapper_ = new IsolateWrapper(isolate);
    self->object_ = std::make_shared<Persistent<Value>>(isolate, jsObject);
    self->wrapper_->GetCache()->Instances[self] = self->object_;
    // A JS object's internal field holds at most one wrapper, owned by whoever
    // attached it first. An adapter that finds the field taken stays detached
    // and never writes or clears it; it still reads the object through object_.
    if (tns::GetValue(isolate, jsObject) == nullptr) {
      self->dataWrapper_ = new ObjCDataWrapper(self);
      self->dataWrapper_->MarkAdapterClaim();
      tns::SetValue(isolate, jsObject, self->dataWrapper_);
      if (jsObject->IsProxy()) {
        Local<Value> target = tns::UnwrapProxy(jsObject);
        if (!target.IsEmpty()) {
          self->claimTarget_ = new Persistent<Value>(isolate, target);
        }
      }
    }
  }

  return self;
}

- (NSUInteger)count {
  Isolate* isolate = wrapper_->Isolate();
  NSUInteger result = 0;
  NSException* __strong pendingThrow = nil;
  {
    IsolatePin pin = wrapper_->Pin();
    if (!pin || (!pin.Entered() && !wrapper_->IsAlive())) {
      return 0;
    }
    v8::Locker locker(isolate);
    Caches* cache = wrapper_->LockedCache();
    if (cache == nullptr) {
      return 0;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);
    Local<Context> context = cache->GetContext();
    Context::Scope context_scope(context);

    Local<Object> obj = self->object_->Get(isolate).As<Object>();

    if (obj->IsMap()) {
      result = obj.As<Map>()->Size();
    } else {
      Local<v8::Array> properties;
      TryCatch tc(isolate);
      if (obj->GetOwnPropertyNames(context).ToLocal(&properties)) {
        result = properties->Length();
      } else {
        NSException* ex = ArgConverter::HandleBoundaryException(context, tc);
        if (ex != nil) {
          pendingThrow = ex;
        }
      }
    }
  }
  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  return result;
}

// How many values one Locker section reads. Another thread may take the Locker
// between two sections, but V8's Locker is not fair: a long walk can also win
// it back every time and keep the others waiting until it ends.
static constexpr NSUInteger kMaxReadsPerLock = 512;

// Reads the values of `count` keys in one Locker section; a key the object
// lacks reads as nil. The values carry the references Interop::ToObject gives
// them, like any -objectForKey: result. False when the isolate is gone, with
// nothing written.
- (bool)readObjects:(id __unsafe_unretained[])objects
            forKeys:(const id __unsafe_unretained[])keys
              count:(NSUInteger)count {
  Isolate* isolate = wrapper_->Isolate();
  NSException* __strong pendingThrow = nil;
  {
    IsolatePin pin = wrapper_->Pin();
    if (!pin || (!pin.Entered() && !wrapper_->IsAlive())) {
      return false;
    }
    v8::Locker locker(isolate);
    Caches* cache = wrapper_->LockedCache();
    if (cache == nullptr) {
      return false;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);

    Local<Context> context = cache->GetContext();
    Context::Scope context_scope(context);
    Local<Object> obj = self->object_->Get(isolate).As<Object>();

    for (NSUInteger i = 0; i < count && pendingThrow == nil; i++) {
      HandleScope value_scope(isolate);
      objects[i] = nil;
      Local<Value> value;
      bool got = false;
      TryCatch tc(isolate);
      if ([keys[i] isKindOfClass:[NSNumber class]]) {
        got = obj->Get(context, [keys[i] unsignedIntValue]).ToLocal(&value);
      } else if ([keys[i] isKindOfClass:[NSString class]]) {
        Local<v8::String> key = tns::ToV8String(isolate, (NSString*)keys[i]);
        got = obj->IsMap() ? obj.As<Map>()->Get(context, key).ToLocal(&value)
                           : obj->Get(context, key).ToLocal(&value);
      }
      // Any other key type reads as nil rather than aborting.

      if (got) {
        try {
          objects[i] = Interop::ToObject(context, value);
        } catch (NativeScriptException& ex) {
          ex.ReThrowToV8(isolate);
        }
      }
      if (tc.HasCaught()) {
        pendingThrow = ArgConverter::HandleBoundaryException(context, tc);
      }
    }
  }
  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  return true;
}

- (id)objectForKey:(id)aKey {
  id __unsafe_unretained result = nil;
  [self readObjects:&result forKeys:&aKey count:1];
  return result;
}

// The keys as strings, or nil when the isolate is gone.
- (NSArray*)readKeys {
  Isolate* isolate = wrapper_->Isolate();
  IsolatePin pin = wrapper_->Pin();
  if (!pin || (!pin.Entered() && !wrapper_->IsAlive())) {
    return nil;
  }
  v8::Locker locker(isolate);
  Caches* cache = wrapper_->LockedCache();
  if (cache == nullptr) {
    return nil;
  }
  Isolate::Scope isolate_scope(isolate);
  HandleScope handle_scope(isolate);
  Local<Context> context = cache->GetContext();
  Context::Scope context_scope(context);
  return ReadKeys(isolate, context, self->object_->Get(isolate).As<Object>());
}

- (NSEnumerator*)keyEnumerator {
  NSArray* keys = [self readKeys];
  if (keys == nil) {
    return nil;
  }
  return [[[DictionaryAdapterKeyEnumerator alloc] initWithKeys:keys wrapper:*wrapper_] autorelease];
}

// Foundation copies and enumerates a dictionary through this method, with a
// -count it read earlier. NSDictionary's implementation leaves the entries past
// the last key unwritten, and Foundation then reads whatever was in memory:
// JS may delete keys, or the isolate may be torn down, in between. Foundation
// also raises on a nil key or value, so here both those entries and the values
// -objectForKey: reads as nil are NSNull.
- (void)getObjects:(id __unsafe_unretained[])objects
           andKeys:(id __unsafe_unretained[])keys
             count:(NSUInteger)count {
  id null = (__bridge id)kCFNull;
  if (objects != nullptr) {
    std::fill(objects, objects + count, null);
  }
  if (keys != nullptr) {
    std::fill(keys, keys + count, null);
  }
  NSArray* allKeys = [self readKeys];
  count = MIN(count, [allKeys count]);
  if (keys != nullptr) {
    [allKeys getObjects:keys range:NSMakeRange(0, count)];
  }
  if (objects == nullptr) {
    return;
  }
  id __unsafe_unretained batch[kMaxReadsPerLock];
  for (NSUInteger read = 0; read < count;) {
    NSUInteger size = MIN(count - read, kMaxReadsPerLock);
    [allKeys getObjects:batch range:NSMakeRange(read, size)];
    if (![self readObjects:objects + read forKeys:batch count:size]) {
      return;
    }
    std::replace(objects + read, objects + read + size, static_cast<id>(nil), null);
    read += size;
  }
}

- (void)dealloc {
  if (!tns::TearDownAdapter(self, wrapper_, dataWrapper_,
                            claimTarget_ != nullptr ? claimTarget_ : object_.get(),
                            {object_.get(), claimTarget_})) {
    return;
  }
  // No other path frees an adapter claim, attached or not.
  delete dataWrapper_;
  dataWrapper_ = nullptr;
  self->object_ = nullptr;
  delete claimTarget_;
  claimTarget_ = nullptr;
  delete self->wrapper_;

  [super dealloc];
}

@end
