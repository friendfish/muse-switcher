import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const REPO_ROOT = path.resolve(__dirname, "..", "..");

test("scripts/*.sh stay compatible with macOS /bin/bash 3.2 under set -u (no empty arrays or Bash 4+ syntax)", () => {
  const scriptsDir = path.join(REPO_ROOT, "scripts");
  const shFiles = fs
    .readdirSync(scriptsDir)
    .filter((f) => f.endsWith(".sh"))
    .sort();
  assert.ok(shFiles.includes("build-app.sh"));
  assert.ok(shFiles.includes("build-dmg.sh"));
  assert.ok(shFiles.includes("test-group-session.sh"));

  for (const name of shFiles) {
    const content = fs.readFileSync(path.join(scriptsDir, name), "utf8");
    const lines = content.split(/\r?\n/).filter((line) => !/^\s*#/.test(line));
    const codeOnly = lines.join("\n");

    // macOS /bin/bash 3.2.57 throws `unbound variable` when expanding an empty array under `set -u`:
    assert.equal(
      /^[ \t]*[A-Za-z_][A-Za-z0-9_]*=\(\s*\)/m.test(codeOnly),
      false,
      `${name} must not initialize an empty Bash array under set -u (incompatible with macOS Bash 3.2)`
    );
    // Forbid Bash 4+-only builtins/expansions unavailable in macOS /bin/bash 3.2.57:
    assert.equal(
      /\b(?:declare\s+-A|mapfile|readarray)\b|\$\{[A-Za-z_][A-Za-z0-9_]*(?:,,|\^\^)\}|&>>|\|&/.test(codeOnly),
      false,
      `${name} must not use Bash 4+ syntax unavailable in macOS /bin/bash 3.2`
    );
  }
});

test("/bin/bash scripts/build-app.sh executes release (-O -> dist/) and --candidate (-O -DMUSE_POC_CANDIDATE_BUILD -> dist/candidate/) cleanly", () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "muse-build-app-test-"));
  try {
    const stageRoot = path.join(tmpDir, "repo");
    const stubBin = path.join(tmpDir, "stub-bin");
    fs.mkdirSync(path.join(stageRoot, "scripts"), { recursive: true });
    fs.mkdirSync(path.join(stageRoot, "macos", "Sources"), { recursive: true });
    fs.mkdirSync(path.join(stageRoot, "icons"), { recursive: true });
    fs.mkdirSync(path.join(stageRoot, "tools"), { recursive: true });
    fs.mkdirSync(stubBin, { recursive: true });

    fs.copyFileSync(
      path.join(REPO_ROOT, "scripts", "build-app.sh"),
      path.join(stageRoot, "scripts", "build-app.sh")
    );
    fs.copyFileSync(
      path.join(REPO_ROOT, "macos", "Info.plist"),
      path.join(stageRoot, "macos", "Info.plist")
    );
    for (const iconFile of ["AppIcon.icns", "trayTemplate.png", "trayTemplate@2x.png"]) {
      fs.copyFileSync(
        path.join(REPO_ROOT, "icons", iconFile),
        path.join(stageRoot, "icons", iconFile)
      );
    }
    fs.writeFileSync(path.join(stageRoot, "tools", "render_icon.swift"), "// stub\n", "utf8");

    const realSwiftSources = fs
      .readdirSync(path.join(REPO_ROOT, "macos", "Sources"))
      .filter((f) => f.endsWith(".swift"));
    assert.ok(realSwiftSources.length >= 19);
    for (const srcName of realSwiftSources) {
      fs.writeFileSync(
        path.join(stageRoot, "macos", "Sources", srcName),
        `// stub ${srcName}\n`,
        "utf8"
      );
    }

    const writeStub = (cmdName: string, body: string) => {
      const p = path.join(stubBin, cmdName);
      fs.writeFileSync(p, `#!/usr/bin/env bash\nset -euo pipefail\n${body}\n`, {
        encoding: "utf8",
        mode: 0o755,
      });
    };

    writeStub(
      "npm",
      `if [ "\${1:-}" = "run" ] && [ "\${2:-}" = "build:ui" ]; then
  mkdir -p "$PWD/dist-renderer"
  echo "<!doctype html><title>ui</title>" > "$PWD/dist-renderer/index.html"
elif [ "\${1:-}" = "run" ] && [ "\${2:-}" = "build:mobile" ]; then
  mkdir -p "$PWD/dist-mobile"
  echo "<!doctype html><title>mobile</title>" > "$PWD/dist-mobile/index.html"
fi`
    );
    writeStub("swift", "exit 0");
    writeStub("iconutil", "exit 0");
    writeStub("codesign", "exit 0");
    writeStub(
      "swiftc",
      `node -e '
const fs = require("node:fs");
const args = process.argv.slice(1);
fs.writeFileSync(process.env.SWIFTC_ARGV_JSON, JSON.stringify(args), "utf8");
const outIdx = args.indexOf("-o");
if (outIdx < 0 || !args[outIdx + 1]) {
  console.error("Missing -o output path");
  process.exit(2);
}
for (const a of args) {
  if (a.endsWith(".swift") && !fs.existsSync(a)) {
    console.error("Missing swift source: " + a);
    process.exit(3);
  }
}
fs.writeFileSync(args[outIdx + 1], "#!/bin/sh\\nexit 0\\n", { mode: 0o755 });
' -- "$@"`
    );

    const bashBin = fs.existsSync("/bin/bash") ? "/bin/bash" : "bash";
    const basePath = `${stubBin}${path.delimiter}${process.env.PATH ?? ""}`;

    // 1. Standard release build (`build-app.sh` with no arguments):
    const relArgsJson = path.join(tmpDir, "release-argv.json");
    const relRun = spawnSync(bashBin, [path.join(stageRoot, "scripts", "build-app.sh")], {
      cwd: stageRoot,
      env: { ...process.env, PATH: basePath, SWIFTC_ARGV_JSON: relArgsJson },
      encoding: "utf8",
    });
    assert.equal(relRun.status, 0, `release build-app.sh failed: ${relRun.stderr || relRun.stdout}`);

    const relArgv: string[] = JSON.parse(fs.readFileSync(relArgsJson, "utf8"));
    assert.equal(relArgv.includes(""), false, "release swiftc argv must not contain empty tokens");
    assert.equal(relArgv.filter((a) => a === "-O").length, 1, "release must pass -O exactly once");
    assert.equal(
      relArgv.filter((a) => a === "-DMUSE_POC_CANDIDATE_BUILD").length,
      0,
      "release must NOT pass -DMUSE_POC_CANDIDATE_BUILD"
    );
    const relBinPath = path.join(
      stageRoot,
      "dist",
      "Muse Switcher.app",
      "Contents",
      "MacOS",
      "MuseSwitcher"
    );
    assert.equal(fs.existsSync(relBinPath), true, "release binary must be linked in dist/Muse Switcher.app");
    assert.equal(
      fs.existsSync(path.join(stageRoot, "dist", "candidate")),
      false,
      "release build must not create dist/candidate"
    );

    // 2. Separate candidate build (`build-app.sh --candidate`):
    const candArgsJson = path.join(tmpDir, "candidate-argv.json");
    const candRun = spawnSync(
      bashBin,
      [path.join(stageRoot, "scripts", "build-app.sh"), "--candidate"],
      {
        cwd: stageRoot,
        env: { ...process.env, PATH: basePath, SWIFTC_ARGV_JSON: candArgsJson },
        encoding: "utf8",
      }
    );
    assert.equal(candRun.status, 0, `candidate build-app.sh failed: ${candRun.stderr || candRun.stdout}`);

    const candArgv: string[] = JSON.parse(fs.readFileSync(candArgsJson, "utf8"));
    assert.equal(candArgv.includes(""), false, "candidate swiftc argv must not contain empty tokens");
    assert.equal(candArgv.filter((a) => a === "-O").length, 1, "candidate must pass -O exactly once");
    assert.equal(
      candArgv.filter((a) => a === "-DMUSE_POC_CANDIDATE_BUILD").length,
      1,
      "candidate must pass -DMUSE_POC_CANDIDATE_BUILD exactly once"
    );
    const candBinPath = path.join(
      stageRoot,
      "dist",
      "candidate",
      "Muse Switcher.app",
      "Contents",
      "MacOS",
      "MuseSwitcher"
    );
    assert.equal(
      fs.existsSync(candBinPath),
      true,
      "candidate binary must be linked in dist/candidate/Muse Switcher.app"
    );
    assert.equal(
      fs.existsSync(relBinPath),
      true,
      "candidate build must preserve existing release dist/Muse Switcher.app"
    );
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});
