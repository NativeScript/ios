"use strict";

// The `ns:interop/ios` builtin module (also reachable as `ns:interop/visionos`,
// `ns:interop/tvos` and `ns:interop/macos`): the Apple-only interop helpers and
// the Objective-C types. See docs/ns-builtin-modules.md.

const { adopt, bufferFromData, loadFramework, types } = binding;
const { ObjectFreeze } = primordials;

exports.adopt = adopt;
exports.bufferFromData = bufferFromData;
exports.loadFramework = loadFramework;
exports.types = ObjectFreeze(types);
ObjectFreeze(exports);
