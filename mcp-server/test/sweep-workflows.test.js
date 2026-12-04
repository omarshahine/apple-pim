import { it, expect } from "vitest";
import { readFileSync, writeFileSync, mkdirSync, mkdtempSync, rmSync, existsSync, copyFileSync } from "node:fs";
import { execFileSync, spawn } from "node:child_process";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { createServer } from "node:http";
import { load } from "js-yaml";

const root = resolve(import.meta.dirname, "../..");
const workflow = (name) => load(readFileSync(join(root, `.github/workflows/${name}.yml`), "utf8"));

for (const kind of ["declarations-only", "ignores-policy", "working-runtime"]) {
  it(`checks installed SDK runtime behavior: ${kind}`, () => {
    const temp = mkdtempSync(join(tmpdir(), "pim-sdk-test-"));
    try {
      const sdk = join(temp, "openclaw/node_modules/openclaw");
      mkdirSync(join(sdk, "dist/plugin-sdk"), { recursive: true });
      writeFileSync(join(sdk, "package.json"), JSON.stringify({ version: "1.0.0", type: "module" }));
      writeFileSync(join(sdk, "dist/plugin-sdk/channel-ingress-runtime.d.ts"),
        "declare function defineStableChannelIngressIdentity(): void; declare function resolveChannelMessageIngress(): void; type minIdentifierAuthentication = string;");
      if (kind !== "declarations-only") {
        const admission = kind === "working-runtime"
          ? 'params.subject.authentication.email === "verified" || params.policy.minIdentifierAuthentication === "unverified" ? "dispatch" : "drop"'
          : '"dispatch"';
        writeFileSync(join(sdk, "dist/plugin-sdk/channel-ingress-runtime.js"),
          `export const defineStableChannelIngressIdentity = value => value; export async function resolveChannelMessageIngress(params) { return { ingress: { admission: ${admission} } }; }`);
      }
      const run = () => execFileSync(process.execPath, [join(root, "scripts/check-installed-sdk.mjs")], { cwd: temp, encoding: "utf8", stdio: "pipe" });
      if (kind === "working-runtime") expect(run().trim()).toBe("1.0.0");
      else expect(run).toThrow();
    } finally { rmSync(temp, { recursive: true, force: true }); }
  });
}

it("does not launch curl if the registry deadline expires before remaining is computed", () => {
  const temp = mkdtempSync(join(tmpdir(), "pim-deadline-test-"));
  try {
    const marker = join(temp, "curl-started");
    writeFileSync(join(temp, "curl"), '#!/bin/bash\ntouch "$CURL_MARKER"\nexit 22\n', { mode: 0o755 });
    const script = workflow("publish-npm").jobs.publish.steps.find((step) => step.name.startsWith("Verify the published version")).run
      .replace('remaining=$((deadline - SECONDS))', 'SECONDS=$deadline\nremaining=$((deadline - SECONDS))');
    expect(() => execFileSync("bash", ["-e", "-o", "pipefail", "-c", script], {
      cwd: temp, stdio: "pipe", env: { ...process.env, PATH: `${temp}:${process.env.PATH}`, CURL_MARKER: marker },
    })).toThrow();
    expect(existsSync(marker)).toBe(false);
  } finally { rmSync(temp, { recursive: true, force: true }); }
});

it("entitlement parser accepts only a plist Boolean true", () => {
  const source = readFileSync(join(root, "scripts/build-helper-app.sh"), "utf8");
  const parser = source.match(/if ! printf[^\n]+python3 -c '\n([\s\S]+?)\n' "\$required"/)[1];
  for (const value of ["<true/>", "<false/>", "<string>true</string>", "<integer>1</integer>"]) {
    let accepted = true;
    try {
      execFileSync("python3", ["-c", parser, "synthetic.entitlement"], {
        input: `<plist><dict><key>synthetic.entitlement</key>${value}</dict></plist>`, stdio: ["pipe", "pipe", "pipe"],
      });
    } catch { accepted = false; }
    expect(accepted).toBe(value === "<true/>");
  }
});

it.skipIf(process.platform !== "darwin")("helper ignores user zsh startup code and preserves argv", () => {
  const temp = mkdtempSync(join(tmpdir(), "pim-launcher-test-"));
  try {
    mkdirSync(join(temp, "Contents/MacOS"), { recursive: true });
    mkdirSync(join(temp, "Contents/Resources"), { recursive: true });
    writeFileSync(join(temp, ".zshenv"), "print unwanted-startup-code\n");
    writeFileSync(join(temp, "Contents/Resources/pim-helper.sh"), 'printf "%s\\n" "$@"\n');
    const binary = join(temp, "Contents/MacOS/pim-helper");
    execFileSync("/usr/bin/clang", [join(root, "helper/launcher.c"), "-o", binary]);
    const output = execFileSync(binary, ["synthetic arg", "--sample"], {
      env: { ...process.env, ZDOTDIR: temp }, encoding: "utf8",
    });
    expect(output).toBe("synthetic arg\n--sample\n");
  } finally { rmSync(temp, { recursive: true, force: true }); }
});

it("ClawHub metadata remains data when it contains shell syntax", () => {
  const step = workflow("publish-clawhub").jobs.publish.steps.find((step) => step.id === "publish");
  expect(step.env.CHANGELOG).toBe("${{ steps.changelog.outputs.text }}");
  expect(step.run).not.toContain("${{");
  const temp = mkdtempSync(join(tmpdir(), "pim-publish-test-"));
  try {
    const marker = join(temp, "unexpected");
    const changelog = `Synthetic $(touch ${marker}) \`touch ${marker}\` "quoted"`;
    writeFileSync(join(temp, "clawhub"), '#!/bin/bash\nprintf "%s\\n" "$@" > "$ARGS_FILE"\n', { mode: 0o755 });
    execFileSync("bash", ["-e", "-o", "pipefail", "-c", step.run], {
      cwd: temp,
      env: { ...process.env, PATH: `${temp}:${process.env.PATH}`, CHANGELOG: changelog,
        VERSION: "1.0.0", GITHUB_OUTPUT: join(temp, "output"), ARGS_FILE: join(temp, "args") },
    });
    expect(existsSync(marker)).toBe(false);
    expect(readFileSync(join(temp, "args"), "utf8")).toContain(changelog);
  } finally { rmSync(temp, { recursive: true, force: true }); }
});

it("registry verification bounds a stalled request by the overall deadline", async () => {
  const steps = workflow("publish-npm").jobs.publish.steps;
  const script = steps.find((step) => step.name.startsWith("Verify the published version")).run;
  expect(script).toContain('--max-time "$remaining"');
  const sockets = new Set();
  const server = createServer(() => {});
  server.on("connection", (socket) => { sockets.add(socket); socket.on("close", () => sockets.delete(socket)); });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  const start = Date.now();
  try {
    const run = script.replace("SECONDS + 300", "SECONDS + 1")
      .replace('URL="https://registry.npmjs.org/apple-pim-cli/${VERSION}"', `URL="http://127.0.0.1:${server.address().port}"`);
    const child = spawn("bash", ["-e", "-o", "pipefail", "-c", run], { stdio: "ignore" });
    const code = await new Promise((done) => child.on("exit", done));
    expect(code).toBe(1);
    expect(Date.now() - start).toBeLessThan(2500);
  } finally {
    for (const socket of sockets) socket.destroy();
    await new Promise((done) => server.close(done));
  }
});

it("tap push conflicts refresh the formula and preserve a concurrent newer release", () => {
  const temp = mkdtempSync(join(tmpdir(), "pim-tap-test-"));
  const git = (cwd, ...args) => execFileSync("git", args, { cwd, stdio: "pipe", encoding: "utf8" });
  const formula = (version) => `class Synthetic < Formula\n  url "https://example.com/apple-pim-clis-${version}-universal.zip"\n  sha256 "${"a".repeat(64)}"\nend\n`;
  try {
    mkdirSync(join(temp, "source/scripts"), { recursive: true });
    copyFileSync(join(root, "scripts/update-tap-formula.py"), join(temp, "source/scripts/update-tap-formula.py"));
    git(temp, "init", "--bare", "--initial-branch=main", "remote.git");
    git(temp, "clone", "remote.git", "tap");
    const tap = join(temp, "tap");
    git(tap, "config", "user.name", "Synthetic");
    git(tap, "config", "user.email", "synthetic@example.com");
    writeFileSync(join(tap, "formula.rb"), formula("1.0.0"));
    git(tap, "add", "formula.rb"); git(tap, "commit", "-m", "initial fixture"); git(tap, "push", "origin", "main");
    git(temp, "clone", "remote.git", "writer");
    const writer = join(temp, "writer");
    git(writer, "config", "user.name", "Synthetic"); git(writer, "config", "user.email", "synthetic@example.com");
    writeFileSync(join(writer, "formula.rb"), formula("3.0.0"));
    git(writer, "add", "formula.rb"); git(writer, "commit", "-m", "newer fixture"); git(writer, "push", "origin", "main");
    const script = workflow("publish-homebrew").jobs.bump.steps.find((step) => step.name.startsWith("Update, commit")).run;
    execFileSync("bash", ["-e", "-o", "pipefail", "-c", script], {
      cwd: temp, stdio: "pipe", env: { ...process.env, FORMULA_PATH: "formula.rb", NEW_VER: "2.0.0",
        NEW_URL: "https://example.com/apple-pim-clis-2.0.0-universal.zip", NEW_SHA: "b".repeat(64) },
    });
    expect(readFileSync(join(tap, "formula.rb"), "utf8")).toBe(formula("3.0.0"));
    expect(git(tap, "rev-parse", "HEAD").trim()).toBe(git(writer, "rev-parse", "HEAD").trim());
  } finally { rmSync(temp, { recursive: true, force: true }); }
});

it("deploys current main even when an old run displaced a newer pending deployment", () => {
  const temp = mkdtempSync(join(tmpdir(), "pim-site-test-"));
  const git = (cwd, ...args) => execFileSync("git", args, { cwd, stdio: "pipe", encoding: "utf8" }).trim();
  try {
    git(temp, "init", "--bare", "--initial-branch=main", "remote.git");
    git(temp, "clone", "remote.git", "checkout");
    const checkout = join(temp, "checkout");
    git(checkout, "config", "user.name", "Synthetic"); git(checkout, "config", "user.email", "synthetic@example.com");
    mkdirSync(join(checkout, "site"));
    writeFileSync(join(checkout, "site/index.html"), "synthetic site");
    git(checkout, "add", "site"); git(checkout, "commit", "-m", "site fixture");
    const trigger = git(checkout, "rev-parse", "HEAD");
    writeFileSync(join(checkout, "unrelated.txt"), "synthetic unrelated change");
    git(checkout, "add", "unrelated.txt"); git(checkout, "commit", "-m", "unrelated fixture"); git(checkout, "push", "origin", "main");
    const script = workflow("deploy-site").jobs.deploy.steps.find((step) => step.id === "current").run;
    const run = () => {
      const output = join(temp, "output");
      writeFileSync(output, "");
      execFileSync("bash", ["-e", "-o", "pipefail", "-c", script], {
        cwd: checkout, stdio: "pipe", env: { ...process.env, GITHUB_SHA: trigger, GITHUB_OUTPUT: output },
      });
      return readFileSync(output, "utf8");
    };
    git(checkout, "checkout", "--detach", trigger);
    expect(run()).toContain("revision=");
    expect(git(checkout, "rev-parse", "HEAD")).toBe(git(checkout, "rev-parse", "origin/main"));
    git(checkout, "checkout", "main");
    writeFileSync(join(checkout, "site/index.html"), "newer synthetic site");
    git(checkout, "add", "site"); git(checkout, "commit", "-m", "newer site fixture"); git(checkout, "push", "origin", "main");
    git(checkout, "checkout", "--detach", trigger);
    expect(run()).toContain("revision=");
    expect(readFileSync(join(checkout, "site/index.html"), "utf8")).toBe("newer synthetic site");
  } finally { rmSync(temp, { recursive: true, force: true }); }
});

it("runs portable workflow checks on Linux and gates launcher checks on macOS source changes", () => {
  const jobs = workflow("tests").jobs;
  expect(jobs["workflow-tests"]["runs-on"]).toBe("ubuntu-latest");
  expect(jobs["workflow-tests"].steps.some((step) => step.run?.includes("--run test/sweep-workflows.test.js"))).toBe(true);
  const commands = jobs["workflow-tests"].steps.map((step) => step.run);
  expect(commands.indexOf("npm install")).toBeLessThan(commands.indexOf("npm install --prefix mcp-server"));
  const filter = load(jobs.changes.steps.find((step) => step.id === "filter").with.filters);
  expect(filter.node).toContain("helper/launcher.c");
  expect(filter.node).toContain("helper/pim-helper");
  expect(filter.node).toContain("helper/Info.plist");
});
