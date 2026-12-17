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

// With the isolate locked and entered. False when JS threw; `pendingThrow`
// then holds what the boundary reports, if anything.
static bool ReadCount(IsolateWrapper* wrapper, Local<Object> object, NSUInteger* result,
                      NSException* __strong* pendingThrow) {
  Isolate* isolate = wrapper->Isolate();
  if (object->IsArray()) {
    *result = object.As<v8::Array>()->Length();
    return true;
  }
  Local<Context> context = wrapper->GetCache()->GetContext();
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
    if (!pin || !wrapper_->IsAlive()) {
      return 0;
    }
    v8::Locker locker(isolate);
    if (!wrapper_->IsValid()) {
      return 0;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);

    Local<Object> object = self->object_->Get(isolate).As<Object>();
    if (!ReadCount(wrapper_, object, &result, &pendingThrow)) {
      result = 0;
    }
  }
  if (pendingThrow != nil) {
    @throw pendingThrow;
  }
  return result;
}

- (id)objectAtIndex:(NSUInteger)index {
  auto isolate = wrapper_->Isolate();
  id result = nil;
  NSException* __strong pendingThrow = nil;
  {
    IsolatePin pin = wrapper_->Pin();
    if (!pin || !wrapper_->IsAlive()) {
      return nil;
    }
    v8::Locker locker(isolate);
    if (!wrapper_->IsValid()) {
      return nil;
    }
    Isolate::Scope isolate_scope(isolate);
    HandleScope handle_scope(isolate);

    Local<Object> object = self->object_->Get(isolate).As<Object>();
    NSUInteger count = 0;
    // Out of bounds: return the adapter default rather than aborting.
    if (ReadCount(wrapper_, object, &count, &pendingThrow) && index < count) {
      Local<Context> context = wrapper_->GetCache()->GetContext();
      Local<Value> item;
      TryCatch tc(isolate);
      if (!object->Get(context, (uint)index).ToLocal(&item)) {
        NSException* ex = ArgConverter::HandleBoundaryException(context, tc);
        if (ex != nil) {
          pendingThrow = ex;
        }
      } else if (!item->IsNullOrUndefined()) {
        try {
          result = Interop::ToObject(context, item);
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
  return result;
}

- (void)dealloc {
  // Reached from a thread that may not wait for this adapter's isolate, the
  // teardown below runs on that isolate's thread instead; the object stays
  // allocated until then.
  if (wrapper_->HandOffTeardown([self]() { [self dealloc]; })) {
    return;
  }
  {
    IsolatePin pin = wrapper_->Pin();
    if (pin) {
      auto isolate = wrapper_->Isolate();
      v8::Locker locker(isolate);
      // Validity is not the test: until the teardown closes the gate it can
      // still reach the claim through the JS object, so it is detached under
      // the Locker even once the isolate is invalidated.
      if (!wrapper_->IsTornDown()) {
        Isolate::Scope isolate_scope(isolate);
        HandleScope handle_scope(isolate);
        wrapper_->GetCache()->Instances.erase(self);
        // Detach only a claim that is still the one we attached: marshalling
        // the object once this adapter's last release has started detaches
        // it, and whatever else sits in the field belongs to another owner.
        if (dataWrapper_ != nullptr) {
          Local<Value> value = self->object_->Get(isolate);
          if (tns::GetValue(isolate, value) == dataWrapper_) {
            tns::DeleteValue(isolate, value);
          }
        }
        self->object_->Reset();
      }
    }
  }
  // No other path frees an adapter claim, attached or not.
  delete dataWrapper_;
  dataWrapper_ = nullptr;
  delete wrapper_;
  self->object_ = nullptr;
  [super dealloc];
}

@end
