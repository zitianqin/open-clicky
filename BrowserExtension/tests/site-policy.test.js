import { test } from "node:test";
import assert from "node:assert/strict";
import sitePolicyCases from "./site-policy-cases.json" with { type: "json" };
import { siteRefusalForAddress, siteRefusalKinds, isAcceptableBlockedHostName } from "../site-policy.js";

// The same cases BrowserSitePolicyTests runs against the Swift policy.
for (const sitePolicyCase of sitePolicyCases.cases) {
  test(`site policy: ${sitePolicyCase.address} with ${sitePolicyCase.blockedHostName ?? "nothing"} blocked`, () => {
    const blockedHostNames = sitePolicyCase.blockedHostName === undefined ? [] : [sitePolicyCase.blockedHostName];
    const refusal = siteRefusalForAddress(sitePolicyCase.address, blockedHostNames);
    assert.equal(refusal?.kind ?? null, sitePolicyCase.refusal);
    if (refusal?.kind === siteRefusalKinds.blocked) assert.equal(refusal.blockedHostName, sitePolicyCase.blockedHostName);
  });
}

test("every refusal the shared cases name is one the extension knows", () => {
  const namedRefusals = new Set(sitePolicyCases.cases.map((sitePolicyCase) => sitePolicyCase.refusal).filter((refusal) => refusal !== null));
  assert.deepEqual([...namedRefusals].sort(), Object.values(siteRefusalKinds).sort());
});

test("only host names as OpenClicky stores them are accepted as blocked sites", () => {
  for (const hostName of ["example.com", "mail.example.com", "xn--bcher-kva.de", "a_b.example.net"]) {
    assert.ok(isAcceptableBlockedHostName(hostName), hostName);
  }
  for (const notAHostName of ["", "Example.com", "example.com.", "example..com", "*.example.com", "https://example.com", "127.0.0.1", "::1", "0x7f.1", "bücher.de", 42, null]) {
    assert.ok(!isAcceptableBlockedHostName(notAHostName), String(notAHostName));
  }
});
