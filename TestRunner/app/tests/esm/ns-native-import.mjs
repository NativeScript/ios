// Static `import` of a namespace, so the ES module resolve callback is
// exercised too (dynamic import() has its own fast path).
import fixtures from "ns:native/ios/TestFixtures";
import visionosFixtures from "ns:native/visionos/TestFixtures";
import * as fixturesNamespace from "ns:native/ios/TestFixtures";
import { resolve } from "ns:native";

const api = fixtures.TNSApi;
const resolved = resolve("ns:native/ios/TestFixtures/TNSSimpleStruct");

export { fixtures, visionosFixtures, fixturesNamespace, api, resolved };
