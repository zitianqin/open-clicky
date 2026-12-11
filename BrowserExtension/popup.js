import { popupRequests } from "./popup-requests.js";

// The toolbar popup: Share or Unshare for the tab it was opened on, and Pause or Resume for
// every reading. Opening it is what lets the browser give the extension this tab; the
// service worker keeps the record and answers with the state to show.

const tabStateLine = document.getElementById("tab-state");
const shareButton = document.getElementById("share-button");
const pauseButton = document.getElementById("pause-button");

const [currentTab] = await chrome.tabs.query({ active: true, currentWindow: true });
let shownState = await ask(popupRequests.showState);

shareButton.addEventListener("click", async () => {
  shownState = await ask(shownState.isShared ? popupRequests.unshare : popupRequests.share);
});
pauseButton.addEventListener("click", async () => {
  shownState = await ask(shownState.isPaused ? popupRequests.resume : popupRequests.pause);
});

async function ask(request) {
  shareButton.disabled = true;
  pauseButton.disabled = true;
  const popupState = await chrome.runtime.sendMessage({ request, tabId: currentTab?.id ?? null });
  show(popupState);
  return popupState;
}

function show({ isPaused, isShared, shareRefusalReason }) {
  const stateSentences = [];
  if (isShared) stateSentences.push("This tab is shared with OpenClicky.");
  if (shareRefusalReason !== null) stateSentences.push(shareRefusalReason);
  if (isPaused) stateSentences.push("Paused: OpenClicky can't read any tab.");
  tabStateLine.textContent = stateSentences.join(" ");
  shareButton.textContent = isShared ? "Unshare" : "Share";
  shareButton.disabled = !isShared && shareRefusalReason !== null;
  pauseButton.textContent = isPaused ? "Resume" : "Pause";
  pauseButton.disabled = false;
}
