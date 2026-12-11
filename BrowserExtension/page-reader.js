import { elementRoleNames, limitKeys } from "./wire-names.js";

// What the service worker passes to `readVisibleTextAndElements` for a command's limits.
// The page collects a little more than each cap, so `pageResponse` can make the exact cut
// on whole characters and tell whether anything was left out: two UTF-16 code units per
// Unicode scalar the cap allows (the most a scalar takes), plus room for the character that crosses it (a
// character longer than that is cut inside, and OpenClicky cuts it again on receipt), and
// one element more than the list may hold.
export function pageCollectionLimits(limits) {
  return {
    maximumTextCodeUnitCount: 2 * limits[limitKeys.maximumPageTextUnicodeScalarCount] + characterCrossingTheCapCodeUnitCount,
    maximumLabelCodeUnitCount: 2 * limits[limitKeys.maximumElementLabelUnicodeScalarCount] + characterCrossingTheCapCodeUnitCount,
    maximumTitleCodeUnitCount: 2 * limits[limitKeys.maximumTitleUnicodeScalarCount] + characterCrossingTheCapCodeUnitCount,
    maximumCollectedElementCount: limits[limitKeys.maximumListedElementCount] + 1,
    roleNames: {
      heading: elementRoleNames.heading,
      link: elementRoleNames.link,
      button: elementRoleNames.button,
      field: elementRoleNames.field,
    },
  };
}

const characterCrossingTheCapCodeUnitCount = 256;

// Runs inside the shared page, injected by `chrome.scripting.executeScript` into the
// pinned document, in the extension's isolated world (the page's own scripts can't change
// what it sees). Self-contained, since only the function's source is sent, and given
// `pageCollectionLimits(limits)`. Returns `{ title, url, text, isTextCut, elements }`, each
// element `{ role, label, url }` with `url` null except for http and https links.
//
// It reads the page's rendered text (`innerText`, which leaves out hidden elements and what
// form fields hold, but keeps the text of editable regions: on many sites an editor is the
// page's content, and the user shared the tab) and the visible headings, links, buttons and
// form fields in document order, each by its label. It never reads what an input, text area
// or select holds: fields, editable regions included, are told apart by tag and type alone
// (a `role` attribute can't turn a password field into a "button" whose text is its value),
// the only `value` read is that of an `<input>` whose type makes it a button (its caption),
// and no field's own text is used as a label, its own or another element's.
export function readVisibleTextAndElements(collectionLimits) {
  const { roleNames } = collectionLimits;
  const buttonInputTypes = new Set(["button", "submit", "reset", "image"]);

  const collapsedWhitespace = (text) => (text ?? "").replace(/\s+/g, " ").trim();
  const cutTo = (text, maximumCodeUnitCount) => text.slice(0, maximumCodeUnitCount);

  const isInputButton = (element) => element.localName === "input" && buttonInputTypes.has(element.type);
  // Anything that holds what the user typed or chose, whatever role the page gave it.
  const isField = (element) => (element.localName === "input" && !buttonInputTypes.has(element.type))
    || element.localName === "textarea" || element.localName === "select" || element.isContentEditable === true;

  const roleOf = (element) => {
    if (isField(element)) return roleNames.field;
    if (isInputButton(element)) return roleNames.button;
    const tagName = element.localName;
    const ariaRole = element.getAttribute("role");
    if (/^h[1-6]$/.test(tagName) || ariaRole === "heading") return roleNames.heading;
    if ((tagName === "a" && element.hasAttribute("href")) || ariaRole === "link") return roleNames.link;
    return roleNames.button;
  };

  const labelledByText = (element) => (element.getAttribute("aria-labelledby") ?? "")
    .split(/\s+/)
    .map((labellingId) => document.getElementById(labellingId))
    .map((labellingElement) => (labellingElement === null || isField(labellingElement) ? "" : labellingElement.textContent))
    .join(" ");

  // The name a person sees for it, without ever touching what a field holds.
  const labelOf = (element) => {
    const candidates = [element.getAttribute("aria-label"), labelledByText(element)];
    if (isField(element)) {
      candidates.push(...Array.from(element.labels ?? [], (label) => label.innerText));
      candidates.push(element.getAttribute("placeholder"), element.getAttribute("title"));
    } else if (isInputButton(element)) {
      candidates.push(element.type === "image" ? element.getAttribute("alt") : element.value);
    } else {
      candidates.push(element.innerText, element.querySelector("img[alt]")?.getAttribute("alt"), element.getAttribute("title"));
    }
    return candidates.map(collapsedWhitespace).find((candidate) => candidate !== "") ?? "";
  };

  const isVisible = (element) => element.checkVisibility({ visibilityProperty: true, checkVisibilityCSS: true })
    && element.closest("[aria-hidden='true']") === null;

  const linkAddressOf = (element) => {
    const address = element.localName === "a" ? element.href : "";
    return /^https?:/i.test(address) ? address : null;
  };

  const elements = [];
  const candidateSelector = [
    "h1", "h2", "h3", "h4", "h5", "h6", "[role=heading]", "a[href]", "[role=link]", "button", "[role=button]",
    "input:not([type=hidden])", "textarea", "select", "[contenteditable]:not([contenteditable=false])",
  ].join(",");
  for (const element of document.querySelectorAll(candidateSelector)) {
    if (elements.length >= collectionLimits.maximumCollectedElementCount) break;
    if (!isVisible(element)) continue;
    const role = roleOf(element);
    const label = cutTo(labelOf(element), collectionLimits.maximumLabelCodeUnitCount);
    if (label === "") continue;
    elements.push({ role, label, url: role === roleNames.link ? linkAddressOf(element) : null });
  }

  const fullText = (document.body ?? document.documentElement).innerText ?? "";
  return {
    title: cutTo(document.title, collectionLimits.maximumTitleCodeUnitCount),
    url: location.href,
    text: cutTo(fullText, collectionLimits.maximumTextCodeUnitCount),
    isTextCut: fullText.length > collectionLimits.maximumTextCodeUnitCount,
    elements,
  };
}
