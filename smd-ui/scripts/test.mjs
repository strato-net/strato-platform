import { build } from "esbuild";
import { mkdir, mkdtemp, readFile, readdir, rm } from "node:fs/promises";
import { spawnSync } from "node:child_process";
import path from "node:path";

// Vite's `?raw` imports, as plain text
const raw = {
  name: "raw",
  setup(b) {
    b.onResolve({ filter: /\?raw$/ }, (args) => ({
      path: path.resolve(args.resolveDir, args.path.slice(0, -"?raw".length)),
      namespace: "raw",
    }));
    b.onLoad({ filter: /.*/, namespace: "raw" }, async (args) => ({
      contents: await readFile(args.path, "utf8"),
      loader: "text",
    }));
  },
};

// Every src/**/*.test.ts file, bundled one module per test file
const entryPoints = (await readdir("src", { recursive: true }))
  .filter((file) => file.endsWith(".test.ts"))
  .map((file) => path.join("src", file))
  .sort();

await mkdir("node_modules/.cache", { recursive: true });
const directory = await mkdtemp("node_modules/.cache/smd-tests-");
try {
  await build({
    entryPoints,
    outdir: path.resolve(directory),
    outbase: "src",
    outExtension: { ".js": ".mjs" },
    bundle: true,
    platform: "node",
    format: "esm",
    packages: "external",
    tsconfig: "tsconfig.app.json",
    plugins: [raw],
  });
  const outfiles = entryPoints.map((entry) =>
    path.resolve(directory, path.relative("src", entry).replace(/\.ts$/, ".mjs"))
  );
  const result = spawnSync(process.execPath, ["--test", ...outfiles], { stdio: "inherit" });
  process.exitCode = result.status ?? 1;
} finally {
  await rm(directory, { recursive: true, force: true });
}
