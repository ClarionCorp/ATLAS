// For sending commands to the server (like minecraft lol)

import { appendFile, mkdir, rm } from "node:fs/promises";
import { homedir, userInfo } from "node:os";
import { dirname, join } from "node:path";
import readline from "node:readline";
import { getDataDir } from "./data";

// The mod reads from the game's %TEMP%, which is inside the Wine prefix on Linux
function getCommandsFile(): string {
  const temp = process.platform === 'win32'
    ? process.env.TEMP ?? join(homedir(), "AppData", "Local", "Temp")
    : join(getDataDir(), "wine", "drive_c", "users", userInfo().username, "AppData", "Local", "Temp");
  return join(temp, "ATLAS", "commands.jsonl");
}

export async function startConsole(): Promise<() => void> {
  const file = getCommandsFile();
  await mkdir(dirname(file), { recursive: true });
  await rm(file, { force: true }); // don't run leftovers from last session

  const rl = readline.createInterface({
    input: process.stdin,
    output: process.stdout,
    prompt: "> ",
  });

  // Print logs above the prompt, keeping whatever is being typed
  const originalLog = console.log;
  console.log = (...args: unknown[]) => {
    readline.cursorTo(process.stdout, 0);
    readline.clearLine(process.stdout, 0);
    originalLog(...args);
    rl.prompt(true);
  };

  // readline swallows CTRL+C, so pass it on to runGame's handler
  const stopGame = () => process.emit("SIGINT", "SIGINT");
  rl.on("SIGINT", stopGame);

  let nextId = 1;
  rl.on("line", async (line) => {
    const [command, ...args] = line.trim().split(/\s+/);

    if (command === "exit") {
      stopGame();
      return;
    }
    if (command) {
      try {
        await appendFile(file, JSON.stringify({ id: String(nextId++), command, args }) + "\n");
      } catch (e) {
        console.log(`Couldn't send command, try again: ${e}`);
      }
    }
    rl.prompt();
  });
  
  rl.prompt();
  return () => {
    console.log = originalLog;
    rl.close();
  };
}