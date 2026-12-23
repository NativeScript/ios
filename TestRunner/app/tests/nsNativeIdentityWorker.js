// Touches every entry through its namespace before the global, so the
// namespace path is the one that first creates each value in this isolate.
var nsNative = require("ns:native");
var ns = nsNative.namespace("ns:native/ios/TestFixtures");

var mismatches = [];
function check(name, viaNamespace, viaGlobal) {
    if (viaNamespace !== viaGlobal) {
        mismatches.push(name);
    }
}
var api = ns.TNSApi;
var protocol = ns.TNSBaseProtocol1;
var fn = ns.functionWithInt;
var struct = ns.TNSSimpleStruct;
var enumeration = ns.TNSOptions;
var resolved = nsNative.resolve("ns:native/ios/TestFixtures/TNSEnums");
check("TNSApi", api, TNSApi);
check("TNSBaseProtocol1", protocol, TNSBaseProtocol1);
check("functionWithInt", fn, functionWithInt);
check("TNSSimpleStruct", struct, TNSSimpleStruct);
check("TNSOptions", enumeration, TNSOptions);
check("TNSEnums", resolved, TNSEnums);
check("require", require("ns:native/ios/TestFixtures"), ns);

check("UIKit re-export", nsNative.namespace("ns:native/ios/UIKit").NSString, NSString);

// Like every other member, unaffected by a write to the global.
var makeRect = CGRectMake;
globalThis.CGRectMake = function () {};
check("CGRectMake", nsNative.namespace("ns:native/ios/CoreGraphics").CGRectMake, makeRect);

self.postMessage({ mismatches: mismatches, missIsUndefined: ns.TNSNoSuchSymbol === undefined });
