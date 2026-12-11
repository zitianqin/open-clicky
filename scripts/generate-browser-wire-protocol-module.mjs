// Writes BrowserExtension/wire-protocol.js from BrowserExtension/wire-protocol.json.
//
// wire-protocol.json stays the one list of the wire's names (the Swift tests read it); the
// extension imports this generated JavaScript module instead, because a service worker that
// imports a JSON module fails to start again after its first run (FINDINGS §39, §40). Run
// it after changing the JSON: `npm run generate` in BrowserExtension. A test fails while
// the two differ.
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

export const wireProtocolJSONURL = new URL("../BrowserExtension/wire-protocol.json", import.meta.url);
export const wireProtocolModuleURL = new URL("../BrowserExtension/wire-protocol.js", import.meta.url);

// The module's text for the JSON's text: the same value, written out as a default export.
export function wireProtocolModuleSource(wireProtocolJSONText) {
  const wireProtocol = JSON.parse(wireProtocolJSONText);
  return [
    "// Generated from wire-protocol.json by scripts/generate-browser-wire-protocol-module.mjs.",
    "// Don't edit: change the JSON and run `npm run generate`.",
    `export default ${JSON.stringify(wireProtocol, null, 2)};`,
    "",
  ].join("\n");
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  writeFileSync(wireProtocolModuleURL, wireProtocolModuleSource(readFileSync(wireProtocolJSONURL, "utf8")));
}
