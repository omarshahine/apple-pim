import { readFileSync } from "node:fs";

/** Only the helper writes this marker, after its CLI child has returned. */
export function readHelperCompletion(path) {
  try {
    const text = readFileSync(path, "utf8").trim();
    if (!/^\d{1,3}$/.test(text)) return null;
    const code = Number(text);
    return code <= 255 ? code : null;
  } catch { return null; }
}

export async function waitForHelperCompletion(path, timeoutMs, isCancelled = () => false, pollMs = 50) {
  const deadline = Date.now() + timeoutMs;
  while (!isCancelled()) {
    const code = readHelperCompletion(path);
    if (code !== null) return code;
    const remaining = deadline - Date.now();
    if (remaining <= 0) break;
    await new Promise((resolve) => setTimeout(resolve, Math.min(pollMs, remaining)));
  }
  return null;
}
