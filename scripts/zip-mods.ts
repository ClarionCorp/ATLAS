import AdmZip from "adm-zip";

const zip = new AdmZip();
zip.addLocalFolder("src/mods/sources");
zip.writeZip("src/mods/mods.zip");