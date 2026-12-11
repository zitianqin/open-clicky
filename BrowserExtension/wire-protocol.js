// Generated from wire-protocol.json by scripts/generate-browser-wire-protocol-module.mjs.
// Don't edit: change the JSON and run `npm run generate`.
export default {
  "version": 1,
  "nativeMessagingHostName": "com.openclicky.browser_bridge",
  "commands": [
    "list_shared_tabs",
    "read_page"
  ],
  "results": [
    "page",
    "refused",
    "shared_tabs"
  ],
  "refusals": [
    "command_unreadable",
    "grant_ended",
    "page_unreadable",
    "paused",
    "site_blocked",
    "tab_changed",
    "tab_not_shared"
  ],
  "elementRoles": [
    "button",
    "field",
    "heading",
    "link"
  ],
  "keys": {
    "command": [
      "blockedSites",
      "command",
      "id",
      "limits",
      "tab",
      "url",
      "version"
    ],
    "response": [
      "id",
      "page",
      "refusal",
      "result",
      "tabs",
      "version"
    ],
    "sharedTab": [
      "tab",
      "title",
      "url"
    ],
    "page": [
      "elements",
      "isElementListTruncated",
      "isTextTruncated",
      "text",
      "title",
      "url"
    ],
    "element": [
      "label",
      "role",
      "url"
    ],
    "limits": [
      "maximumAddressUTF8ByteCount",
      "maximumElementLabelUnicodeScalarCount",
      "maximumListedElementCount",
      "maximumPageTextUnicodeScalarCount",
      "maximumSharedTabCount",
      "maximumTitleUnicodeScalarCount"
    ]
  },
  "limitCeilings": {
    "maximumAddressUTF8ByteCount": 8192,
    "maximumElementLabelUnicodeScalarCount": 500,
    "maximumListedElementCount": 300,
    "maximumPageTextUnicodeScalarCount": 50000,
    "maximumSharedTabCount": 100,
    "maximumTitleUnicodeScalarCount": 1000
  }
};
