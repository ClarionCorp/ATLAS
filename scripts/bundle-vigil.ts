// Bundles VIGIL (the bots' brain) into one minified file, which src/core/bots.ts embeds and runs.
// VIGIL is private, so its bundle is gitignored. Without VIGIL next to this repo, --bots is unavailable in the build.

import { existsSync } from "node:fs";
import { join } from "node:path";

const entry = join(import.meta.dir, "../../VIGIL/src/index.ts");
const outfile = join(import.meta.dir, "../src/bots/vigil.bundle");

if (existsSync(entry)) {
  const { outputs } = await Bun.build({ entrypoints: [entry], target: "bun", minify: true });
  await Bun.write(outfile, outputs[0]!);
  console.log("Bundled VIGIL");
} else {
  await Bun.write(outfile, ""); // the import in bots.ts needs a file
  console.warn(`VIGIL not found at ${entry}, building without bots`);
}
