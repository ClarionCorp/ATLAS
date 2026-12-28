import { existsSync } from "node:fs";
import { getDataDir, getUE4SSDir } from "./core/data";
import { StartSetup } from "./setup";
import { mkdir } from "node:fs/promises";
import { appLogger } from "./core/logger";
import { updateMods } from "./core/updater";
import { runGame } from "./core/game";
import { startConsole } from "./core/console";
import { Command } from "commander";
import { version } from "./core/constants";
import { buildServerArgs, getServerArgsHelp } from "./core/args";
import { hasVigil, startVigil } from "./core/bots";

const logger = appLogger('App');
const gameLogger = appLogger('Game');
const serverLogger = appLogger('Server');

const program = new Command()
  .name("atlas")
  .description("Hosts an ATLAS server")
  .version(version, "--version")
  .helpOption("-h, --help")
  .argument("[serverArgs...]", "see the list below")
  .allowUnknownOption() // buildServerArgs checks the server args
  .addHelpText("after", getServerArgsHelp())
  .parse();

async function main() {
  const { args, bots, errors, warnings } = buildServerArgs(program.args);
  if (bots > 0 && !(await hasVigil())) errors.push("--bots isn't available, this build doesn't include VIGIL");
  if (errors.length > 0) {
    for (const error of errors) logger.error(error);
    logger.info("Run with --help to see all arguments.");
    process.exit(1);
  }
  for (const warning of warnings) logger.warn(warning);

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
  const stopVigil = bots > 0 ? await startVigil() : undefined;
  const exitCode = await runGame(["-atlasHost", "-nullrhi", "-nosound", ...args], (line) => {
    if (line.includes("error")) serverLogger.error(line)
    else if (line.includes("[ATLASHostMod]")) serverLogger.info(line)
    else if (line.includes("[ATLASHostInjector]")) serverLogger.warn(line)
    else gameLogger.verbose(line);
  });
  stopVigil?.();
  stopConsole();
  console.log('');
  logger.info(`Game exited with code ${exitCode}`);
}

main();