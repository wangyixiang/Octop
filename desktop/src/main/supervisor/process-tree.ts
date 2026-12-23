import { spawn, type ChildProcess, type SpawnOptions } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

/**
 * Spawn the Python sidecar as its own process group (POSIX) and tear it down
 * task-safely: graceful stop first, then the whole tree on timeout (§3.1/§3.4).
 */

export interface SidecarLaunch {
  executable: string;
  args: string[];
  env: NodeJS.ProcessEnv;
  cwd: string;
}

/**
 * Read optional build-time default environment variables (e.g. private market
 * origins) from a bundled JSON object.
 *
 * Missing files are normal for public builds and return `{}`. Present files
 * that cannot be parsed or contain non-object / non-string entries throw so
 * broken private-market builds never silently fall back to public origins.
 */
export function readBundledDefaultEnv(filePath: string): Record<string, string> {
  if (!existsSync(filePath)) return {};
  const raw = readFileSync(filePath, "utf8").replace(/^\uFEFF/, "");
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch (err) {
    const detail = err instanceof Error ? err.message : String(err);
    throw new Error(`Invalid bundled default-env JSON at ${filePath}: ${detail}`);
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`Invalid bundled default-env JSON at ${filePath}: top-level value must be an object`);
  }
  const out: Record<string, string> = {};
  for (const [rawKey, rawVal] of Object.entries(parsed as Record<string, unknown>)) {
    const key = rawKey.trim();
    if (!key) {
      throw new Error(`Invalid bundled default-env JSON at ${filePath}: empty environment variable key`);
    }
    if (typeof rawVal !== "string") {
      throw new Error(
        `Invalid bundled default-env JSON at ${filePath}: value for "${key}" must be a string`,
      );
    }
    out[key] = rawVal;
  }
  return out;
}

function mergeNoProxy(existing: string | undefined, extra: string): string {
  const seen = new Set<string>();
  const items: string[] = [];
  for (const source of [existing ?? "", extra]) {
    for (const part of source.split(",")) {
      const trimmed = part.trim();
      if (!trimmed) continue;
      const lower = trimmed.toLowerCase();
      if (seen.has(lower)) continue;
      seen.add(lower);
      items.push(trimmed);
    }
  }
  return items.join(",");
}

/** Build the child env, pinning loopback + assigned port and never writing config. */
export function buildSidecarEnv(
  base: NodeJS.ProcessEnv,
  options: {
    octopHome: string;
    portableDir: string;
    port: number;
    bindHost: string;
    bundledDefaults?: Readonly<Record<string, string>>;
    platform?: NodeJS.Platform;
  },
): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...base };
  const caseInsensitive = (options.platform ?? process.platform) === "win32";

  if (options.bundledDefaults) {
    const existingKeysByLower = new Map<string, string>();
    for (const [k, v] of Object.entries(env)) {
      if (v !== undefined) {
        existingKeysByLower.set(k.toLowerCase(), k);
      }
    }

    let extraNoProxy = "";
    for (const [key, value] of Object.entries(options.bundledDefaults)) {
      if (key.toLowerCase() === "no_proxy") {
        extraNoProxy = mergeNoProxy(extraNoProxy, value);
        continue;
      }
      const alreadySet = caseInsensitive
        ? existingKeysByLower.has(key.toLowerCase())
        : env[key] !== undefined;
      if (!alreadySet) {
        env[key] = value;
        existingKeysByLower.set(key.toLowerCase(), key);
      }
    }

    if (extraNoProxy) {
      let existingNoProxy = "";
      const noProxyKeys: string[] = [];
      for (const [k, v] of Object.entries(env)) {
        if (k.toLowerCase() === "no_proxy") {
          noProxyKeys.push(k);
          if (v) existingNoProxy = mergeNoProxy(existingNoProxy, v);
        }
      }
      const merged = mergeNoProxy(existingNoProxy, extraNoProxy);
      if (caseInsensitive) {
        for (const k of noProxyKeys) {
          delete env[k];
        }
        env.NO_PROXY = merged;
      } else {
        env.NO_PROXY = merged;
        env.no_proxy = merged;
      }
    }
  }
  env.OCTOP_HOME = options.octopHome;
  env.OCTOP_GREEN_PACKAGES = joinPortable(options.portableDir);
  env.OCTOP_BIND_HOST = options.bindHost;
  env.OCTOP_PORT = String(options.port);
  env.OCTOP_DESKTOP_SHELL = "1";
  env.OCTOP_SHELL_SHUTDOWN_STDIN = "1";
  env.PYTHONNOUSERSITE = "1";
  // Bytecode must not be written next to the sources. On macOS those sources
  // live inside the app bundle; on Windows they live in the install dir.
  env.PYTHONPYCACHEPREFIX = join(options.octopHome, "pyc");
  // Desktop builds have no account system: the wizard password gate is off, so
  // a fresh install never shows the setup password. The frontend reads
  // `wizard_password_required` from /api/setup/status and hides the field on its
  // own; nothing here is UI-specific.
  //
  // The access-token TTL stays at the server default: the Dashboard renews it
  // while in use (sliding renewal) and the shell holds a device credential for
  // cold starts, so a long-lived token is no longer needed to avoid a sign-in
  // wall.
  env.OCTOP_REQUIRE_SETUP_PASSWORD = "0";
  // The launch.py bootstrap handles runtime + .pth itself; an inherited
  // PYTHONPATH would shadow the bundled site-packages, so drop it.
  delete env.PYTHONPATH;
  return env;
}

function joinPortable(portableDir: string): string {
  return join(portableDir, "packages");
}

export function spawnSidecar(launch: SidecarLaunch): ChildProcess {
  const options: SpawnOptions = { cwd: launch.cwd, env: launch.env, stdio: ["pipe", "pipe", "pipe"] };
  if (process.platform !== "win32") {
    options.detached = true; // own process group → kill the whole tree with one signal
  }
  return spawn(launch.executable, launch.args, options);
}

/** Send SIGTERM to the whole process group (POSIX) or taskkill /T /F on SIGKILL (Windows). */
export function signalTree(child: ChildProcess, signal: "SIGTERM" | "SIGKILL"): void {
  if (process.platform === "win32") {
    // Graceful shutdown on Windows uses stdin EOF; taskkill without /F cannot
    // signal a consoleless Python process.
    if (signal !== "SIGKILL" || child.pid === undefined) return;
    spawn("taskkill", ["/pid", String(child.pid), "/T", "/F"], {
      stdio: "ignore",
    });
    return;
  }
  if (child.pid === undefined) return;
  try {
    process.kill(-child.pid, signal);
  } catch {
    // Group already gone — nothing left to signal.
  }
}

export function isRunning(child: ChildProcess): boolean {
  return child.exitCode === null && child.signalCode === null;
}
