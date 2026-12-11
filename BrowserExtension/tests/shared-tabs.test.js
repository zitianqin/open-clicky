import { test } from "node:test";
import assert from "node:assert/strict";
import { refusalNames } from "../wire-names.js";
import { siteRefusalKinds } from "../site-policy.js";
import {
  withTabShared, withoutTab, sharedTabEntry, shareRefusalKind, isSameOrigin, staysSharedAfterUpdate, readingRefusal,
  listingDecision, addressWithoutFragment, withoutTabIfStillSharingDocument, isStillSharingDocument,
} from "../shared-tabs.js";

const sharedTabs = withTabShared({}, { tabId: 42, documentId: "DOCUMENT-1", url: "https://mail.example.com/inbox#top" });
const entry = sharedTabEntry(sharedTabs, 42);

function readingRefusalFor(changes) {
  return readingRefusal({
    entry, isTabOpen: true, liveUrl: "https://mail.example.com/inbox", commandUrl: "https://mail.example.com/inbox", blockedHostNames: [], ...changes,
  });
}

test("Share records the tab's id, document and origin; Unshare and closing remove it", () => {
  assert.deepEqual(entry, { tabId: 42, documentId: "DOCUMENT-1", origin: "https://mail.example.com" });
  assert.equal(sharedTabEntry(sharedTabs, 7), null);
  assert.deepEqual(withoutTab(sharedTabs, 42), {});
  assert.equal(withoutTab(sharedTabs, 7), sharedTabs);
  // Sharing again pins the document in the tab now.
  assert.equal(sharedTabEntry(withTabShared(sharedTabs, { tabId: 42, documentId: "DOCUMENT-2", url: "https://mail.example.com/" }), 42).documentId, "DOCUMENT-2");
});

test("Share refuses pages no setting could make readable, with why", () => {
  assert.equal(shareRefusalKind("https://example.com/"), null);
  assert.equal(shareRefusalKind("chrome://settings/"), siteRefusalKinds.schemeNotAllowed);
  assert.equal(shareRefusalKind(undefined), siteRefusalKinds.schemeNotAllowed);
  assert.equal(shareRefusalKind("http://192.168.1.1/"), siteRefusalKinds.ipAddress);
  assert.equal(shareRefusalKind("http://printer.local/"), siteRefusalKinds.localNetwork);
  assert.equal(shareRefusalKind("https://user@example.com/"), siteRefusalKinds.hostUnreadable);
});

test("a tab stays shared while it stays at its origin and the browser still shows its address", () => {
  assert.ok(staysSharedAfterUpdate(entry, "https://mail.example.com/other"));
  // Another subdomain of the same site keeps the browser's grant, but not the share.
  assert.ok(!staysSharedAfterUpdate(entry, "https://www.example.com/"));
  assert.ok(!staysSharedAfterUpdate(entry, "http://mail.example.com/inbox"));
  // The browser hides the address once its grant ends, which it does on leaving the site.
  assert.ok(!staysSharedAfterUpdate(entry, undefined));
});

test("compares origins only for addresses that have one", () => {
  assert.ok(isSameOrigin("https://example.com/a", "https://example.com/b?c#d"));
  assert.ok(!isSameOrigin("https://example.com/", "https://example.com:8443/"));
  assert.ok(!isSameOrigin("data:text/plain,a", "data:text/plain,a"));
  assert.ok(!isSameOrigin("not an address", "not an address"));
});

test("a reading of a shared tab at the address it was listed at goes ahead", () => {
  assert.equal(readingRefusalFor({}), null);
  // Fragments only move within the page.
  assert.equal(readingRefusalFor({ liveUrl: "https://mail.example.com/inbox#message-3" }), null);
});

test("each reason a reading is refused, and whether the tab leaves the record", () => {
  const cases = [
    [{ entry: null }, refusalNames.tabNotShared, false],
    [{ isTabOpen: false }, refusalNames.tabNotShared, true],
    [{ liveUrl: undefined }, refusalNames.grantEnded, false],
    [{ liveUrl: "https://www.example.com/inbox" }, refusalNames.tabNotShared, true],
    [{ blockedHostNames: ["example.com"] }, refusalNames.siteBlocked, false],
    [{ blockedHostNames: ["mail.example.com"] }, refusalNames.siteBlocked, false],
    [{ liveUrl: "https://mail.example.com/inbox?page=2" }, refusalNames.tabChanged, false],
    [{ commandUrl: "https://mail.example.com/sent" }, refusalNames.tabChanged, false],
  ];
  for (const [changes, expectedRefusal, expectedDropsTab] of cases) {
    assert.deepEqual(readingRefusalFor(changes), { refusal: expectedRefusal, dropsTab: expectedDropsTab }, JSON.stringify(changes));
  }
  // A blocked site that only looks alike doesn't block it.
  assert.equal(readingRefusalFor({ blockedHostNames: ["ail.example.com", "example.co"] }), null);
});

test("a shared tab now at an address the policy never allows leaves the record", () => {
  const localEntry = { tabId: 1, documentId: "DOCUMENT-1", origin: "http://printer.local" };
  assert.deepEqual(
    readingRefusal({ entry: localEntry, isTabOpen: true, liveUrl: "http://printer.local/", commandUrl: "http://printer.local/", blockedHostNames: [] }),
    { refusal: refusalNames.tabNotShared, dropsTab: true },
  );
});

test("listing keeps, omits or drops each shared tab by the reading rules", () => {
  const listing = (changes) => listingDecision({ entry, isTabOpen: true, liveUrl: "https://mail.example.com/inbox", blockedHostNames: [], ...changes });
  assert.equal(listing({}), "list");
  assert.equal(listing({ isTabOpen: false }), "drop");
  assert.equal(listing({ liveUrl: "https://example.org/" }), "drop");
  assert.equal(listing({ liveUrl: undefined }), "omit");
  assert.equal(listing({ blockedHostNames: ["example.com"] }), "omit");
});

test("drops only the fragment of an address", () => {
  assert.equal(addressWithoutFragment("https://example.com/a?b=c#d"), "https://example.com/a?b=c");
  assert.equal(addressWithoutFragment("https://example.com/a"), "https://example.com/a");
});

test("a reading drops a tab only while it is still shared with the document it used", () => {
  assert.ok(isStillSharingDocument(sharedTabs, 42, "DOCUMENT-1"));
  assert.ok(!isStillSharingDocument(sharedTabs, 42, "DOCUMENT-2"));
  assert.ok(!isStillSharingDocument(sharedTabs, 7, "DOCUMENT-1"));
  assert.deepEqual(withoutTabIfStillSharingDocument(sharedTabs, 42, "DOCUMENT-1"), {});
  // The user shared the tab again meanwhile: the newer share stays.
  const sharedAgain = withTabShared(sharedTabs, { tabId: 42, documentId: "DOCUMENT-2", url: "https://mail.example.com/" });
  assert.equal(withoutTabIfStillSharingDocument(sharedAgain, 42, "DOCUMENT-1"), sharedAgain);
});
