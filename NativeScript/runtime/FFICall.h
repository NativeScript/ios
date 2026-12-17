#ifndef FFICall_h
#define FFICall_h

#include <malloc/malloc.h>

#include <map>
#include <memory>

#include "DataWrapper.h"
#include "Metadata.h"
#include "libffi.h"
#include "robin_hood.h"

namespace tns {

class BaseCall {
 public:
  BaseCall(uint8_t* buffer, size_t returnOffset = 0)
      : buffer_(buffer), returnOffset_(returnOffset) {}

  ~BaseCall() {}

  inline void* ResultBuffer() { return this->buffer_ + this->returnOffset_; }

  template <typename T>
  inline T& GetResult() {
    return *static_cast<T*>(this->ResultBuffer());
  }

 protected:
  uint8_t* buffer_;
  size_t returnOffset_;
};

class ParametrizedCall {
 public:
  ParametrizedCall(ffi_cif* cif) : Cif(cif), ReturnOffset(0), StackSize(0) {
    unsigned int argsCount = cif->nargs;
    this->StackSize = 0;

    if (argsCount > 0) {
      // compute total bytes = number of pointers × size of a pointer
      size_t needed = sizeof(void*) * static_cast<size_t>(argsCount);
      this->StackSize = malloc_good_size(needed);
    }

    this->ReturnOffset = this->StackSize;

    this->StackSize +=
        malloc_good_size(std::max(cif->rtype->size, sizeof(ffi_arg)));

    this->ArgValueOffsets.reserve(argsCount);
    for (size_t i = 0; i < argsCount; i++) {
      this->ArgValueOffsets.push_back(this->StackSize);
      ffi_type* argType = cif->arg_types[i];
      this->StackSize +=
          malloc_good_size(std::max(argType->size, sizeof(ffi_arg)));
    }
  }

  static ParametrizedCall* Get(const TypeEncoding* typeEncoding,
                               const int initialParameterIndex,
                               const int argsCount);

  ffi_cif* Cif;
  size_t ReturnOffset;
  size_t StackSize;
  std::vector<size_t> ArgValueOffsets;

 private:
  static robin_hood::unordered_map<const TypeEncoding*, ParametrizedCall*>
      callsCache_;
  static SpinMutex callsCacheMutex_;
};

class FFICall : public BaseCall {
 public:
  FFICall(ParametrizedCall* parametrizedCall) : BaseCall(nullptr) {
    this->returnOffset_ = parametrizedCall->ReturnOffset;
    this->useDynamicBuffer_ = parametrizedCall->StackSize > 512;
    if (this->useDynamicBuffer_) {
      this->buffer_ =
          reinterpret_cast<uint8_t*>(malloc(parametrizedCall->StackSize));
    } else {
      this->buffer_ = reinterpret_cast<uint8_t*>(this->staticBuffer);
    }

    this->argsArray_ = reinterpret_cast<void**>(this->buffer_);
    for (size_t i = 0; i < parametrizedCall->Cif->nargs; i++) {
      this->argsArray_[i] =
          this->buffer_ + parametrizedCall->ArgValueOffsets[i];
    }
  }

  ~FFICall() {
    if (this->argumentsToRelease_ != 0) {
      this->ReleaseArguments();
    }
    if (this->useDynamicBuffer_) {
      free(this->buffer_);
    }
  }

  /**
   When calling this, always make another call to DisposeFFIType with the same
   parameters
   */
  static ffi_type* GetArgumentType(const TypeEncoding* typeEncoding,
                                   bool isStructMember = false);
  static void DisposeFFIType(ffi_type* type, const TypeEncoding* typeEncoding);
  // The returned reference points into a process-wide cache that is never
  // pruned, so it stays valid for the lifetime of the process.
  static const StructInfo& GetStructInfo(const StructMeta* structMeta,
                                         std::string structName = "");
  static const StructInfo& GetStructInfo(size_t fieldsCount,
                                         const TypeEncoding* fieldEncoding,
                                         const String* fieldNames,
                                         std::string structName = "");

  inline void* ArgumentBuffer(unsigned index) {
    return this->argsArray_[index];
  }

  inline void** ArgsArray() { return this->argsArray_; }

  // Releases the object argument at `index` along with this call, which
  // outlives the conversion of its result: that may be the argument itself.
  inline void ReleaseArgumentWhenDone(unsigned index) {
    this->argumentsToRelease_ |= uint64_t{1} << index;
  }
  static inline bool CanReleaseArgument(unsigned index) { return index < 64; }

 private:
  void ReleaseArguments();

  static robin_hood::unordered_map<std::string, std::unique_ptr<StructInfo>>
      structInfosCache_;
  static SpinMutex structInfosCacheMutex_;
  void** argsArray_;
  bool useDynamicBuffer_;
  // Bit i stands for argument i.
  uint64_t argumentsToRelease_ = 0;
  uint8_t staticBuffer[512];
};

}  // namespace tns

#endif /* FFICall_h */
