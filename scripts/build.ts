import AdmZip from "adm-zip";
import { $ } from "bun";

const zip = new AdmZip();
zip.addLocalFolder("src/mods/sources");
zip.writeZip("src/mods/mods.zip");

await $`bun build --compile src/index.ts --outfile dist/atlas`;