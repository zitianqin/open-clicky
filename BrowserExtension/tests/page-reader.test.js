import { test } from "node:test";
import assert from "node:assert/strict";
import { elementRoleNames, limitKeys, wireProtocol } from "../wire-names.js";
import { pageCollectionLimits, readVisibleTextAndElements } from "../page-reader.js";

test("the page collects enough past each cap for the exact cut, and one element more", () => {
  const limits = Object.fromEntries(wireProtocol.keys.limits.map((limitKey) => [limitKey, 10]));
  limits[limitKeys.maximumListedElementCount] = 150;
  const collectionLimits = pageCollectionLimits(limits);
  assert.ok(collectionLimits.maximumTextCodeUnitCount >= 2 * 10);
  assert.ok(collectionLimits.maximumLabelCodeUnitCount >= 2 * 10);
  assert.ok(collectionLimits.maximumTitleCodeUnitCount >= 2 * 10);
  assert.equal(collectionLimits.maximumCollectedElementCount, 151);
  assert.deepEqual(Object.values(collectionLimits.roleNames).sort(), [...wireProtocol.elementRoles].sort());
  assert.equal(collectionLimits.roleNames.link, elementRoleNames.link);
});

// A stand-in for the few DOM members the page reader touches. A field's typed content sits
// in both `value` and `innerText`, so reading either would show up in the result.
function fakeElement({ localName, attributes = {}, type, value = "", innerText = "", isContentEditable = false, labels = [], href = "" }) {
  return {
    localName, type, value, innerText, textContent: innerText, isContentEditable, labels, href,
    getAttribute: (attributeName) => attributes[attributeName] ?? null,
    hasAttribute: (attributeName) => Object.hasOwn(attributes, attributeName),
    checkVisibility: () => true,
    closest: () => null,
    querySelector: () => null,
  };
}

function readFakePage(pageElements, elementsById = {}, bodyText = "") {
  globalThis.document = {
    title: "Fake page",
    body: { innerText: bodyText },
    querySelectorAll: () => pageElements,
    getElementById: (elementId) => elementsById[elementId] ?? null,
  };
  globalThis.location = { href: "https://example.com/" };
  try {
    const limits = Object.fromEntries(wireProtocol.keys.limits.map((limitKey) => [limitKey, 100]));
    return readVisibleTextAndElements(pageCollectionLimits(limits));
  } finally {
    delete globalThis.document;
    delete globalThis.location;
  }
}

const secret = "hunter2-4111111111111111";
const editorText = "Draft paragraph in the editor";

for (const pageRole of ["button", "link", "heading"]) {
  test(`a field the page gives role=${pageRole} is still a field, and what an input holds is never read`, () => {
    const fields = [
      fakeElement({ localName: "input", type: "password", value: secret, attributes: { role: pageRole, placeholder: "Password" } }),
      fakeElement({ localName: "input", type: "text", value: secret, attributes: { role: pageRole, autocomplete: "cc-number", placeholder: "Card number" } }),
      fakeElement({ localName: "textarea", value: secret, innerText: secret, attributes: { role: pageRole, placeholder: "Notes" } }),
      fakeElement({ localName: "div", innerText: editorText, isContentEditable: true, attributes: { role: pageRole, title: "Editor" } }),
      fakeElement({ localName: "select", value: secret, innerText: secret, attributes: { role: pageRole, title: "Expiry" } }),
    ];
    // As in a browser, the body's `innerText` holds an editable region's text but not what
    // inputs, text areas and selects hold.
    const collectedPage = readFakePage(fields, {}, `Heading\n${editorText}`);
    assert.deepEqual(collectedPage.elements.map(({ role, label }) => [role, label]), [
      [elementRoleNames.field, "Password"],
      [elementRoleNames.field, "Card number"],
      [elementRoleNames.field, "Notes"],
      [elementRoleNames.field, "Editor"],
      [elementRoleNames.field, "Expiry"],
    ]);
    assert.ok(!JSON.stringify(collectedPage).includes(secret));
    // An editor's text is the page's content, so it is in the page text, but never a label.
    assert.ok(collectedPage.text.includes(editorText));
    assert.ok(!collectedPage.elements.some(({ label }) => label.includes(editorText)));
  });
}

test("a field with no label of its own is left out rather than named by what it holds", () => {
  const collectedPage = readFakePage([fakeElement({ localName: "input", type: "password", value: secret, attributes: { role: "button" } })]);
  assert.deepEqual(collectedPage.elements, []);
});

test("an element labelled by a field doesn't take the field's text as its label", () => {
  const notes = fakeElement({ localName: "textarea", value: secret, innerText: secret });
  const button = fakeElement({ localName: "div", innerText: "Save", attributes: { role: "button", "aria-labelledby": "notes" } });
  assert.deepEqual(readFakePage([button], { notes }).elements.map(({ label }) => label), ["Save"]);
});

test("an input button is named by its caption, and links keep only web addresses", () => {
  const collectedPage = readFakePage([
    fakeElement({ localName: "input", type: "submit", value: "Send form" }),
    fakeElement({ localName: "a", attributes: { href: "x" }, innerText: "More", href: "https://example.org/more" }),
    fakeElement({ localName: "a", attributes: { href: "x" }, innerText: "Script", href: "javascript:void(0)" }),
  ]);
  assert.deepEqual(collectedPage.elements, [
    { role: elementRoleNames.button, label: "Send form", url: null },
    { role: elementRoleNames.link, label: "More", url: "https://example.org/more" },
    { role: elementRoleNames.link, label: "Script", url: null },
  ]);
});
