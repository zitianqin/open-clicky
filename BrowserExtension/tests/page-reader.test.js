import { test } from "node:test";
import assert from "node:assert/strict";
import { elementRoleNames, limitKeys, wireProtocol } from "../wire-names.js";
import { pageCollectionLimits } from "../page-reader.js";

test("the page collects enough past each cap for the exact cut, and one element more", () => {
  const limits = Object.fromEntries(wireProtocol.keys.limits.map((limitKey) => [limitKey, 10]));
  limits[limitKeys.maximumListedElementCount] = 150;
  const collectionLimits = pageCollectionLimits(limits);
  assert.ok(collectionLimits.maximumTextCodeUnitCount >= 2 * 10);
  assert.ok(collectionLimits.maximumLabelCodeUnitCount >= 2 * 10);
  assert.ok(collectionLimits.maximumTitleCodeUnitCount >= 2 * 10);
  assert.equal(collectionLimits.maximumCollectedElementCount, 151);
  assert.deepEqual(Object.values(collectionLimits.roleNames).sort(), [...wireProtocol.elementRoles].sort());
  assert.equal(collectionLimits.roleNames.link, elementRoleNames.link);
});
