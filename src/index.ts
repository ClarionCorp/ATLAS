import { existsSync } from "node:fs";
import { getDataDir, getUE4SSDir } from "./core/data";
import { StartSetup } from "./setup";
import { mkdir } from "node:fs/promises";
import { appLogger } from "./core/logger";
import { updateMods } from "./core/updater";
import { runGame } from "./core/game";
import { startConsole } from "./core/console";

const logger = appLogger('App');
const gameLogger = appLogger('Game');
const serverLogger = appLogger('Server');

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

  const stopConsole = await startConsole();
  const exitCode = await runGame(["-atlasHost", "-customLobby", "-nullrhi", "-nosound"], (line) => {
    if (line.includes("[ATLASHostMod]")) serverLogger.info(line)
    else gameLogger.verbose(line);
  });
  stopConsole();
  console.log('');
  logger.info(`Game exited with code ${exitCode}`);
}

main();