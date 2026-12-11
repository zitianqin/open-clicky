import {
  wireProtocol, commandNames, resultNames, refusalNames, commandKeys, responseKeys, sharedTabKeys, pageKeys, elementKeys, limitKeys,
} from "./wire-names.js";
import { isAcceptableBlockedHostName } from "./site-policy.js";

// Reading OpenClicky's commands and writing the extension's responses, the JavaScript side
// of `BrowserWireProtocol.swift`. Pure, so the service worker only carries them out.

// A command from OpenClicky checked field by field. Gives
// `{ kind: "command", command: { id, name, blockedHostNames, limits, tabId, url } }`
// (`tabId` and `url` for `read_page` only, each limit clamped to its ceiling);
// `{ kind: "otherVersion", id }` for another protocol version, answered with
// `otherVersionResponse`; `{ kind: "unreadableCommand", id, reason }` for this version with
// a readable id but another shape, answered with a `command_unreadable` refusal so
// OpenClicky still learns which command failed; or `{ kind: "unreadable", reason }` when
// there is no id to answer to.
export function readCommand(message) {
  if (!isPlainObject(message)) return unreadable("not an object");
  const id = message[commandKeys.id];
  if (!Number.isSafeInteger(id)) return unreadable("no id");
  if (message[commandKeys.version] !== wireProtocol.version) return { kind: "otherVersion", id };
  const unreadableCommand = (reason) => ({ kind: "unreadableCommand", id, reason });

  const name = message[commandKeys.command];
  if (!wireProtocol.commands.includes(name)) return unreadableCommand("unknown command");
  const expectedKeys = [commandKeys.version, commandKeys.id, commandKeys.command, commandKeys.blockedSites, commandKeys.limits];
  if (name === commandNames.readPage) expectedKeys.push(commandKeys.tab, commandKeys.url);
  if (!hasExactlyKeys(message, expectedKeys)) return unreadableCommand("unexpected or missing keys");

  const blockedHostNames = message[commandKeys.blockedSites];
  if (!Array.isArray(blockedHostNames) || !blockedHostNames.every(isAcceptableBlockedHostName)) {
    return unreadableCommand("blocked sites aren't host names");
  }
  const limits = message[commandKeys.limits];
  if (!isPlainObject(limits) || !hasExactlyKeys(limits, wireProtocol.keys.limits)
    || !Object.values(limits).every((limit) => Number.isSafeInteger(limit) && limit >= 0)) {
    return unreadableCommand("limits aren't counts");
  }
  const command = { id, name, blockedHostNames, limits: clampedToCeilings(limits) };
  if (name === commandNames.readPage) {
    const tabId = message[commandKeys.tab];
    const url = message[commandKeys.url];
    if (!Number.isSafeInteger(tabId) || typeof url !== "string") return unreadableCommand("tab or url isn't readable");
    Object.assign(command, { tabId, url });
  }
  return { kind: "command", command };
}

// OpenClicky reads a response's version first, so for another version this is all it needs
// to report the mismatch (`BrowserWireProtocolVersionMismatch`).
export function otherVersionResponse(id) {
  return { [responseKeys.version]: wireProtocol.version, [responseKeys.id]: id };
}

export function refusedResponse(id, refusalName) {
  return {
    [responseKeys.version]: wireProtocol.version,
    [responseKeys.id]: id,
    [responseKeys.result]: resultNames.refused,
    [responseKeys.refusal]: refusalName,
  };
}

// `sharedTabs` as `{ tabId, url, title }`, cut to the command's limits the way OpenClicky
// cuts again on receipt (`boundedBy`): a tab whose address is over the cap is left out,
// since a cut address points somewhere else; titles are cut to whole characters.
export function sharedTabsResponse(id, sharedTabs, limits) {
  const listedTabs = sharedTabs
    .filter((sharedTab) => fitsAddressCap(sharedTab.url, limits))
    .slice(0, limits[limitKeys.maximumSharedTabCount])
    .map((sharedTab) => ({
      [sharedTabKeys.tab]: sharedTab.tabId,
      [sharedTabKeys.url]: sharedTab.url,
      [sharedTabKeys.title]: wholeCharacterPrefix(sharedTab.title, limits[limitKeys.maximumTitleUnicodeScalarCount]).text,
    }));
  return {
    [responseKeys.version]: wireProtocol.version,
    [responseKeys.id]: id,
    [responseKeys.result]: resultNames.sharedTabs,
    [responseKeys.tabs]: listedTabs,
  };
}

// A page as the page reader collected it (`readVisibleTextAndElements`), cut to the
// command's limits. A page whose own address is over the cap is refused like a changed tab,
// as OpenClicky does; a link whose address is over it keeps its label without the address.
export function pageResponse(id, collectedPage, limits) {
  if (!fitsAddressCap(collectedPage.url, limits)) return refusedResponse(id, refusalNames.tabChanged);
  const maximumListedElementCount = limits[limitKeys.maximumListedElementCount];
  const cutText = wholeCharacterPrefix(collectedPage.text, limits[limitKeys.maximumPageTextUnicodeScalarCount]);
  const listedElements = collectedPage.elements.slice(0, maximumListedElementCount).map((collectedElement) => {
    const element = {
      [elementKeys.role]: collectedElement.role,
      [elementKeys.label]: wholeCharacterPrefix(collectedElement.label, limits[limitKeys.maximumElementLabelUnicodeScalarCount]).text,
    };
    if (collectedElement.url !== null && fitsAddressCap(collectedElement.url, limits)) element[elementKeys.url] = collectedElement.url;
    return element;
  });
  return {
    [responseKeys.version]: wireProtocol.version,
    [responseKeys.id]: id,
    [responseKeys.result]: resultNames.page,
    [responseKeys.page]: {
      [pageKeys.title]: wholeCharacterPrefix(collectedPage.title, limits[limitKeys.maximumTitleUnicodeScalarCount]).text,
      [pageKeys.url]: collectedPage.url,
      [pageKeys.text]: cutText.text,
      [pageKeys.isTextTruncated]: collectedPage.isTextCut || cutText.isTruncated,
      [pageKeys.elements]: listedElements,
      [pageKeys.isElementListTruncated]: collectedPage.elements.length > maximumListedElementCount,
    },
  };
}

// The longest run of whole characters (grapheme clusters) from the start whose Unicode
// scalars number at most the cap: `UntrustedTextQuoting.wholeCharacterPrefix`, so the
// extension never splits a character that OpenClicky would then cut again differently.
export function wholeCharacterPrefix(text, maximumUnicodeScalarCount) {
  let keptUnicodeScalarCount = 0;
  let keptCodeUnitCount = 0;
  for (const { segment } of characterSegmenter.segment(text)) {
    for (const _unicodeScalar of segment) keptUnicodeScalarCount += 1;
    if (keptUnicodeScalarCount > maximumUnicodeScalarCount) {
      return { text: text.slice(0, keptCodeUnitCount), isTruncated: true };
    }
    keptCodeUnitCount += segment.length;
  }
  return { text, isTruncated: false };
}

// Each limit at most its ceiling in wire-protocol.json, which OpenClicky's own limits are
// held within by a test: a command can't make the extension collect without bound.
function clampedToCeilings(limits) {
  return Object.fromEntries(Object.entries(limits).map(([limitKey, limit]) => [limitKey, Math.min(limit, wireProtocol.limitCeilings[limitKey])]));
}

const characterSegmenter = new Intl.Segmenter(undefined, { granularity: "grapheme" });
const utf8Encoder = new TextEncoder();

function fitsAddressCap(address, limits) {
  return utf8Encoder.encode(address).length <= limits[limitKeys.maximumAddressUTF8ByteCount];
}

function isPlainObject(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function hasExactlyKeys(object, expectedKeys) {
  const keys = Object.keys(object);
  return keys.length === expectedKeys.length && expectedKeys.every((expectedKey) => Object.hasOwn(object, expectedKey));
}

function unreadable(reason) {
  return { kind: "unreadable", reason };
}
