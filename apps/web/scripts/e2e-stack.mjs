#!/usr/bin/env node
/**
 * Start/stop the Docker E2E stack (production Next.js in `web`, API + infra).
 * Avoids `next dev` on-demand compilation during Playwright runs.
 *
 * When Docker Desktop's Windows CLI (docker.exe) is used from WSL, compose
 * paths are converted to Windows paths (C:\...) so the engine can find them.
 */
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "../../..");

const baseURL = process.env.PLAYWRIGHT_BASE_URL ?? "http://localhost:3001";
const apiURL = process.env.PLAYWRIGHT_API_URL ?? "http://localhost:18432";

const INFRA = ["postgres", "redis", "mailhog", "minio"];
const APPS = ["api", "web"];

function resolveDockerBin() {
  if (process.env.DOCKER_BIN) return process.env.DOCKER_BIN;

  const absolute = [
    "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe",
    "/mnt/c/Program Files/Docker/Docker/resources/bin/docker",
    "C:\\Program Files\\Docker\\Docker\\resources\\bin\\docker.exe",
  ];
  for (const c of absolute) {
    try {
      fs.accessSync(c, fs.constants.F_OK);
      return c;
    } catch {
      /* try next */
    }
  }

  for (const name of ["docker", "docker.exe"]) {
    const probe = spawnSync(
      process.platform === "win32" ? "where.exe" : "sh",
      process.platform === "win32" ? [name] : ["-c", `command -v ${name}`],
      { encoding: "utf8" },
    );
    if (probe.status === 0 && probe.stdout.trim()) {
      return probe.stdout.trim().split(/\r?\n/)[0];
    }
  }
  return "docker";
}

/** Convert /mnt/c/foo → C:\foo when talking to Windows docker.exe */
function forDockerCli(p, dockerBin) {
  const isWinCli =
    /\.exe$/i.test(dockerBin) ||
    /Program Files/i.test(dockerBin) ||
    process.platform === "win32";
  if (!isWinCli) return p;

  const mnt = p.match(/^\/mnt\/([a-zA-Z])\/(.*)$/);
  if (mnt) {
    return `${mnt[1].toUpperCase()}:\\${mnt[2].replace(/\//g, "\\")}`;
  }
  return p;
}

const dockerBin = resolveDockerBin();
const composeFile = path.join(repoRoot, "infra/docker/compose.yml");
const composeFileForDocker = forDockerCli(composeFile, dockerBin);
const composeDir = path.join(repoRoot, "infra/docker");
const composeEnv = path.join(composeDir, ".env");
const rootEnv = path.join(repoRoot, ".env");
const rootEnvExample = path.join(repoRoot, ".env.example");

console.log(`[e2e-stack] docker binary: ${dockerBin}`);
console.log(`[e2e-stack] compose file:  ${composeFileForDocker}`);

/** One .env for API + web — keep infra/docker/.env in sync with repo root. */
function ensureComposeEnv() {
  if (fs.existsSync(composeEnv)) {
    console.log(`[e2e-stack] using ${composeEnv}`);
    return;
  }
  const src = fs.existsSync(rootEnv)
    ? rootEnv
    : fs.existsSync(rootEnvExample)
      ? rootEnvExample
      : null;
  if (!src) {
    console.error("[e2e-stack] missing .env and .env.example at repo root");
    process.exit(1);
  }
  fs.copyFileSync(src, composeEnv);
  console.log(`[e2e-stack] copied ${path.basename(src)} → infra/docker/.env`);
}

function ts() {
  return new Date().toISOString();
}

function runDocker(args, opts = {}) {
  const printable = `${dockerBin} compose -f ${composeFileForDocker} ${args.join(" ")}`;
  console.log(`[e2e-stack] ${ts()} $ ${printable}`);

  const result = spawnSync(dockerBin, ["compose", "-f", composeFileForDocker, ...args], {
    cwd: repoRoot,
    stdio: opts.stdio ?? "inherit",
    env: process.env,
    windowsHide: true,
  });

  if (result.error) {
    console.error(`[e2e-stack] failed to spawn docker: ${result.error.message}`);
    console.error("Start Docker Desktop, or set DOCKER_BIN to docker.exe");
    process.exit(1);
  }
  return result.status ?? 1;
}

function runDockerOrExit(args) {
  const status = runDocker(args);
  if (status !== 0) process.exit(status);
}

async function sleep(ms) {
  await new Promise((r) => setTimeout(r, ms));
}

async function waitFor(url, label, attempts = 60, intervalMs = 5000) {
  for (let i = 1; i <= attempts; i++) {
    try {
      const res = await fetch(url, { redirect: "follow" });
      if (res.ok || res.status < 500) {
        console.log(`✓ ${label} ready (${url})`);
        return;
      }
    } catch {
      // retry
    }
    console.log(`… waiting for ${label} (${i}/${attempts})`);
    await sleep(intervalMs);
  }
  throw new Error(`${label} did not become ready: ${url}`);
}

async function waitPostgres(attempts = 30) {
  for (let i = 1; i <= attempts; i++) {
    const status = runDocker(
      ["exec", "-T", "postgres", "pg_isready", "-U", "haus", "-d", "haus"],
      { stdio: "pipe" },
    );
    if (status === 0) {
      console.log("✓ postgres accepts connections");
      return;
    }
    console.log(`… waiting for postgres pg_isready (${i}/${attempts})`);
    await sleep(2000);
  }
  throw new Error("postgres did not become ready");
}

async function runMigrateWithRetries(attempts = 8) {
  for (let i = 1; i <= attempts; i++) {
    console.log(`[e2e-stack] migrate attempt ${i}/${attempts}`);
    const status = runDocker(["run", "--rm", "migrate"]);
    if (status === 0) {
      console.log("✓ migrate ok");
      return;
    }
    console.log(`migrate exit ${status} — retrying in 3s`);
    await sleep(3000);
  }
  throw new Error("migrate failed after retries");
}

async function up() {
  const rebuild = process.argv.includes("--build") || process.env.E2E_REBUILD === "1";
  console.log(`Starting E2E stack (${rebuild ? "rebuild" : "cached images"})…`);
  console.log(`  Web (production): ${baseURL}`);
  console.log(`  API:              ${apiURL}`);

  ensureComposeEnv();

  if (rebuild) {
    console.log("[e2e-stack] building images…");
    runDockerOrExit(["build", "migrate", "api", "web"]);
  }

  console.log("[e2e-stack] starting infra…");
  runDockerOrExit(["up", "-d", ...INFRA]);
  await waitPostgres();

  await runMigrateWithRetries();

  console.log("[e2e-stack] starting api + web…");
  runDockerOrExit(["up", "-d", ...APPS]);

  await waitFor(`${apiURL}/health`, "API");
  await waitFor(`${baseURL}/login`, "Web");

  console.log("Seeding demo org…");
  runDockerOrExit(["run", "--rm", "api", "/app/seed"]);
  console.log("E2E stack is ready. Run: npm run test:e2e");
}

function down() {
  console.log("Stopping E2E stack…");
  runDockerOrExit(["down"]);
}

const cmd = process.argv[2] ?? "up";
if (cmd === "up") {
  await up();
} else if (cmd === "down") {
  down();
} else {
  console.error(`Usage: node scripts/e2e-stack.mjs [up|down] [--build]`);
  process.exit(1);
}
