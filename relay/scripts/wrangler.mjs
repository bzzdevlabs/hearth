#!/usr/bin/env node
// Runs the local wrangler, adding test/node-compat.cjs when this Node is older than wrangler
// expects (Node 23.0–23.7 has no zstd in zlib). Usage: node scripts/wrangler.mjs <wrangler args>
import { spawn } from "node:child_process";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const [maj, min] = process.versions.node.split(".").map(Number);
const old = maj < 22 || (maj === 22 && min < 19) || (maj === 23 && min < 8);
const env = { ...process.env };
if (old) env.NODE_OPTIONS = `${env.NODE_OPTIONS ?? ""} --require ${join(root, "test", "node-compat.cjs")}`.trim();
const child = spawn(process.execPath, [join(root, "node_modules", "wrangler", "bin", "wrangler.js"), ...process.argv.slice(2)], {
  cwd: root,
  env,
  stdio: "inherit",
});
for (const sig of ["SIGINT", "SIGTERM"]) process.on(sig, () => child.kill(sig));
child.on("exit", (code, signal) => process.exit(code ?? (signal ? 1 : 0)));
