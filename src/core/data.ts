// This is a small helper for managing the app's data directory

import { homedir } from "node:os";
import { join } from "node:path";
import { dataDirName } from "./constants";

export function getDataDir(): string {
  const home = homedir();

  switch (process.platform) {
    case "win32":
      return join(process.env.LOCALAPPDATA ?? join(home, "AppData", "Local"), dataDirName);
    case "darwin":
      return join(home, "Library", "Application Support", dataDirName);
    default:
      return join(process.env.XDG_DATA_HOME ?? join(home, ".local", "share"), dataDirName);
  }
}

export function getUE4SSDir(): string {
  const dataDir = getDataDir();
  return join(dataDir, 'Game', 'OmegaStrikers', 'Binaries', 'Win64');
}