import { confirm, input } from "@inquirer/prompts";
import { defaultLinuxPath, defaultWindowsPath, UE4SS_URL } from "./core/constants";
import { appLogger } from "./core/logger";
import os from "node:os";
import fs from "node:fs";
import path, { join } from "node:path";
import { cp } from "node:fs/promises";
import AdmZip from "adm-zip";
import { getUE4SSDir } from "./core/data";

const logger = appLogger('Setup');

const hasGame = (dir: string) => fs.existsSync(path.join(dir, "OmegaStrikers.exe"));

export async function StartSetup(dataDir: string) {
  console.clear();
  const isWindows = process.platform === "win32";
  let gameDir;

  const defaultPath = isWindows
    ? defaultWindowsPath
    : defaultLinuxPath.replace(/^~/, os.homedir());

  // Check default install locations for game
  logger.debug(`Checking ${defaultPath} for game executable...`);
  if (hasGame(defaultPath)) gameDir = defaultPath;

  // Game not found in default directory. Ask user for location.
  if (gameDir === undefined) {
    logger.warn("Game couldn't be found in the default location. Please provide the path containing your OmegaStrikers.exe.");
    logger.info(`It should be formatted like: ${defaultPath} (no .exe included)`);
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
  logger.info(`Please make sure you have at least 10 GB of disk space available @ ${dataDir}`);
  const shouldStart = await confirm({
    message: 'Continue? ',
    default: true,
  });
  if (!shouldStart) process.exit(0);

  await runSetup(gameDir, isWindows, dataDir);
}


async function runSetup(gameDir: string, isWindows: boolean, dataDir: string) {
  await copyGameFiles(gameDir, dataDir);
  await installUE4SS();

  console.log('');
  logger.info(`The App should now be setup. Every launch will check for updates to the mod files and install them then.`);
  process.exit(0);
}

async function copyGameFiles(gameDir: string, dataDir: string) {
  const joined = join(dataDir, 'Game');
  logger.info(`Copying files from ${gameDir} to ${joined}... (This may take a few minutes)`);
  await cp(gameDir, joined, { recursive: true });
  logger.success(`Copied files to data directory!`);
}

async function installUE4SS() {
  logger.info(`Downloading UE4SS...`);
  const res = await fetch(UE4SS_URL);
  if (!res.ok) { throw new Error(`Download failed: ${res.status} ${res.statusText}`) };

  logger.info(`Extracting UE4SS to data directory...`);
  const zip = new AdmZip(Buffer.from(await res.arrayBuffer()));
  const destDir = getUE4SSDir();
  zip.extractAllTo(destDir, true); // true overwrites existing files (shouldn't really be any but whatever)
  logger.success(`Extracted UE4SS!`);
}