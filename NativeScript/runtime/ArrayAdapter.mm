#include "ArrayAdapter.h"
#include "ArgConverter.h"
#include "DataWrapper.h"
#include "Helpers.h"
#include "Interop.h"
#include "IsolateWrapper.h"
#include "NativeScriptException.h"

using namespace tns;
using namespace v8;

@implementation ArrayAdapter {
  IsolateWrapper* wrapper_;
  std::shared_ptr<Persistent<Value>> object_;
  // The wrapper this adapter attached to the JS object, or nullptr when the
  // field was already taken. The adapter owns the claim exclusively --
  // retirement paths leave adapter claims attached -- so -dealloc frees it in
  // both isolate states; the field compare below guards the isolate-alive
  // path against a slot someone else overwrote.
  ObjCDataWrapper* dataWrapper_;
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
    }
  }

  return self;
}

// With the isolate locked and `context` entered. False when JS threw;
// `pendingThrow` then holds what the boundary reports, if anything.
static bool ReadCount(Isolate* isolate, Local<Context> context, Local<Object> object,
                      NSUInteger* result, NSException* __strong* pendingThrow) {
  if (object->IsArray()) {
    *result = object.As<v8::Array>()->Length();
    return true;
  }
  Local<v8::Array> propertyNames;
  TryCatch tc(isolate);
  if (object->GetPropertyNames(context).ToLocal(&propertyNames)) {
    *result = propertyNames->Length();
    return true;
  }
  NSException* ex = ArgConverter::HandleBoundaryException(context, tc);
  if (ex != nil) {
    *pendingThrow = ex;
  }
  return false;
}

- (NSUInteger)count {
  auto isolate = wrapper_->Isolate();
  NSUInteger result = 0;
  // Scopes-before-@throw: a branded escape from the JS boundary is @thrown only
  // after the inner block's V8 scopes destruct.
  NSException* __strong pendingThrow = nil;
  {
    // Any thread may read the array, so the isolate can be torn down while
    // this one waits for the Locker; validity is checked again once it is held.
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
    // Threads other than the isolate's own have no context entered.
    Local<Context> context = cache->GetContext();
    Context::Scope context_scope(context);

    Local<Object> object = self->object_->Get(isolate).As<Object>();
    if (!ReadCount(isolate, context, object, &result, &pendingThrow)) {
      result = 0;
    }
  }
  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  return result;
}

// How many elements one Locker section reads. Another thread may take the Locker
// between two sections, but V8's Locker is not fair: a long walk can also win
// it back every time and keep the others waiting until it ends.
static constexpr NSUInteger kMaxReadsPerLock = 512;

// An NSArray never holds nil: Foundation raises or crashes on a nil element in
// -copy, +arrayWithArray: or -componentsJoinedByString:. Whatever has no
// Objective-C value (null, undefined, a hole, a failed read, an index past the
// end, or any index once the isolate is gone) reads as this instead.
static id MissingElement() { return (__bridge id)kCFNull; }

// Reads `count` elements from `start` in one Locker section. The elements carry
// the references Interop::ToObject gives them, like any -objectAtIndex: result.
// False when the isolate is gone, with nothing written.
- (bool)readObjects:(id __unsafe_unretained[])objects
               from:(NSUInteger)start
              count:(NSUInteger)count {
  auto isolate = wrapper_->Isolate();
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

    Local<Object> object = self->object_->Get(isolate).As<Object>();
    for (NSUInteger i = 0; i < count && pendingThrow == nil; i++) {
      HandleScope element_scope(isolate);
      objects[i] = MissingElement();
      // Read per element: an element's getter may shrink the array.
      NSUInteger length = 0;
      if (!ReadCount(isolate, context, object, &length, &pendingThrow) || start + i >= length) {
        continue;
      }
      Local<Value> item;
      TryCatch tc(isolate);
      if (!object->Get(context, (uint)(start + i)).ToLocal(&item)) {
        pendingThrow = ArgConverter::HandleBoundaryException(context, tc);
      } else if (!item->IsNullOrUndefined()) {
        try {
          if (id element = Interop::ToObject(context, item)) {
            objects[i] = element;
          }
        } catch (NativeScriptException& ex) {
          ex.ReThrowToV8(isolate);
        }
        if (tc.HasCaught()) {
          pendingThrow = ArgConverter::HandleBoundaryException(context, tc);
        }
      }
    }
  }
  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  return true;
}

- (id)objectAtIndex:(NSUInteger)index {
  id __unsafe_unretained result = MissingElement();
  [self readObjects:&result from:index count:1];
  return result;
}

// NSArray's implementation raises once -count reads less than the range it
// was handed, which native walks such as -description and fast enumeration
// compute from an earlier -count: JS may shrink the array, or the isolate may
// be torn down, in between. Those indexes read as -objectAtIndex: reads them.
- (void)getObjects:(id __unsafe_unretained[])objects range:(NSRange)range {
  for (NSUInteger read = 0; read < range.length;) {
    NSUInteger count = MIN(range.length - read, kMaxReadsPerLock);
    if (![self readObjects:objects + read from:range.location + read count:count]) {
      std::fill(objects + read, objects + range.length, MissingElement());
      return;
    }
    read += count;
  }
}

- (void)dealloc {
  if (!tns::TearDownAdapter(self, wrapper_, dataWrapper_, object_.get(), {object_.get()})) {
    return;
  }
  // No other path frees an adapter claim, attached or not.
  delete dataWrapper_;
  dataWrapper_ = nullptr;
  delete wrapper_;
  self->object_ = nullptr;
  [super dealloc];
}

@end
