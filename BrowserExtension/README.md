# OpenClicky browser extension

Lets OpenClicky's background jobs read the tabs you share, and nothing else. It is read-only: it can list your shared tabs and read a shared tab's visible text, headings, links, buttons and form-field labels. It never reads what is typed into a form field (the text of an editor on the page, like a draft, is part of the page's text), never acts on a page, and never sees a tab you didn't share.

## Load it (Developer mode)

Branded Chrome ignores `--load-extension`, so the extension is loaded by hand, once per browser profile. OpenClicky's Settings › Browser › **Copy to a folder** puts a copy without the tests in `~/Library/Application Support/OpenClicky/BrowserExtension`; pick that folder, or this one when developing:

- **Chrome:** open `chrome://extensions`, turn on **Developer mode** (top right), click **Load unpacked** and pick this `BrowserExtension` folder.
- **Edge:** open `edge://extensions`, turn on **Developer mode** (left), click **Load unpacked** and pick this folder.
- **Brave:** open `brave://extensions`, turn on **Developer mode** (top right), click **Load unpacked** and pick this folder.

The extension's id is always `kfdeclbmfkaeleegmcjnedngclaccfog`: `manifest.json` carries a fixed public key, and OpenClicky only talks to that id.

## Use it

Click the OpenClicky button in the toolbar on a tab:

- **Share** lets OpenClicky read this tab. The share ends when you click **Unshare**, close the tab, or another page loads in it, a reload included.
- **Pause** stops every reading, of every tab, until you click **Resume**.

Pages that are never shared: browser pages, pages at an IP address and pages on your Mac or local network (`localhost`, `.local`, `home.arpa`, `.internal`, single-word names). Sites you block in OpenClicky's settings are refused at every reading.

## Tests

`node --test` in this folder (no dependencies). After changing `wire-protocol.json`, run `npm run generate`, which rewrites `wire-protocol.js`, the copy the extension imports (a service worker that imports JSON doesn't start again); a test fails while they differ. `tests/site-policy-cases.json` is shared with the Swift tests, so both copies of the site policy answer the same cases.
