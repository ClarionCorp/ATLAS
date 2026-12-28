import { getDataDir } from "./core/data";
import { StartSetup } from "./setup";
import { mkdir } from "node:fs/promises";

async function main() {
  const dataDir = getDataDir();
  await mkdir(dataDir, { recursive: true });

  await StartSetup(dataDir);
}

main();