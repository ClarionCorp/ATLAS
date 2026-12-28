import { existsSync } from "node:fs";
import { getDataDir, getUE4SSDir } from "./core/data";
import { StartSetup } from "./setup";
import { mkdir } from "node:fs/promises";
import { appLogger } from "./core/logger";
import { updateMods } from "./core/updater";

const logger = appLogger('App');

async function main() {
  const dataDir = getDataDir();
  await mkdir(dataDir, { recursive: true });
  const gameDir = getUE4SSDir();
  if (!existsSync(gameDir)) {
    logger.info(`Running setup...`);
    await StartSetup(dataDir);
  }

  logger.info("Checking for mod updates...");
  await updateMods();

  
}

main();