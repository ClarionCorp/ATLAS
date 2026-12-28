import AdmZip from "adm-zip";
import { existsSync } from "node:fs";
import { version } from "../src/core/constants";
import "./bundle-vigil"; // writes src/bots/vigil.bundle

const iconPath = "icon.ico";

const zip = new AdmZip();
zip.addLocalFolder("src/mods/sources");
zip.writeZip("src/mods/mods.zip");

async function build(compile: Bun.CompileBuildOptions) {
  await Bun.build({ entrypoints: ["src/index.ts"], compile });
  console.log(`Built ${compile.outfile}`);
}

const hasIcon = existsSync(iconPath);
if (!hasIcon) console.warn(`No icon found at ${iconPath}, building without one`);

await build({
  target: "bun-windows-x64",
  outfile: "dist/atlas.exe",
  // Bun may not be able to set these when building on another OS
  windows: process.platform === "win32" ? {
    title: "ATLAS",
    description: "ATLAS Server",
    publisher: "ClarionCorp",
    version: `${version}.0`, // Windows wants 4 parts, e.g. 2.0.0.0
    copyright: `© ${new Date().getFullYear()} ClarionCorp`,
    ...(hasIcon && { icon: iconPath }), // Bun rejects an undefined icon
  } : undefined,
});

await build({
  target: "bun-linux-x64",
  outfile: "dist/atlas",
});
