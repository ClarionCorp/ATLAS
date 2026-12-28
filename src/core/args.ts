// Launch opts

import chalk from "chalk";

export type ServerArg = {
  name: string, // without the dashes
  type: 'flag' | 'number' | 'text',
  description: string,
  choices?: string[], // text only, e.g. mapIds
  autoStartOnly?: boolean, // does nothing in a custom lobby
}

export const serverArgs: ServerArg[] = [
  // Only used by this app, never sent to the game (see buildServerArgs)
  { name: "autoStart", type: "flag", description: "Start matches automatically instead of hosting a custom lobby" },
  {
    name: "map",
    type: "text",
    description: "Map to host (default: ahtencity)",
    // Keys of GameData.Maps in gamedata.lua
    choices: [
      "ahtencity", "atlaslab", "clarioncorp", "digitalworld", "drums", "musicstage",
      "nightmarket", "obscura", "onivillage", "summersplash", "rgm",
    ],
  },
  {
    name: "mode",
    type: "text",
    description: "Match format (default: normal)",
    // Keys of GameData.Formats in gamedata.lua
    choices: ["normal", "ranked", "quickplay", "practice", "rgm", "tournament", "test"],
  },
  { name: "minPlayers", type: "number", description: "Auto start once this many players joined, 0 = start manually (default: 6)", autoStartOnly: true },
  { name: "maxPlayers", type: "number", description: "Allow this amount of players to join the server (default: 6, max: 32)" },
  { name: "startDelay", type: "number", description: "Seconds to wait after reaching minPlayers (default: 5)", autoStartOnly: true },
  { name: "maxSets", type: "number", description: "Sets needed to win the match (default: 3)" },
  { name: "maxRounds", type: "number", description: "Goals needed to win a set (default: 3)" },
  { name: "autoEnd", type: "text", description: "Send everyone to the menu when the match ends, 1 = on, 0 = off (default: 1)", choices: ["0", "1"] },
  { name: "bots", type: "number", description: "Add bots to the server (Powered by VIGIL)"},
  { name: "endDelay", type: "number", description: "Seconds to wait after the match ends before autoEnd (default: 0)" },
  { name: "emptyRestart", type: "number", description: "Restart a started match left empty for this many seconds, 0 = never (default: 5)" },
  { name: "maxFps", type: "number", description: "Server frame cap, 0 = uncapped, which may crash (default: 768)" },
  { name: "port", type: "number", description: "Port to listen on (default: 7777) [if changed, players will need to specify in join command]" }, // Unreal's own arg
]

// Checks the user's args and turns them into the ones the game expects.
// Hosts a custom lobby unless --autoStart is passed.
export function buildServerArgs(input: string[]): { args: string[], bots: number, errors: string[], warnings: string[] } {
  const args: string[] = [];
  const errors: string[] = [];
  const used: ServerArg[] = [];
  let bots = 0;

  for (const raw of input) {
    const [, name, value] = raw.match(/^--([^=]+)(?:=(.*))?$/) ?? [];
    const arg = serverArgs.find((a) => a.name.toLowerCase() === name?.toLowerCase());

    if (!arg) {
      errors.push(`Unknown argument: ${raw}`);
      continue;
    }
    used.push(arg);

    if (arg.type === "flag") {
      if (value !== undefined) errors.push(`--${arg.name} doesn't take a value`);
      continue;
    }
    if (!value) {
      errors.push(`--${arg.name} needs a value, e.g. --${arg.name}=${arg.choices?.[0] ?? 1}`);
      continue;
    }
    if (arg.type === "number" && !/^\d+$/.test(value)) {
      errors.push(`--${arg.name} must be a whole number, got "${value}"`);
      continue;
    }
    if (arg.choices && !arg.choices.includes(value.toLowerCase())) {
      errors.push(`--${arg.name} must be one of: ${arg.choices.join(", ")}`);
      continue;
    }
    if (arg.name === "bots") bots = Number(value);
    args.push(`-${arg.name}=${value}`); // the mod looks for these same names
  }

  const autoStart = used.some((arg) => arg.name === "autoStart");
  if (!autoStart) args.unshift("-customLobby");

  const warnings = autoStart ? [] : used
    .filter((arg) => arg.autoStartOnly)
    .map((arg) => `--${arg.name} does nothing without --autoStart`);

  return { args, bots, errors, warnings };
}

export function getServerArgsHelp(): string {
  const width = 26; // same as padWidth in index.ts
  const indent = " ".repeat(width + 4);

  const rows = serverArgs.map((arg) => {
    const usage = arg.type === "flag" ? `--${arg.name}` : `--${arg.name}=<${arg.type}>`;
    const choices = arg.choices
      ? `\n${indent}${chalk.gray(" Choices: ")}${arg.choices.map((c) => chalk.green(c)).join(chalk.gray(", "))}`
      : "";
    return `  ${chalk.yellow(usage.padEnd(width))}  ${chalk.gray(arg.description)}${choices}`;
  });

  return ["", chalk.bold.cyan("Server arguments:"), ...rows].join("\n");
}