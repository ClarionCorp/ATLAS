import { confirm, input } from "@inquirer/prompts";
import { defaultLinuxPath, defaultWindowsPath } from "./core/constants";
import { appLogger } from "./core/logger";

const logger = appLogger('Setup');

export async function StartSetup() {
  console.clear();
  const isWindows = process.platform === "win32";
  let gameExe;

  // Check default install locations for game
  if (isWindows) {
    logger.debug(`Checking ${defaultWindowsPath} for game executable...`);
    if (await Bun.file(defaultWindowsPath).exists()) gameExe = defaultWindowsPath;
  } else {
    logger.debug(`Checking ${defaultLinuxPath} for game executable...`);
    if (await Bun.file(defaultLinuxPath).exists()) gameExe = defaultLinuxPath;
  }

  // Game not found in default directory. Ask user for location.
  if (gameExe === undefined) {
    logger.warn("Game couldn't be found in the default location. Please provide the path of your OmegaStrikers.exe.");
    logger.info(`It should be formatted like: ${isWindows ? defaultWindowsPath : defaultLinuxPath}`);
    const userPath = await input({
      message: 'Path: ',
      required: true,
    });

    if (!await Bun.file(userPath).exists()) {
      logger.error(`Game couldn't be found at that location. Please verify and run the app again.`);
      process.exit(0);
    }
    
    gameExe = userPath;
  }

  // Game verified to be at the location of 'gameExe'.
  // Now we'll outline what's going to happen and ask for continue perms

  console.clear();
  logger.info(`The app will now COPY the game's files to its own folder, then install UE4SS and the required mods to it.`);
  logger.info(`Please make sure you have at least 10 GB of disk space available.`);
  const shouldStart = await confirm({
    message: 'Continue? ',
    default: true,
  });
  if (!shouldStart) process.exit(0);

  await runSetup(gameExe, isWindows);
}


async function runSetup(gameDir: string, isWindows: boolean) {

}