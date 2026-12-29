// The first class of its hierarchy this isolate uses, so its first use also
// builds UIResponder's binding.
var picker = PHPickerViewController;
postMessage({
    loaded: picker.isSubclassOfClass(UIResponder),
    optionalMember: "performClose" in UIResponder.prototype
});
