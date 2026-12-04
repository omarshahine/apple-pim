import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const root = "openclaw/node_modules/openclaw";
const version = JSON.parse(readFileSync(join(root, "package.json"), "utf8")).version;
const dist = join(root, "dist");
const files = readdirSync(dist, { recursive: true }).filter((file) => /\.(?:m?js|[cm]?ts)$/.test(file));
if (!files.some((file) => file.startsWith("plugin-sdk/channel-ingress-runtime."))) {
  throw new Error("Installed SDK has no channel ingress runtime");
}
const missing = new Set(["defineStableChannelIngressIdentity", "resolveChannelMessageIngress", "minIdentifierAuthentication"]);
for (const file of files) {
  const text = readFileSync(join(dist, file), "utf8");
  for (const symbol of missing) if (text.includes(symbol)) missing.delete(symbol);
}
if (missing.size) throw new Error(`Installed SDK missing: ${[...missing].join(", ")}`);
console.log(version);
