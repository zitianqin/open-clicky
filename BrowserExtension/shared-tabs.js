import { refusalNames } from "./wire-names.js";
import { siteRefusalForAddress, siteRefusalKinds } from "./site-policy.js";

// The extension's own record of the tabs the user shared, and the rules every reading of a
// tab passes. Pure: the service worker keeps the record in `chrome.storage.session` and
// carries the decisions out.
//
// The record maps a tab id (as a string) to `{ tabId, documentId, origin }`. Opening the
// popup already grants the browser's `activeTab` to the tab, so this record, not the grant,
// is what says the user shared it. The `documentId` pins the one document that was shared:
// the browser refuses to run code in any other (a reload or a navigation makes a new one),
// so nothing is ever read from a document the user didn't share.

export function withTabShared(sharedTabs, { tabId, documentId, url }) {
  return { ...sharedTabs, [String(tabId)]: { tabId, documentId, origin: originOf(url) } };
}

export function withoutTab(sharedTabs, tabId) {
  if (!Object.hasOwn(sharedTabs, String(tabId))) return sharedTabs;
  const { [String(tabId)]: _droppedTab, ...remainingTabs } = sharedTabs;
  return remainingTabs;
}

// Drops a tab only while it is still shared with the document a reading or listing found
// gone: the user may have shared the tab again meanwhile, and that newer share stays.
export function withoutTabIfStillSharingDocument(sharedTabs, tabId, documentId) {
  return isStillSharingDocument(sharedTabs, tabId, documentId) ? withoutTab(sharedTabs, tabId) : sharedTabs;
}

// Whether the tab is still shared with that document, read again after a reading, since an
// Unshare (or a new Share) can land while the page is read.
export function isStillSharingDocument(sharedTabs, tabId, documentId) {
  return sharedTabEntry(sharedTabs, tabId)?.documentId === documentId;
}

export function sharedTabEntry(sharedTabs, tabId) {
  return Object.hasOwn(sharedTabs, String(tabId)) ? sharedTabs[String(tabId)] : null;
}

// Why Share can't add a page at all, whatever the user blocked: one of
// `siteRefusalKinds` other than `blocked`, or null. The blocked sites only arrive with
// OpenClicky's commands, so they are checked at every reading instead.
export function shareRefusalKind(url) {
  if (typeof url !== "string") return siteRefusalKinds.schemeNotAllowed;
  return siteRefusalForAddress(url, [])?.kind ?? null;
}

// Whether a shared tab stays shared after the browser reports a change to it. `liveUrl` is
// what the browser shows now; it goes unreadable when the `activeTab` grant ends, which the
// browser does when the tab leaves the site (and never gives back by coming back, M7 S0
// A4), so both that and another origin (another subdomain of the same site) end the share.
export function staysSharedAfterUpdate(entry, liveUrl) {
  return typeof liveUrl === "string" && isAtOrigin(liveUrl, entry.origin);
}

// Whether a shared tab may be read for a `read_page` naming `commandUrl`: null, or
// `{ refusal, dropsTab }` with the refusal name to answer and whether the tab leaves the
// record. Run on the browser's address before the reading and on the page's own address
// after it, since the page can change its address meanwhile. In order: the record, the tab
// still open, the grant, the same origin, the site policy with the blocked sites the
// command carried (a page the policy never allows can't have been shared, so it leaves the
// record), then the address the command named, both without their fragments.
export function readingRefusal({ entry, isTabOpen, liveUrl, commandUrl, blockedHostNames }) {
  if (entry === null) return { refusal: refusalNames.tabNotShared, dropsTab: false };
  if (!isTabOpen) return { refusal: refusalNames.tabNotShared, dropsTab: true };
  if (typeof liveUrl !== "string") return { refusal: refusalNames.grantEnded, dropsTab: false };
  if (!isAtOrigin(liveUrl, entry.origin)) return { refusal: refusalNames.tabNotShared, dropsTab: true };
  const siteRefusal = siteRefusalForAddress(liveUrl, blockedHostNames);
  if (siteRefusal?.kind === siteRefusalKinds.blocked) return { refusal: refusalNames.siteBlocked, dropsTab: false };
  if (siteRefusal !== null) return { refusal: refusalNames.tabNotShared, dropsTab: true };
  if (addressWithoutFragment(liveUrl) !== addressWithoutFragment(commandUrl)) return { refusal: refusalNames.tabChanged, dropsTab: false };
  return null;
}

// What `list_shared_tabs` does with a shared tab: "list" it, "omit" it this time (its grant
// ended, or the user blocked its site) or "drop" it from the record. The same rules as a
// reading of the tab at its own address.
export function listingDecision({ entry, isTabOpen, liveUrl, blockedHostNames }) {
  const refusal = readingRefusal({ entry, isTabOpen, liveUrl, commandUrl: liveUrl, blockedHostNames });
  if (refusal === null) return "list";
  return refusal.dropsTab ? "drop" : "omit";
}

// `https://example.com/a#top` → `https://example.com/a`; the fragment only moves within the
// page. An address that isn't one is left as it is, so it matches only itself.
export function addressWithoutFragment(address) {
  const fragmentIndex = address.indexOf("#");
  return fragmentIndex < 0 ? address : address.slice(0, fragmentIndex);
}

// Whether two addresses are at the same origin; never for addresses without one.
export function isSameOrigin(firstAddress, secondAddress) {
  return isAtOrigin(firstAddress, originOf(secondAddress));
}

function isAtOrigin(address, origin) {
  return origin !== null && originOf(address) === origin;
}

// The address's origin (`https://mail.example.com`), or null when it has none.
function originOf(address) {
  try {
    const origin = new URL(address).origin;
    return origin === "null" ? null : origin;
  } catch {
    return null;
  }
}
