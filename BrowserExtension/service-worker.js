import { wireProtocol, commandNames, refusalNames } from "./wire-names.js";
import { readCommand, otherVersionResponse, refusedResponse, sharedTabsResponse, pageResponse } from "./wire-messages.js";
import { siteRefusalKinds } from "./site-policy.js";
import {
  withTabShared, withoutTab, withoutTabIfStillSharingDocument, isStillSharingDocument, sharedTabEntry, shareRefusalKind, isSameOrigin, staysSharedAfterUpdate, readingRefusal, listingDecision,
} from "./shared-tabs.js";
import { pageCollectionLimits, readVisibleTextAndElements } from "./page-reader.js";
import { popupRequests } from "./popup-requests.js";

// The extension's service worker: keeps a native-messaging connection to OpenClicky's
// bridge, answers its read-only commands from the tabs the user shared, and carries out the
// popup's Share, Unshare, Pause and Resume.

// The record of shared tabs lives in session storage, which the browser clears when it
// quits or the extension reloads, so a share never outlives the browser session. Pause
// lives in local storage, so a paused extension stays paused across restarts.
const sharedTabsStorageKey = "sharedTabs";
const isPausedStorageKey = "isPaused";

// Shown in the popup when Share can't add the page, by `shareRefusalKind`.
const shareRefusalReasons = {
  [siteRefusalKinds.schemeNotAllowed]: "Only web pages can be shared.",
  [siteRefusalKinds.hostUnreadable]: "This page's address can't be checked, so it can't be shared.",
  [siteRefusalKinds.ipAddress]: "Pages at an IP address can't be shared.",
  [siteRefusalKinds.localNetwork]: "Pages on this Mac or your network can't be shared.",
};
const browserRefusedReason = "The browser doesn't let extensions read this page.";

// ---- Connection to OpenClicky

// The bridge waits for OpenClicky itself, so the port normally stays open (which also keeps
// this worker running). When it closes, the worker connects again after a delay that
// doubles up to a minute, and goes back to the first delay once a command arrives. A
// worker the browser stopped connects again when it next starts.
const firstReconnectDelayMilliseconds = 1_000;
const longestReconnectDelayMilliseconds = 60_000;
let nativePort = null;
let reconnectTimer = null;
let reconnectDelayMilliseconds = firstReconnectDelayMilliseconds;

function connectToOpenClicky() {
  if (nativePort !== null || reconnectTimer !== null) return;
  const port = chrome.runtime.connectNative(wireProtocol.nativeMessagingHostName);
  nativePort = port;
  port.onMessage.addListener((message) => {
    reconnectDelayMilliseconds = firstReconnectDelayMilliseconds;
    answerCommand(message).then((response) => {
      if (response !== null && nativePort === port) port.postMessage(response);
    });
  });
  port.onDisconnect.addListener(() => {
    console.info("OpenClicky disconnected:", chrome.runtime.lastError?.message ?? "the bridge closed");
    nativePort = null;
    reconnectTimer = setTimeout(() => {
      reconnectTimer = null;
      connectToOpenClicky();
    }, reconnectDelayMilliseconds);
    reconnectDelayMilliseconds = Math.min(2 * reconnectDelayMilliseconds, longestReconnectDelayMilliseconds);
  });
}

// The response to one message from OpenClicky, or null when it has no id to answer to.
// The last checks run right before answering, after everything that waits: Pause, then the
// shared-tab record read again, since an Unshare may land while tabs are checked or read.
async function answerCommand(message) {
  const reading = readCommand(message);
  if (reading.kind === "unreadable") {
    console.warn("Ignored a message from OpenClicky:", reading.reason);
    return null;
  }
  if (reading.kind === "otherVersion") return otherVersionResponse(reading.id);
  if (reading.kind === "unreadableCommand") {
    console.warn("Couldn't read a command from OpenClicky:", reading.reason);
    return refusedResponse(reading.id, refusalNames.commandUnreadable);
  }
  const { command } = reading;
  if (await isPaused()) return refusedResponse(command.id, refusalNames.paused);
  if (command.name === commandNames.listSharedTabs) {
    const listedEntriesAndTabs = await listSharedTabs(command.blockedHostNames);
    if (await isPaused()) return refusedResponse(command.id, refusalNames.paused);
    const sharedTabsNow = await loadSharedTabs();
    const stillSharedTabs = listedEntriesAndTabs
      .filter(({ entry }) => isStillSharingDocument(sharedTabsNow, entry.tabId, entry.documentId))
      .map(({ entry, liveTab }) => ({ tabId: entry.tabId, url: liveTab.url, title: liveTab.title ?? "" }));
    return sharedTabsResponse(command.id, stillSharedTabs, command.limits);
  }
  const { response, readEntry } = await readSharedPage(command);
  if (await isPaused()) return refusedResponse(command.id, refusalNames.paused);
  if (readEntry !== null && !isStillSharingDocument(await loadSharedTabs(), readEntry.tabId, readEntry.documentId)) {
    return refusedResponse(command.id, refusalNames.tabNotShared);
  }
  return response;
}

// The shared tabs that pass the listing checks, as `{ entry, liveTab }`, dropping those that
// left. A tab is listed only while its shared document is still the one in it.
async function listSharedTabs(blockedHostNames) {
  const listedEntriesAndTabs = [];
  for (const entry of Object.values(await loadSharedTabs())) {
    const liveTab = await openTab(entry.tabId);
    const decision = listingDecision({ entry, isTabOpen: liveTab !== null, liveUrl: liveTab?.url, blockedHostNames });
    if (decision === "drop" || (decision === "list" && !(await isSharedDocumentStillThere(entry)))) {
      await changeSharedTabs((sharedTabs) => withoutTabIfStillSharingDocument(sharedTabs, entry.tabId, entry.documentId));
    } else if (decision === "list") {
      listedEntriesAndTabs.push({ entry, liveTab });
    }
  }
  return listedEntriesAndTabs;
}

// `read_page`: checks the tab at the browser's address, reads the shared document, then
// checks the page's own address again, since the page may have changed it meanwhile. Gives
// the response and, when it holds the page, the record entry it was read under, which
// `answerCommand` checks is still shared just before answering.
async function readSharedPage(command) {
  const entry = sharedTabEntry(await loadSharedTabs(), command.tabId);
  const liveTab = await openTab(command.tabId);
  const checkedAt = (liveUrl) => readingRefusal({
    entry, isTabOpen: liveTab !== null, liveUrl, commandUrl: command.url, blockedHostNames: command.blockedHostNames,
  });
  const refusalBefore = checkedAt(liveTab?.url);
  if (refusalBefore !== null) return { response: await refused(command, entry, refusalBefore), readEntry: null };

  let injectionResult;
  try {
    [injectionResult] = await chrome.scripting.executeScript({
      target: { tabId: entry.tabId, documentIds: [entry.documentId] },
      func: readVisibleTextAndElements,
      args: [pageCollectionLimits(command.limits)],
    });
  } catch (error) {
    // The browser runs nothing in a document other than the shared one: the tab was
    // reloaded or went elsewhere since it was shared.
    console.info("Couldn't read a shared tab:", error.message);
    return { response: await refused(command, entry, { refusal: refusalNames.tabNotShared, dropsTab: true }), readEntry: null };
  }
  const collectedPage = injectionResult?.result;
  if (collectedPage === undefined || collectedPage === null) {
    return { response: refusedResponse(command.id, refusalNames.pageUnreadable), readEntry: null };
  }
  const refusalAfter = checkedAt(collectedPage.url);
  if (refusalAfter !== null) return { response: await refused(command, entry, refusalAfter), readEntry: null };
  return { response: pageResponse(command.id, collectedPage, command.limits), readEntry: entry };
}

// A refusal of a reading of `entry`, dropping the tab when the refusal says so, but only
// while it is still shared with the document this reading used.
async function refused(command, entry, { refusal, dropsTab }) {
  if (dropsTab && entry !== null) {
    await changeSharedTabs((sharedTabs) => withoutTabIfStillSharingDocument(sharedTabs, entry.tabId, entry.documentId));
  }
  return refusedResponse(command.id, refusal);
}

// ---- The shared-tab record

async function loadSharedTabs() {
  const stored = await chrome.storage.session.get(sharedTabsStorageKey);
  return stored[sharedTabsStorageKey] ?? {};
}

// Every change to the record goes through here, one at a time, so two events can't each
// read the record and save over the other's change.
let latestSharedTabsChange = Promise.resolve();
function changeSharedTabs(change) {
  const thisChange = latestSharedTabsChange.then(async () => {
    const sharedTabs = await loadSharedTabs();
    const changedSharedTabs = change(sharedTabs);
    if (changedSharedTabs !== sharedTabs) await chrome.storage.session.set({ [sharedTabsStorageKey]: changedSharedTabs });
    return changedSharedTabs;
  });
  latestSharedTabsChange = thisChange.catch(() => {});
  return thisChange;
}

async function openTab(tabId) {
  try {
    return await chrome.tabs.get(tabId);
  } catch {
    return null;
  }
}

// Runs nothing in the page beyond returning true, and only in the shared document.
async function isSharedDocumentStillThere(entry) {
  try {
    const [injectionResult] = await chrome.scripting.executeScript({
      target: { tabId: entry.tabId, documentIds: [entry.documentId] },
      func: () => true,
    });
    return injectionResult?.result === true;
  } catch {
    return false;
  }
}

chrome.tabs.onRemoved.addListener((tabId) => {
  changeSharedTabs((sharedTabs) => withoutTab(sharedTabs, tabId));
});
// A tab swapped for another (a prerendered page) is a new tab with a new id.
chrome.tabs.onReplaced.addListener((_addedTabId, removedTabId) => {
  changeSharedTabs((sharedTabs) => withoutTab(sharedTabs, removedTabId));
});
chrome.tabs.onUpdated.addListener((tabId, _changeInfo, tab) => {
  changeSharedTabs((sharedTabs) => {
    const entry = sharedTabEntry(sharedTabs, tabId);
    return entry === null || staysSharedAfterUpdate(entry, tab.url) ? sharedTabs : withoutTab(sharedTabs, tabId);
  });
});

// ---- Pause

async function isPaused() {
  const stored = await chrome.storage.local.get(isPausedStorageKey);
  return stored[isPausedStorageKey] === true;
}

// ---- The popup

chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
  // Only the extension's own popup sends these; no other extension or page can reach this
  // listener (`externally_connectable` is empty).
  if (sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL("popup.html")) return false;
  answerPopup(message).then(sendResponse);
  return true;
});

async function answerPopup({ request, tabId }) {
  const tab = Number.isSafeInteger(tabId) ? await openTab(tabId) : null;
  let shareFailureReason = null;
  switch (request) {
    case popupRequests.share:
      if (tab !== null) shareFailureReason = await share(tab);
      break;
    case popupRequests.unshare:
      if (tab !== null) await changeSharedTabs((sharedTabs) => withoutTab(sharedTabs, tab.id));
      break;
    case popupRequests.pause:
      await chrome.storage.local.set({ [isPausedStorageKey]: true });
      break;
    case popupRequests.resume:
      await chrome.storage.local.remove(isPausedStorageKey);
      break;
  }
  return popupState(tab, shareFailureReason);
}

// Records the tab with the document in it now, or gives why it can't. The popup being open
// is what lets the extension run code in the tab; the one thing run is reading the
// document's own address, so the record holds the origin the document really has.
async function share(tab) {
  const refusalKind = shareRefusalKind(tab.url);
  if (refusalKind !== null) return shareRefusalReasons[refusalKind];
  let injectionResult;
  try {
    [injectionResult] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: () => location.href });
  } catch (error) {
    console.info("Couldn't share a tab:", error.message);
    return browserRefusedReason;
  }
  const documentUrl = injectionResult?.result;
  if (typeof documentUrl !== "string" || shareRefusalKind(documentUrl) !== null || !isSameOrigin(documentUrl, tab.url)) {
    return browserRefusedReason;
  }
  await changeSharedTabs((sharedTabs) => withTabShared(sharedTabs, { tabId: tab.id, documentId: injectionResult.documentId, url: documentUrl }));
  return null;
}

// What the popup shows for the tab: whether it is shared (checking that its document is
// still the shared one, and dropping it if not), why it can't be, and the pause switch.
async function popupState(tab, shareFailureReason) {
  const isPausedNow = await isPaused();
  if (tab === null) return { isPaused: isPausedNow, isShared: false, shareRefusalReason: browserRefusedReason };
  const entry = sharedTabEntry(await loadSharedTabs(), tab.id);
  let isShared = false;
  if (entry !== null) {
    isShared = staysSharedAfterUpdate(entry, tab.url) && await isSharedDocumentStillThere(entry);
    if (!isShared) await changeSharedTabs((sharedTabs) => withoutTabIfStillSharingDocument(sharedTabs, tab.id, entry.documentId));
  }
  const refusalKind = shareRefusalKind(tab.url);
  const shareRefusalReason = isShared ? null : (shareFailureReason ?? shareRefusalReasons[refusalKind] ?? null);
  return { isPaused: isPausedNow, isShared, shareRefusalReason };
}

// ---- Start

chrome.runtime.onStartup.addListener(connectToOpenClicky);
chrome.runtime.onInstalled.addListener(connectToOpenClicky);
connectToOpenClicky();
