import wireProtocol from "./wire-protocol.js";

// The names and keys of the messages between the extension and OpenClicky, read from
// wire-protocol.js, generated from wire-protocol.json (a JSON module import fails a service
// worker's restart), the one list the Swift side (`BrowserWireProtocol`) is held to by a
// test. Use them as `commandKeys.blockedSites` or `refusalNames.tabNotShared`: a name the
// file doesn't list throws when it is read, so a typo or a key renamed in the file fails
// at once instead of sending a message OpenClicky can't read.
function namesFrom(wireNames) {
  const wireNamesByPropertyName = Object.freeze(
    Object.fromEntries(wireNames.map((wireName) => [camelCased(wireName), wireName])),
  );
  return new Proxy(wireNamesByPropertyName, {
    get(listedNames, propertyName) {
      if (!Object.hasOwn(listedNames, propertyName)) {
        throw new Error(`wire-protocol.json lists no name for ${String(propertyName)}`);
      }
      return listedNames[propertyName];
    },
  });
}

// `list_shared_tabs` → `listSharedTabs`; names already in camel case stay as they are.
function camelCased(wireName) {
  return wireName.replace(/_([a-z])/g, (_, letter) => letter.toUpperCase());
}

export { wireProtocol };
export const commandNames = namesFrom(wireProtocol.commands);
export const resultNames = namesFrom(wireProtocol.results);
export const refusalNames = namesFrom(wireProtocol.refusals);
export const elementRoleNames = namesFrom(wireProtocol.elementRoles);
export const commandKeys = namesFrom(wireProtocol.keys.command);
export const responseKeys = namesFrom(wireProtocol.keys.response);
export const sharedTabKeys = namesFrom(wireProtocol.keys.sharedTab);
export const pageKeys = namesFrom(wireProtocol.keys.page);
export const elementKeys = namesFrom(wireProtocol.keys.element);
export const limitKeys = namesFrom(wireProtocol.keys.limits);
