// Hooks for working with the game's executable directly

import { join } from "node:path";
import { getDataDir, getUE4SSDir } from "./data";
import { rm } from "node:fs/promises";

const GAME_EXE = "OmegaStrikers-Win64-Shipping.exe";

function spawnGame(args: string[]) {
  const exe = join(getUE4SSDir(), GAME_EXE);
  const isWindows = process.platform === 'win32';

  return Bun.spawn(isWindows ? [exe, ...args] : ["wine", exe, ...args], {
    cwd: join(getDataDir(), "Game"), // steam_appid.txt is here
    env: isWindows ? process.env : {
      ...process.env,
      WINEPREFIX: join(getDataDir(), "wine"),
      WINEDLLOVERRIDES: "dwmapi=n,b", // use UE4SS's dwmapi.dll, not wine's
    },
    stdin: "ignore",
    stdout: "ignore",
    stderr: "ignore",
  });
}

async function followLog(file: string, exited: Promise<unknown>, onLine: (line: string) => void) {
  const decoder = new TextDecoder();
  let offset = 0;
  let partial = "";
  let running = true;
  exited.finally(() => { running = false });

  while (true) {
    const lastRead = !running; // read once more after exiting
    const log = Bun.file(file);

    if (await log.exists()) {
      const bytes = await log.slice(offset).bytes(); // only read new lines
      offset += bytes.length;
      const lines = (partial + decoder.decode(bytes, { stream: true })).split(/\r?\n/);
      partial = lines.pop() ?? ""; // may be half a line
      for (const line of lines) if (line) onLine(line);
    }

    if (lastRead) break;
    await Bun.sleep(250);
  }
  if (partial) onLine(partial);
}

export async function runGame(args: string[], onLine: (line: string) => void): Promise<number> {
  const logFile = join(getUE4SSDir(), "UE4SS.log");
  await rm(logFile, { force: true }); // don't replay last session

  const game = spawnGame(args);
  process.once("SIGINT", () => game.kill()); // CTRL+C force closes game too

  await followLog(logFile, game.exited, onLine);
  return game.exited;
}