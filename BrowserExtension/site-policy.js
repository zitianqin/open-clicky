// Which page addresses OpenClicky may read: the extension's own copy of the rules in
// `BrowserSitePolicy.swift` and `WebAddressHost.swift`, which OpenClicky checks again on
// receipt. Both are held to the same cases by tests/site-policy-cases.json.
//
// `siteRefusalForAddress(address, blockedHostNames)` is null when the page may be read, or
// one of `siteRefusalKinds` (with the blocked host name for `blocked`). The blocked host
// names are the ones the latest command carried; with none, only the rules no setting can
// change are checked, as Share does.
//
// One known difference: an address Foundation can't parse at all (`https://exa mple.com/`)
// is `schemeNotAllowed` in Swift and `hostUnreadable` here; both refuse it.

export const siteRefusalKinds = Object.freeze({
  schemeNotAllowed: "schemeNotAllowed",
  hostUnreadable: "hostUnreadable",
  ipAddress: "ipAddress",
  localNetwork: "localNetwork",
  blocked: "blocked",
});

const allowedSchemes = new Set(["http", "https"]);
// RFC 1035's limits on a name and on each of its labels.
const maximumHostNameByteCount = 253;
const maximumLabelByteCount = 63;
// Names for this Mac or the user's network (the Swift policy's `localNetworkNameSuffixes`),
// each with its subdomains; a single-label name is one too.
const localNetworkNameSuffixes = ["localhost", "local", "home.arpa", "internal"];

export function siteRefusalForAddress(address, blockedHostNames) {
  const scheme = /^([A-Za-z][A-Za-z0-9+.-]*):/.exec(address)?.[1]?.toLowerCase();
  if (!scheme || !allowedSchemes.has(scheme)) return { kind: siteRefusalKinds.schemeNotAllowed };
  const readHost = unambiguousHost(address);
  if (readHost === null) return { kind: siteRefusalKinds.hostUnreadable };
  const host = withoutOneTrailingDot(readHost);
  if (isIPAddress(host)) return { kind: siteRefusalKinds.ipAddress };
  if (!isWellFormedHostName(host)) return { kind: siteRefusalKinds.hostUnreadable };
  if (isOnTheUsersMachineOrNetwork(host)) return { kind: siteRefusalKinds.localNetwork };
  const blockingHostName = blockedHostNames.find((blockedHostName) => host === blockedHostName || host.endsWith(`.${blockedHostName}`));
  if (blockingHostName !== undefined) return { kind: siteRefusalKinds.blocked, blockedHostName: blockingHostName };
  return null;
}

// A blocked site as OpenClicky sends it: a well-formed host name that isn't an IP
// address, already lowercased, in ASCII and without a trailing dot (`BrowserSitePattern`).
// Anything else makes the command unreadable rather than a pattern that matches nothing.
export function isAcceptableBlockedHostName(hostName) {
  return typeof hostName === "string" && isWellFormedHostName(hostName) && !isIPAddress(hostName);
}

// The host the address reaches, lowercased, or null when it can't be named for sure: the
// same rules as `WebAddressHost.unambiguousHost`, which names a host only when Foundation's
// URL parser and the WHATWG one read it alike. So: no backslash; a scheme followed by `//`;
// in the scheme and host part, no percent sign and only the characters RFC 3986 allows
// there (Foundation reads anything else differently); no user or password part; a port of
// digits only; and an IPv4 address only as four decimal numbers.
function unambiguousHost(address) {
  if (address.includes("\\")) return null;
  const schemeSeparatorIndex = address.indexOf("://");
  if (schemeSeparatorIndex < 0) return null;
  if (!/^[A-Za-z][A-Za-z0-9+.-]*$/.test(address.slice(0, schemeSeparatorIndex))) return null;
  const addressAfterScheme = address.slice(schemeSeparatorIndex + 3);
  const authorityEndIndex = addressAfterScheme.search(/[/?#]/);
  const authority = authorityEndIndex < 0 ? addressAfterScheme : addressAfterScheme.slice(0, authorityEndIndex);
  if (!/^[A-Za-z0-9\-._~!$&'()*+,;=:@[\]]*$/.test(authority) || authority.includes("@")) return null;
  const hostAndPort = /^(?:\[([^\]]*)\]|([^:[\]]*))(?::(\d*))?$/.exec(authority);
  if (hostAndPort === null) return null;
  const host = (hostAndPort[1] ?? hostAndPort[2]).toLowerCase();
  if (host === "" || isIPv4AddressWrittenUnusually(host)) return null;
  return host;
}

// WHATWG reads a host whose last label is a number (decimal, or hexadecimal after `0x`) as
// an IPv4 address in any of several short forms; only the usual four decimal numbers, each
// 0 to 255 without a leading zero, read the same everywhere.
function isIPv4AddressWrittenUnusually(host) {
  const labels = withoutOneTrailingDot(host).split(".");
  if (!isNumericIPv4Label(labels.at(-1))) return false;
  const isUsualFourDecimalNumbers = labels.length === 4 && labels.every((label) =>
    /^(0|[1-9][0-9]{0,2})$/.test(label) && Number(label) <= 255);
  return !isUsualFourDecimalNumbers;
}

function isNumericIPv4Label(label) {
  if (label === "") return false;
  if (label.startsWith("0x")) return /^[0-9A-Fa-f]*$/.test(label.slice(2));
  return /^[0-9]+$/.test(label);
}

// `example.com.` and `example.com` are the same host; only one dot is dropped, so
// `example.com..` keeps an empty label.
function withoutOneTrailingDot(host) {
  return host.endsWith(".") ? host.slice(0, -1) : host;
}

// IPv6 (the only hosts with a colon), or a last label WHATWG reads as a number.
function isIPAddress(host) {
  return host.includes(":") || isNumericIPv4Label(withoutOneTrailingDot(host).split(".").at(-1));
}

// Lowercase ASCII letters, digits, hyphens and underscores, in non-empty labels, within
// RFC 1035's lengths (every character is ASCII here, so characters are bytes).
function isWellFormedHostName(host) {
  if (host === "" || host.length > maximumHostNameByteCount) return false;
  return host.split(".").every((label) => label !== "" && label.length <= maximumLabelByteCount && /^[a-z0-9_-]+$/.test(label));
}

function isOnTheUsersMachineOrNetwork(host) {
  return !host.includes(".") || localNetworkNameSuffixes.some((localSuffix) => host === localSuffix || host.endsWith(`.${localSuffix}`));
}
