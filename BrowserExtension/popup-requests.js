// What the popup asks the service worker, the one place the shared-tab record and the
// pause switch are changed. Each request is `{ request, tabId }` and is answered with the
// popup's state for that tab: `{ isPaused, isShared, shareRefusalReason }`.
export const popupRequests = Object.freeze({
  showState: "showState",
  share: "share",
  unshare: "unshare",
  pause: "pause",
  resume: "resume",
});
