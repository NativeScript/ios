// Type-checks what generate.sh writes: node check.mjs <out>.
//
// Each variant is checked together with this repo's ns:* typings and the usage files: the global
// spelling for both variants and the ns:native imports for the module variant. Errors in the
// usage files fail the check. Errors inside declaration files are listed by code but do not:
// consumers build with skipLibCheck, and the generator's output has known ones.
// interop-global.d.ts stands in for the global `interop` namespace that types-ios keeps by hand;
// the module variant takes interop from ns:interop and needs no stand-in.
import ts from "typescript";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoTypes = path.resolve(here, "../../../types");
const out = path.resolve(process.argv[2] ?? "");

const dts = (dir) => fs.readdirSync(dir).filter((f) => f.endsWith(".d.ts")).map((f) => path.join(dir, f));

let failed = false;
const summary = [];
const where = (d) => d.file ? `${path.basename(d.file.fileName)}(${d.file.getLineAndCharacterOfPosition(d.start ?? 0).line + 1})` : "";
const message = (d) => ts.flattenDiagnosticMessageText(d.messageText, " ");
for (const variant of ["global", "modules"]) {
    const lib = path.join(out, variant, "lib", "ios");
    const entry = path.join(lib, "ios.d.ts");
    const referenced = [...fs.readFileSync(entry, "utf8").matchAll(/<reference path="([^"]+)"/g)]
        .map((m) => m[1])
        .filter((ref) => ref !== "runtime.d.ts");
    const missing = referenced.filter((ref) => !fs.existsSync(path.join(lib, ref)));
    for (const ref of missing) console.log(`${variant}: ios.d.ts references missing ${ref}`);

    const rootNames = [...dts(repoTypes), ...referenced.map((ref) => path.join(lib, ref)), path.join(here, "usage-global.ts")];
    if (variant === "global") {
        rootNames.push(path.join(here, "interop-global.d.ts"));
    } else {
        rootNames.push(...dts(path.join(lib, "ns-native")), path.join(here, "usage-modules.ts"));
    }
    const program = ts.createProgram({
        rootNames,
        options: {
            noEmit: true, strict: true, skipLibCheck: false, noResolve: true, types: [],
            lib: ["lib.es2022.d.ts"], module: ts.ModuleKind.ESNext, moduleResolution: ts.ModuleResolutionKind.Bundler,
        },
    });
    const diagnostics = [
        ...program.getOptionsDiagnostics(),
        ...program.getGlobalDiagnostics(),
        ...program.getSyntacticDiagnostics(),
        ...program.getSemanticDiagnostics(),
    ];
    const inDeclarations = diagnostics.filter((d) => d.file?.isDeclarationFile);
    const fatal = diagnostics.filter((d) => !d.file?.isDeclarationFile);
    for (const d of fatal.slice(0, 30)) console.log(`${where(d)}: TS${d.code}: ${message(d)}`);

    const byCode = Map.groupBy(inDeclarations, (d) => d.code);
    const lines = [`### ${variant}: ${referenced.length} modules, ${fatal.length} usage error(s), ${inDeclarations.length} declaration error(s)`];
    for (const [code, list] of [...byCode].sort((a, b) => b[1].length - a[1].length)) {
        lines.push(`- TS${code} x${list.length}, e.g. ${where(list[0])}: ${message(list[0])}`);
    }
    console.log(lines.join("\n"));
    summary.push(...lines, "");
    failed ||= referenced.length === 0 || missing.length > 0 || fatal.length > 0;
}
if (process.env.GITHUB_STEP_SUMMARY) fs.appendFileSync(process.env.GITHUB_STEP_SUMMARY, summary.join("\n") + "\n");
process.exit(failed ? 1 : 0);
