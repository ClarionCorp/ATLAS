import { confirm, input } from "@inquirer/prompts";
import { defaultLinuxPath, defaultWindowsPath } from "./core/constants";
import { appLogger } from "./core/logger";
import fs from "node:fs";

const logger = appLogger('Setup');

export async function StartSetup() {
  console.clear();
  const isWindows = process.platform === "win32";
  let gameDir;

  // Check default install locations for game
  if (isWindows) {
    logger.debug(`Checking ${defaultWindowsPath} for game executable...`);
    if (fs.existsSync(defaultWindowsPath)) gameDir = defaultWindowsPath;
  } else {
    logger.debug(`Checking ${defaultLinuxPath} for game executable...`);
    if (fs.existsSync(defaultLinuxPath)) gameDir = defaultLinuxPath;
  }

  // Game not found in default directory. Ask user for location.
  if (gameDir === undefined) {
    logger.warn("Game couldn't be found in the default location. Please provide the path containing your OmegaStrikers.exe.");
    logger.info(`It should be formatted like: ${isWindows ? defaultWindowsPath : defaultLinuxPath} (no .exe included)`);
    const userPath = await input({
      message: 'Path: ',
      required: true,
    });

    if (!fs.existsSync(userPath)) {
      logger.error(`Game couldn't be found at that location. Please verify and run the app again.`);
      process.exit(0);
    }
    
    gameDir = userPath;
  }

  // Game verified to be at the location of 'gameDir'.
  // Now we'll outline what's going to happen and ask for continue perms

  console.clear();
  logger.info(`The app will now COPY the game's files to its own folder, then install UE4SS and the required mods to it.`);
  logger.info(`Please make sure you have at least 10 GB of disk space available.`);
  const shouldStart = await confirm({
    message: 'Continue? ',
    default: true,
  });
  if (!shouldStart) process.exit(0);

  await runSetup(gameDir, isWindows);
}


async function runSetup(gameDir: string, isWindows: boolean) {

}