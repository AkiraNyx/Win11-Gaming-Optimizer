import { createHash, randomUUID } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const project = fs.realpathSync(fileURLToPath(new URL("../../", import.meta.url)));
const sourceDirectory = path.join(project, "build-electron");
const dist = path.join(project, "dist");
const name = "Win11Optimizer.exe";
const source = path.join(sourceDirectory, name);

function verifyDirectory(directory) {
  const stats = fs.lstatSync(directory);
  if (!stats.isDirectory() || stats.isSymbolicLink() || path.relative(project, fs.realpathSync(directory)) !== path.basename(directory)) {
    throw new Error(`Unexpected build directory: ${directory}`);
  }
}

function fingerprint(file) {
  const stats = fs.lstatSync(file);
  if (!stats.isFile() || stats.isSymbolicLink()) throw new Error(`Expected a regular executable: ${file}`);
  const contents = fs.readFileSync(file);
  if (contents.length < 64 || contents.readUInt16LE(0) !== 0x5a4d) throw new Error(`Invalid Windows executable: ${file}`);
  const peOffset = contents.readUInt32LE(0x3c);
  if (peOffset < 64 || peOffset > contents.length - 4 || contents.readUInt32LE(peOffset) !== 0x4550) {
    throw new Error(`Missing Windows executable header: ${file}`);
  }
  return { size: contents.length, sha256: createHash("sha256").update(contents).digest("hex") };
}

if (process.argv[2] === "--prepare") {
  fs.mkdirSync(sourceDirectory, { recursive: true });
  verifyDirectory(sourceDirectory);
  // A failed build must never publish a package left over from an earlier run.
  fs.rmSync(source, { force: true });
} else {
  verifyDirectory(sourceDirectory);
  const expected = fingerprint(source);
  fs.mkdirSync(dist, { recursive: true });
  verifyDirectory(dist);
  const target = path.join(dist, name);
  const temp = path.join(dist, `.Win11Optimizer-${randomUUID()}.tmp`);
  try {
    fs.copyFileSync(source, temp, fs.constants.COPYFILE_EXCL);
    const staged = fingerprint(temp);
    if (staged.size !== expected.size || staged.sha256 !== expected.sha256) throw new Error("Packaged executable verification failed");
    fs.renameSync(temp, target);
  } finally {
    fs.rmSync(temp, { force: true });
  }

  for (const entry of fs.readdirSync(dist, { withFileTypes: true })) {
    if (entry.isFile() && /^Win11Optimizer-.+\.exe$/i.test(entry.name)) fs.unlinkSync(path.join(dist, entry.name));
  }
  fs.unlinkSync(source);
  console.log(`  Output: dist\\${name}\n  Size: ${expected.size} bytes\n  SHA-256: ${expected.sha256}`);
}
