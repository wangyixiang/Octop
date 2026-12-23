import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

import { buildSidecarEnv, readBundledDefaultEnv } from "./process-tree";

/**
 * Desktop builds carry no account system, so the sidecar env has to pin the
 * setup-password gate off. The access-token TTL stays at the server default:
 * the shell renews sessions with a device credential instead of a long token.
 */

function env(overrides: NodeJS.ProcessEnv = {}): NodeJS.ProcessEnv {
  return buildSidecarEnv(
    { PATH: "/usr/bin", OCTOP_PORT: "1", OCTOP_REQUIRE_SETUP_PASSWORD: "1", ...overrides },
    { octopHome: "/tmp/home", portableDir: "/tmp/portable", port: 51234, bindHost: "127.0.0.1" },
  );
}

test("buildSidecarEnv disables the wizard password gate", () => {
  assert.equal(env().OCTOP_REQUIRE_SETUP_PASSWORD, "0");
});

test("buildSidecarEnv leaves the access token TTL to the server", () => {
  assert.equal(env().OCTOP_ACCESS_TOKEN_TTL, undefined);
});

test("buildSidecarEnv keeps the identity and loopback pins", () => {
  const built = env();
  assert.equal(built.OCTOP_DESKTOP_SHELL, "1");
  assert.equal(built.OCTOP_SHELL_SHUTDOWN_STDIN, "1");
  assert.equal(built.OCTOP_HOME, "/tmp/home");
  // Built with node:path, so the separator follows the host.
  assert.equal(built.OCTOP_GREEN_PACKAGES, join("/tmp/portable", "packages"));
  assert.equal(built.OCTOP_BIND_HOST, "127.0.0.1");
  assert.equal(built.OCTOP_PORT, "51234");
  assert.equal(built.PYTHONNOUSERSITE, "1");
  assert.equal(built.PYTHONPYCACHEPREFIX, join("/tmp/home", "pyc"));
  assert.equal(built.PATH, "/usr/bin");
});

test("buildSidecarEnv drops an inherited PYTHONPATH", () => {
  assert.equal(env({ PYTHONPATH: "/opt/site-packages" }).PYTHONPATH, undefined);
});

test("buildSidecarEnv applies bundled defaults without overriding explicit host env or shell pins", () => {
  const built = buildSidecarEnv(
    {
      PATH: "/usr/bin",
      OCTOP_PORTAL_ORIGIN: "https://host-override.internal",
      NO_PROXY: "127.0.0.1,corp.local",
    },
    {
      octopHome: "/tmp/home",
      portableDir: "/tmp/portable",
      port: 51234,
      bindHost: "127.0.0.1",
      platform: "linux",
      bundledDefaults: {
        OCTOP_PORTAL_ORIGIN: "http://market.internal:9000",
        OCTOP_MARKET_REMOTE_ORIGIN: "http://market.internal:9000",
        SKILL_MARKET_ORIGIN: "http://market.internal:9000",
        SKILLSET_ORIGIN: "http://market.internal:9000",
        NO_PROXY: "127.0.0.1,localhost,market.internal",
        OCTOP_PORT: "9999",
        OCTOP_DESKTOP_SHELL: "0",
      },
    },
  );
  // Explicit host env wins over bundled default.
  assert.equal(built.OCTOP_PORTAL_ORIGIN, "https://host-override.internal");
  // Missing keys receive bundled defaults.
  assert.equal(built.OCTOP_MARKET_REMOTE_ORIGIN, "http://market.internal:9000");
  assert.equal(built.SKILL_MARKET_ORIGIN, "http://market.internal:9000");
  assert.equal(built.SKILLSET_ORIGIN, "http://market.internal:9000");
  // POSIX merges and deduplicates into both NO_PROXY and no_proxy.
  assert.equal(built.NO_PROXY, "127.0.0.1,corp.local,localhost,market.internal");
  assert.equal(built.no_proxy, "127.0.0.1,corp.local,localhost,market.internal");
  // Shell-owned pins can never be overridden by bundled defaults.
  assert.equal(built.OCTOP_PORT, "51234");
  assert.equal(built.OCTOP_DESKTOP_SHELL, "1");
});

test("buildSidecarEnv preserves explicit empty string from host env", () => {
  const built = buildSidecarEnv(
    {
      PATH: "/usr/bin",
      OCTOP_PORTAL_ORIGIN: "",
    },
    {
      octopHome: "/tmp/home",
      portableDir: "/tmp/portable",
      port: 51234,
      bindHost: "127.0.0.1",
      bundledDefaults: {
        OCTOP_PORTAL_ORIGIN: "http://market.internal:9000",
        SKILL_MARKET_ORIGIN: "http://market.internal:9000",
      },
    },
  );
  // Explicit empty string disables the remote catalog and must NOT be replaced.
  assert.equal(built.OCTOP_PORTAL_ORIGIN, "");
  assert.equal(built.SKILL_MARKET_ORIGIN, "http://market.internal:9000");
});

test("buildSidecarEnv handles case-insensitive host keys and NO_PROXY variants on Windows", () => {
  const built = buildSidecarEnv(
    {
      PATH: process.env.PATH ?? "C:\\Windows\\System32",
      octop_portal_origin: "https://host-lower.internal",
      No_Proxy: "127.0.0.1,corp.local",
    },
    {
      octopHome: "C:\\tmp\\home",
      portableDir: "C:\\tmp\\portable",
      port: 51234,
      bindHost: "127.0.0.1",
      platform: "win32",
      bundledDefaults: {
        OCTOP_PORTAL_ORIGIN: "http://market.internal:9000",
        SKILL_MARKET_ORIGIN: "http://market.internal:9000",
        no_proxy: "localhost,market.internal",
      },
    },
  );
  // Must NOT add a duplicate uppercase OCTOP_PORTAL_ORIGIN that would shadow host value.
  assert.equal(built.octop_portal_origin, "https://host-lower.internal");
  assert.equal(built.OCTOP_PORTAL_ORIGIN, undefined);
  assert.equal(built.SKILL_MARKET_ORIGIN, "http://market.internal:9000");
  // Collapses mixed-case NO_PROXY variants into a single canonical NO_PROXY key.
  assert.equal(built.NO_PROXY, "127.0.0.1,corp.local,localhost,market.internal");
  assert.equal(built.No_Proxy, undefined);
  assert.equal(built.no_proxy, undefined);

  if (process.platform === "win32") {
    const child = spawnSync(
      process.execPath,
      [
        "-e",
        "process.stdout.write(JSON.stringify({portal: process.env.OCTOP_PORTAL_ORIGIN, skill: process.env.SKILL_MARKET_ORIGIN, noProxy: process.env.NO_PROXY}))",
      ],
      { env: built, encoding: "utf8" },
    );
    assert.equal(child.status, 0);
    assert.deepEqual(JSON.parse(child.stdout), {
      portal: "https://host-lower.internal",
      skill: "http://market.internal:9000",
      noProxy: "127.0.0.1,corp.local,localhost,market.internal",
    });
  }
});

test("readBundledDefaultEnv supports UTF-8 BOM, returns {} when missing, and throws on malformed files", () => {
  const dir = mkdtempSync(join(tmpdir(), "octop-default-env-"));
  try {
    // Missing file is normal for public builds.
    assert.deepEqual(readBundledDefaultEnv(join(dir, "missing.json")), {});

    // UTF-8 BOM JSON must parse cleanly without silently falling back.
    const bomPath = join(dir, "bom.json");
    writeFileSync(
      bomPath,
      `\uFEFF${JSON.stringify({ SKILL_MARKET_ORIGIN: "http://market.internal:9000", OCTOP_PORTAL_ORIGIN: "" })}`,
      "utf8",
    );
    assert.deepEqual(readBundledDefaultEnv(bomPath), {
      SKILL_MARKET_ORIGIN: "http://market.internal:9000",
      OCTOP_PORTAL_ORIGIN: "",
    });

    // Broken JSON must throw rather than silently falling back to public origins.
    const badPath = join(dir, "bad.json");
    writeFileSync(badPath, "{not valid json", "utf8");
    assert.throws(() => readBundledDefaultEnv(badPath), /Invalid bundled default-env JSON/);

    // Scalar or array top-level JSON must throw.
    const scalarPath = join(dir, "scalar.json");
    writeFileSync(scalarPath, JSON.stringify("abc"), "utf8");
    assert.throws(() => readBundledDefaultEnv(scalarPath), /top-level value must be an object/);

    const arrayPath = join(dir, "array.json");
    writeFileSync(arrayPath, JSON.stringify(["a"]), "utf8");
    assert.throws(() => readBundledDefaultEnv(arrayPath), /top-level value must be an object/);

    // Non-string value or empty key must throw.
    const nonStrPath = join(dir, "nonstr.json");
    writeFileSync(nonStrPath, JSON.stringify({ A: 123 }), "utf8");
    assert.throws(() => readBundledDefaultEnv(nonStrPath), /must be a string/);

    const emptyKeyPath = join(dir, "emptykey.json");
    writeFileSync(emptyKeyPath, JSON.stringify({ "  ": "x" }), "utf8");
    assert.throws(() => readBundledDefaultEnv(emptyKeyPath), /empty environment variable key/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
