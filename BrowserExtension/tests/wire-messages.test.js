import { test } from "node:test";
import assert from "node:assert/strict";
import {
  wireProtocol, commandNames, resultNames, refusalNames, elementRoleNames, commandKeys, responseKeys, pageKeys, limitKeys,
} from "../wire-names.js";
import {
  readCommand, otherVersionResponse, refusedResponse, sharedTabsResponse, pageResponse, wholeCharacterPrefix,
} from "../wire-messages.js";

// Limits shaped like `BrowserReadLimits`, built from the file's own key list.
function limitsOf(valuesByKey) {
  return Object.fromEntries(wireProtocol.keys.limits.map((limitKey) => [limitKey, valuesByKey[limitKey] ?? 100]));
}

function readPageCommand(changes = {}) {
  return {
    [commandKeys.version]: wireProtocol.version,
    [commandKeys.id]: 7,
    [commandKeys.command]: commandNames.readPage,
    [commandKeys.blockedSites]: ["example.org"],
    [commandKeys.limits]: limitsOf({}),
    [commandKeys.tab]: 42,
    [commandKeys.url]: "https://example.com/a",
    ...changes,
  };
}

test("a name the wire protocol doesn't list throws when it is read", () => {
  assert.equal(commandKeys.blockedSites, "blockedSites");
  assert.equal(refusalNames.tabNotShared, "tab_not_shared");
  assert.throws(() => commandKeys.blockSites);
  assert.throws(() => refusalNames.notARefusal);
});

test("reads a read_page command", () => {
  const reading = readCommand(readPageCommand());
  assert.deepEqual(reading, {
    kind: "command",
    command: { id: 7, name: commandNames.readPage, blockedHostNames: ["example.org"], limits: limitsOf({}), tabId: 42, url: "https://example.com/a" },
  });
});

test("reads a list_shared_tabs command, which carries no tab", () => {
  const { [commandKeys.tab]: _tab, [commandKeys.url]: _url, ...listCommand } = readPageCommand({ [commandKeys.command]: commandNames.listSharedTabs });
  assert.equal(readCommand(listCommand).command.name, commandNames.listSharedTabs);
  assert.equal(readCommand({ ...listCommand, [commandKeys.tab]: 42 }).kind, "unreadableCommand");
});

test("a command of another version is answered with the extension's version only", () => {
  assert.deepEqual(readCommand(readPageCommand({ [commandKeys.version]: wireProtocol.version + 1 })), { kind: "otherVersion", id: 7 });
  assert.deepEqual(otherVersionResponse(7), { [responseKeys.version]: wireProtocol.version, [responseKeys.id]: 7 });
});

// A command of this version with a readable id but another shape is refused as unreadable,
// so OpenClicky learns which command failed; only a message with no readable id goes
// unanswered.
test("a command with a readable id but not exactly this version's shape is unreadable", () => {
  const unreadableCommands = [
    readPageCommand({ [commandKeys.command]: "click" }),
    readPageCommand({ extra: true }),
    readPageCommand({ [commandKeys.blockedSites]: "example.org" }),
    readPageCommand({ [commandKeys.blockedSites]: ["https://example.org"] }),
    readPageCommand({ [commandKeys.blockedSites]: ["Example.org"] }),
    readPageCommand({ [commandKeys.blockedSites]: ["127.0.0.1"] }),
    readPageCommand({ [commandKeys.limits]: { ...limitsOf({}), extraLimit: 1 } }),
    readPageCommand({ [commandKeys.limits]: limitsOf({ [limitKeys.maximumListedElementCount]: -1 }) }),
    readPageCommand({ [commandKeys.limits]: limitsOf({ [limitKeys.maximumListedElementCount]: 1.5 }) }),
    readPageCommand({ [commandKeys.tab]: "42" }),
    readPageCommand({ [commandKeys.url]: null }),
  ];
  const { [commandKeys.limits]: _limits, ...commandWithoutLimits } = readPageCommand();
  unreadableCommands.push(commandWithoutLimits);
  for (const unreadableCommand of unreadableCommands) {
    const reading = readCommand(unreadableCommand);
    assert.equal(reading.kind, "unreadableCommand", JSON.stringify(unreadableCommand));
    assert.equal(reading.id, 7);
  }
});

test("a message with no readable id goes unanswered", () => {
  for (const unreadableMessage of [null, [], "read_page", readPageCommand({ [commandKeys.id]: "7" }), readPageCommand({ [commandKeys.id]: 2 ** 53 })]) {
    assert.equal(readCommand(unreadableMessage).kind, "unreadable", JSON.stringify(unreadableMessage));
  }
});

test("each limit is clamped to its ceiling in wire-protocol.json", () => {
  assert.deepEqual(Object.keys(wireProtocol.limitCeilings).sort(), [...wireProtocol.keys.limits].sort());
  const overCeilings = Object.fromEntries(wireProtocol.keys.limits.map((limitKey) => [limitKey, Number.MAX_SAFE_INTEGER]));
  assert.deepEqual(readCommand(readPageCommand({ [commandKeys.limits]: overCeilings })).command.limits, wireProtocol.limitCeilings);
  assert.deepEqual(readCommand(readPageCommand()).command.limits, limitsOf({}));
});

test("an unreadable command is refused with its own code", () => {
  assert.equal(refusalNames.commandUnreadable, "command_unreadable");
});

test("a refusal carries only its code", () => {
  assert.deepEqual(refusedResponse(3, refusalNames.paused), {
    [responseKeys.version]: wireProtocol.version,
    [responseKeys.id]: 3,
    [responseKeys.result]: resultNames.refused,
    [responseKeys.refusal]: refusalNames.paused,
  });
});

test("lists shared tabs within the limits, leaving out addresses too long to send whole", () => {
  const limits = limitsOf({ [limitKeys.maximumSharedTabCount]: 2, [limitKeys.maximumTitleUnicodeScalarCount]: 3, [limitKeys.maximumAddressUTF8ByteCount]: 30 });
  const response = sharedTabsResponse(1, [
    { tabId: 1, url: "https://example.com/", title: "Example" },
    { tabId: 2, url: "https://example.com/a-much-longer-address", title: "Long" },
    { tabId: 3, url: "https://example.org/", title: "Org" },
    { tabId: 4, url: "https://example.net/", title: "Net" },
  ], limits);
  assert.equal(response[responseKeys.result], resultNames.sharedTabs);
  assert.deepEqual(response[responseKeys.tabs], [
    { tab: 1, url: "https://example.com/", title: "Exa" },
    { tab: 3, url: "https://example.org/", title: "Org" },
  ]);
});

test("a page is cut to its limits and says what was cut", () => {
  const limits = limitsOf({
    [limitKeys.maximumPageTextUnicodeScalarCount]: 5,
    [limitKeys.maximumListedElementCount]: 2,
    [limitKeys.maximumElementLabelUnicodeScalarCount]: 4,
    [limitKeys.maximumAddressUTF8ByteCount]: 40,
  });
  const collectedPage = {
    title: "Example page",
    url: "https://example.com/",
    text: "Hello there",
    isTextCut: false,
    elements: [
      { role: elementRoleNames.link, label: "More information", url: "https://example.org/" },
      { role: elementRoleNames.link, label: "Far", url: "https://example.org/an-address-over-the-cap-of-forty" },
      { role: elementRoleNames.heading, label: "Third", url: null },
    ],
  };
  const page = pageResponse(9, collectedPage, limits)[responseKeys.page];
  assert.deepEqual(page, {
    [pageKeys.title]: "Example page",
    [pageKeys.url]: "https://example.com/",
    [pageKeys.text]: "Hello",
    [pageKeys.isTextTruncated]: true,
    [pageKeys.elements]: [
      { role: elementRoleNames.link, label: "More", url: "https://example.org/" },
      { role: elementRoleNames.link, label: "Far" },
    ],
    [pageKeys.isElementListTruncated]: true,
  });
  assert.equal(pageResponse(9, { ...collectedPage, text: "Hi", isTextCut: true }, limits)[responseKeys.page][pageKeys.isTextTruncated], true);
});

test("a page whose own address is too long to send is refused like a changed tab", () => {
  const limits = limitsOf({ [limitKeys.maximumAddressUTF8ByteCount]: 10 });
  const response = pageResponse(9, { title: "", url: "https://example.com/", text: "", isTextCut: false, elements: [] }, limits);
  assert.equal(response[responseKeys.refusal], refusalNames.tabChanged);
});

test("cuts text to whole characters within a Unicode scalar cap", () => {
  assert.deepEqual(wholeCharacterPrefix("abc", 3), { text: "abc", isTruncated: false });
  assert.deepEqual(wholeCharacterPrefix("abcd", 3), { text: "abc", isTruncated: true });
  // "e" with a combining acute accent is one character of two scalars, kept whole or not at all.
  assert.deepEqual(wholeCharacterPrefix("aé", 2), { text: "a", isTruncated: true });
  assert.deepEqual(wholeCharacterPrefix("aé", 3), { text: "aé", isTruncated: false });
  // A scalar outside the Basic Multilingual Plane counts once, though it takes two code units.
  assert.deepEqual(wholeCharacterPrefix("\u{1F600}\u{1F600}", 1), { text: "\u{1F600}", isTruncated: true });
  // A family emoji joined with zero-width joiners is one character of five scalars.
  assert.deepEqual(wholeCharacterPrefix("x\u{1F468}‍\u{1F469}‍\u{1F467}", 5), { text: "x", isTruncated: true });
});
