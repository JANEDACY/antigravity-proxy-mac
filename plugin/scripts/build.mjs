import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as esbuild from "esbuild";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, "..");

const bundled = await esbuild.build({
  entryPoints: [path.join(root, "src/ui/app.ts")],
  bundle: true,
  write: false,
  format: "iife",
  platform: "browser",
  target: ["es2022"],
  minify: true,
});

const js = bundled.outputFiles[0].text;
const template = await fs.readFile(path.join(root, "src/ui/template.html"), "utf8");
const html = template.replace("/*__APP_BUNDLE__*/", () => js);

await fs.mkdir(path.join(root, "dist"), { recursive: true });
const outPath = path.join(root, "dist/dashboard.html");
await fs.writeFile(outPath, html, "utf8");

const sizeKb = (Buffer.byteLength(html, "utf8") / 1024).toFixed(1);
console.log(`Built ${outPath} (${sizeKb} KB)`);
