import { test } from "node:test";
import assert from "node:assert/strict";
import { readdirSync, readFileSync } from "node:fs";
import {
  wireProtocolJSONURL,
  wireProtocolModuleSource,
  wireProtocolModuleURL,
} from "../../scripts/generate-browser-wire-protocol-module.mjs";
import wireProtocol from "../wire-protocol.js";

// The extension reads the generated module; the Swift tests read the JSON. They must agree.
test("wire-protocol.js is generated from wire-protocol.json as it is now", () => {
  const wireProtocolJSONText = readFileSync(wireProtocolJSONURL, "utf8");
  assert.deepEqual(wireProtocol, JSON.parse(wireProtocolJSONText));
  assert.equal(readFileSync(wireProtocolModuleURL, "utf8"), wireProtocolModuleSource(wireProtocolJSONText));
});

// A service worker that imports a JSON module doesn't start again (FINDINGS §39).
test("no file the browser loads imports JSON", () => {
  const extensionFolderURL = new URL("../", import.meta.url);
  const scriptFileNames = readdirSync(extensionFolderURL).filter((fileName) => fileName.endsWith(".js"));
  assert.ok(scriptFileNames.includes("service-worker.js"));
  for (const fileName of scriptFileNames) {
    const source = readFileSync(new URL(fileName, extensionFolderURL), "utf8");
    assert.doesNotMatch(source, /\.json["']/, fileName);
  }
});
