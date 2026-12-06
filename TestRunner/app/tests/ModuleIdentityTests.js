// How the loader spells a file module: import.meta, the script origin in stack
// text, and which registry key a path or file: URL names.
describe("module identity", function () {
    var nsModule = require("ns:module");
    var rel = "/tests/esm/identity-tmp";
    var fixtureDir = NSBundle.mainBundle.resourcePath + "/app" + rel;
    var urlBase = "file:///app" + rel + "/";
    // U+00E9 precomposed: file names keep the bytes they were written with.
    var spaced = "a b é.mjs";
    var hashPercent = "h#a%41.mjs";
    // Counted, and importing a sibling relatively: '#' and a percent escape,
    // then a percent escape alone. Their file: URLs spell '#' and '%' encoded.
    var hashCounted = 'hc#b%42.mjs';
    var hashCountedUrl = urlBase + 'hc%23b%2542.mjs';
    var percentOnly = 'p%43.mjs';
    var percentOnlyUrl = urlBase + 'p%2543.mjs';
    var cjs = "c d é.js";

    var metaSource =
        "export const stack = new Error(\"x\").stack;\n" +
        "export const url = import.meta.url;\n" +
        "export const dirname = import.meta.dirname;\n" +
        "export const hasFilename = \"filename\" in import.meta;\n";

    function writeFile(path, body) {
        var fileManager = NSFileManager.defaultManager;
        fileManager.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(
            NSString.stringWithString(path).stringByDeletingLastPathComponent, true, null, null);
        var data = NSString.stringWithString(body).dataUsingEncoding(NSUTF8StringEncoding);
        return fileManager.createFileAtPathContentsAttributes(path, data, null);
    }

    function removePath(path) {
        var fileManager = NSFileManager.defaultManager;
        if (fileManager.fileExistsAtPath(path)) {
            fileManager.removeItemAtPathError(path, null);
        }
    }

    function topFrame(stack) {
        return String(stack).split("\n")[1];
    }

    beforeAll(function () {
        writeFile(fixtureDir + "/" + spaced, metaSource);
        writeFile(fixtureDir + "/" + hashPercent, metaSource);
        writeFile(fixtureDir + "/" + cjs, "exports.stack = new Error(\"x\").stack;\n");
        var siblingImporter = 'export const url = import.meta.url;\n' +
            'export const loadSibling = () => import("./sibling.mjs");\n';
        writeFile(
            fixtureDir + '/' + hashCounted,
            'globalThis.__hashEvaluations = (globalThis.__hashEvaluations || 0) + 1;\n' +
                'export const evaluation = globalThis.__hashEvaluations;\n' +
                siblingImporter);
        writeFile(fixtureDir + '/' + percentOnly, siblingImporter);
        writeFile(
            fixtureDir + '/sibling.mjs',
            'export const url = import.meta.url;\n');
        writeFile(fixtureDir + "/counted.mjs",
                  "globalThis.__identityEvaluations = (globalThis.__identityEvaluations || 0) + 1;\n" +
                  "export const evaluation = globalThis.__identityEvaluations;\n");
    });

    afterAll(function () {
        removePath(fixtureDir);
    });

    describe("of an app file whose name has a space and a non-ASCII character", function () {
        var ns;
        var error;

        beforeAll(function (done) {
            import("~" + rel + "/" + spaced + "?v=1").then(function (m) {
                ns = m;
                done();
            }, function (e) {
                error = String((e && e.message) || e);
                done();
            });
        });

        it("loads", function () {
            expect(error).toBeUndefined();
        });

        it("reports import.meta.url and import.meta.dirname unencoded under file:///app", function () {
            expect(ns.url).toBe(urlBase + spaced + "?v=1");
            expect(ns.dirname).toBe("/app" + rel);
            expect(ns.hasFilename).toBe(false);
        });

        it("reports the same spelling as the script origin", function () {
            expect(topFrame(ns.stack)).toBe("    at " + urlBase + spaced + "?v=1:1:22");
        });
    });

    describe("of an app file whose name has '#' and a percent escape", function () {
        var ns;
        var error;

        beforeAll(function () {
            try {
                ns = require(fixtureDir + "/" + hashPercent);
            } catch (e) {
                error = String((e && e.message) || e);
            }
        });

        it("loads", function () {
            expect(error).toBeUndefined();
        });

        it("reports import.meta and the script origin verbatim", function () {
            expect(ns.url).toBe(urlBase + hashPercent);
            expect(ns.dirname).toBe("/app" + rel);
            expect(topFrame(ns.stack)).toBe("    at " + urlBase + hashPercent + ":1:22");
        });
    });

    it("reports a CommonJS file's script origin under file:///app", function () {
        var stack = require(fixtureDir + "/" + cjs).stack;
        expect(topFrame(stack)).toContain(urlBase + cjs + ":1:");
    });

    // /var is a symlink to /private/var on Apple platforms: one file, one key.
    describe("of a file under /private/var", function () {
        var privateDir = "/private/var/tmp/ns-module-identity-" + Date.now();
        var varDir = privateDir.substring("/private".length);
        var entry;

        beforeAll(function () {
            var written =
                writeFile(privateDir + "/entry.mjs",
                          "export const load = () => import(\"./counted.mjs\");\n") &&
                writeFile(privateDir + "/counted.mjs",
                          "globalThis.__privateVarEvaluations = (globalThis.__privateVarEvaluations || 0) + 1;\n" +
                          "export const evaluation = globalThis.__privateVarEvaluations;\n" +
                          "export const url = import.meta.url;\n");
            if (written) {
                entry = require(privateDir + "/entry.mjs");
            }
        });

        afterAll(function () {
            removePath(privateDir);
        });

        it("is invalidated by either spelling, as a path or a file: URL", function (done) {
            if (!entry) {
                pending("/private/var/tmp is not writable here");
                done();
                return;
            }
            var evaluations = [];
            var urls = [];
            function load() {
                return entry.load().then(function (ns) {
                    evaluations.push(ns.evaluation);
                    urls.push(ns.url);
                });
            }
            var spellings = [privateDir + "/counted.mjs",
                             varDir + "/counted.mjs",
                             "file://" + privateDir + "/counted.mjs",
                             "file://" + varDir + "/counted.mjs"];
            var chain = load();
            spellings.forEach(function (spelling) {
                chain = chain.then(function () {
                    nsModule.invalidateModules([spelling]);
                    return load();
                });
            });
            chain.then(function () {
                var first = evaluations[0];
                expect(evaluations).toEqual([first, first + 1, first + 2, first + 3, first + 4]);
                urls.forEach(function (url) {
                    expect(url).toBe("file://" + varDir + "/counted.mjs");
                });
                done();
            }, function (e) {
                expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
                done();
            });
        });
    });

    // file:///app/ is how JS spells an app file (its legacy import.meta.url),
    // so invalidating that URL drops the module the app root holds.
    it("invalidates an app module named by its file:///app URL", function (done) {
        var specifier = "~" + rel + "/counted.mjs";
        import(specifier).then(function (first) {
            nsModule.invalidateModules([urlBase + "counted.mjs"]);
            return import(specifier).then(function (second) {
                expect(second.evaluation).toBe(first.evaluation + 1);
                done();
            });
        }).catch(function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        });
    });

    describe(
        'of an app file whose name has \'#\' or a percent escape, imported by its file: URL',
        function() {
          function rejected(done) {
            return function(e) {
              expect('rejected: ' + String((e && e.message) || e))
                  .toBe('resolved');
              done();
            };
          }

          it('is invalidated through its own import.meta.url', function(done) {
            import(hashCountedUrl).then(function(first) {expect(first.url).toBe(urlBase + hashCounted); nsModule.invalidateModules([first.url]); return import(hashCountedUrl).then(function(second) {
                    expect(second.evaluation).toBe(first.evaluation + 1);
                    done();
                                  });}).catch(rejected(done));
          });

          it('resolves a relative import() against its own directory',
             function(done) {
               Promise.all([import(hashCountedUrl), import(percentOnlyUrl)])
                   .then(function(importers) {
                     expect(importers[1].url).toBe(urlBase + percentOnly);
                     return Promise.all(importers.map(function(importer) {
                       return importer.loadSibling();
                     }));
                   })
                   .then(function(siblings) {
                     expect(siblings[0].url).toBe(urlBase + 'sibling.mjs');
                     expect(siblings[1]).toBe(siblings[0]);
                     done();
                   })
                   .catch(rejected(done));
             });
        });

    // A file: URL names a local path only with an empty or localhost host and
    // no encoded separator or NUL.
    it("invalidates through file://localhost but not another host or an encoded '/'", function (done) {
        var specifier = "~" + rel + "/counted.mjs";
        var evaluations = [];
        function load() {
            return import(specifier).then(function (ns) {
                evaluations.push(ns.evaluation);
            });
        }
        var spellings = ["file://localhost/app" + rel + "/counted.mjs",
                         "file://otherhost/app" + rel + "/counted.mjs",
                         "file:///app" + rel + "%2Fcounted.mjs",
                         "file:///app" + rel + "/counted.mjs%00"];
        var chain = load();
        spellings.forEach(function (spelling) {
            chain = chain.then(function () {
                nsModule.invalidateModules([spelling]);
                return load();
            });
        });
        chain.then(function () {
            var first = evaluations[0];
            expect(evaluations).toEqual([first, first + 1, first + 1, first + 1, first + 1]);
            done();
        }, function (e) {
            expect("rejected: " + String((e && e.message) || e)).toBe("resolved");
            done();
        });
    });
});
