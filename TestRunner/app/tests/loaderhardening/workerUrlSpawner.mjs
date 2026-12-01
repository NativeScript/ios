export function spawn() {
    return new Worker(new URL("./workerUrlTarget.js", import.meta.url));
}
