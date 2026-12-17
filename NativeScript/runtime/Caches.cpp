#include "Caches.h"

#include <atomic>

#include "Constants.h"
#include "NativeScriptException.h"

using namespace v8;

namespace tns {

Caches::Caches(Isolate* isolate, const int& isolateId)
    : PromiseRejections(std::make_unique<PromiseRejectionTracker>(isolate)),
      isolate_(isolate),
      tearingDown_(isolateId == -1),
      gate_(isolateId == -1 ? IsolateGate::Closed()
                            : new IsolateGate(isolateId)) {}

Caches::~Caches() {
  // Subsystem state may hold v8 handles and reference the core caches below;
  // destroy it first, while both are still intact.
  this->stateSlots_.clear();

  this->Prototypes.clear();
  this->ClassPrototypes.clear();
  this->CtorFuncTemplates.clear();
  this->CtorFuncs.clear();
  this->ProtocolCtorFuncs.clear();
  this->PrimitiveInteropTypes.clear();
  this->CFunctions.clear();

  this->Instances.clear();
  this->PointerInstances.clear();
  this->cacheBoundObjects_.clear();
}

size_t Caches::NextStateSlotIndex() {
  static std::atomic<size_t> nextIndex{0};
  return nextIndex.fetch_add(1, std::memory_order_relaxed);
}

void Caches::Remove(v8::Isolate* isolate) {
  auto cache = isolate->GetData(Constants::CACHES_ISOLATE_SLOT);
  isolate->SetData(Constants::CACHES_ISOLATE_SLOT, nullptr);
  if (cache != nullptr) {
    delete reinterpret_cast<std::shared_ptr<Caches>*>(cache);
  }
}

void Caches::SetContext(Local<Context> context) {
  this->context_ =
      std::make_shared<Persistent<Context>>(this->isolate_, context);
}

Local<Context> Caches::GetContext() {
  return this->context_->Get(this->isolate_);
}

std::shared_ptr<ConcurrentMap<std::string, const Meta*>> Caches::Metadata =
    std::make_shared<ConcurrentMap<std::string, const Meta*>>();
std::shared_ptr<ConcurrentMap<int, std::shared_ptr<Caches::WorkerState>>>
    Caches::Workers = std::make_shared<
        ConcurrentMap<int, std::shared_ptr<Caches::WorkerState>>>();

}  // namespace tns
