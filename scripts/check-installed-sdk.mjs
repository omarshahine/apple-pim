import { readFileSync } from "node:fs";
import { resolve, join } from "node:path";
import { pathToFileURL } from "node:url";

const root = resolve("openclaw/node_modules/openclaw");
const version = JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version;
const sdk = await import(pathToFileURL(join(root, "dist/plugin-sdk/channel-ingress-runtime.js")).href);
if (typeof sdk.defineStableChannelIngressIdentity !== "function" || typeof sdk.resolveChannelMessageIngress !== "function") {
  throw new Error("Installed SDK is missing the channel ingress runtime exports");
}
const address = "sender@example.com";
const identity = sdk.defineStableChannelIngressIdentity({
  key: "email", normalize: (value) => value.trim().toLowerCase(),
  sensitivity: "pii", authentication: "verified",
});
// Both positive and negative cases matter: an ignored policy must fail whether
// the runtime defaults to admitting everything or blocking everything.
for (const [authentication, minimum, admission] of [
  ["unverified", "unverified", "dispatch"],
  ["unverified", "verified", "drop"],
  ["verified", "verified", "dispatch"],
]) {
  const result = await sdk.resolveChannelMessageIngress({
    channelId: "synthetic", accountId: "synthetic", identity,
    subject: { stableId: address, authentication: { email: authentication } },
    conversation: { kind: "direct", id: "synthetic" },
    event: { kind: "message", authMode: "inbound", mayPair: false },
    policy: { dmPolicy: "allowlist", groupPolicy: "disabled", minIdentifierAuthentication: minimum },
    allowFrom: [address],
  });
  if (result?.ingress?.admission !== admission) {
    throw new Error("Installed SDK does not enforce minIdentifierAuthentication");
  }
}
console.log(version);
