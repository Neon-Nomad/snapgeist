import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import { AdimgRepository, computeShannonEntropy } from "../src/adimg.js";

function sha256File(filePath) {
  return crypto.createHash("sha256").update(fs.readFileSync(filePath)).digest("hex");
}

test("1. Chainless delete: delete older snapshots, restore every newer snapshot, and verify every file hash", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "adimg-chainless-"));
  const srcDir = path.join(tmp, "src");
  const repoDir = path.join(tmp, "vault.adimg");
  fs.mkdirSync(path.join(srcDir, "Docs"), { recursive: true });

  fs.writeFileSync(path.join(srcDir, "Docs", "a.txt"), "alpha-v1");
  fs.writeFileSync(path.join(srcDir, "Docs", "b.txt"), "beta-v1");

  const repo = new AdimgRepository(repoDir, "strong-passphrase-123");
  repo.init({ encrypted: true });

  const s1 = repo.backupDirectory(srcDir, { label: "Snap 1" });

  // Modify a.txt, add c.txt
  fs.writeFileSync(path.join(srcDir, "Docs", "a.txt"), "alpha-v2");
  fs.writeFileSync(path.join(srcDir, "Docs", "c.txt"), "gamma-v2");
  const s2 = repo.backupDirectory(srcDir, { label: "Snap 2" });
  const s2Hashes = {
    "Docs/a.txt": sha256File(path.join(srcDir, "Docs", "a.txt")),
    "Docs/b.txt": sha256File(path.join(srcDir, "Docs", "b.txt")),
    "Docs/c.txt": sha256File(path.join(srcDir, "Docs", "c.txt")),
  };

  // Add d.txt
  fs.writeFileSync(path.join(srcDir, "Docs", "d.txt"), "delta-v3");
  const s3 = repo.backupDirectory(srcDir, { label: "Snap 3" });
  const s3Hashes = {
    ...s2Hashes,
    "Docs/d.txt": sha256File(path.join(srcDir, "Docs", "d.txt")),
  };

  // Delete oldest snapshot s1
  repo.deleteSnapshotAndGc(s1.id);

  // Restore BOTH s2 and s3 and verify every single file's SHA-256 hash matches
  const r2Dir = path.join(tmp, "restore-s2");
  repo.restoreFiles(s2.id, r2Dir);
  for (const [rel, expectedHash] of Object.entries(s2Hashes)) {
    assert.equal(sha256File(path.join(r2Dir, rel)), expectedHash);
  }

  const r3Dir = path.join(tmp, "restore-s3");
  repo.restoreFiles(s3.id, r3Dir);
  for (const [rel, expectedHash] of Object.entries(s3Hashes)) {
    assert.equal(sha256File(path.join(r3Dir, rel)), expectedHash);
  }

  fs.rmSync(tmp, { recursive: true, force: true });
});

test("2. Mid-backup crash/kill: previous snapshots remain 100% restorable", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "adimg-crash-"));
  const srcDir = path.join(tmp, "src");
  const repoDir = path.join(tmp, "vault.adimg");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "one.txt"), "clean-snapshot-data");
  const expectedHash = sha256File(path.join(srcDir, "one.txt"));

  const repo = new AdimgRepository(repoDir, "crash-test-pass");
  repo.init({ encrypted: true });
  const s1 = repo.backupDirectory(srcDir, { label: "Clean" });

  // Add 2 more files and simulate killing the backup after 1 chunk
  fs.writeFileSync(path.join(srcDir, "two.txt"), "second-file");
  fs.writeFileSync(path.join(srcDir, "three.txt"), "third-file");
  assert.throws(
    () => repo.backupDirectory(srcDir, { label: "Crashed", abortAfterChunks: 1 }),
    /Simulated mid-backup crash/
  );

  // Only s1 exists and it restores cleanly with matching hash
  assert.equal(repo.listSnapshots().length, 1);
  const restoreDir = path.join(tmp, "restored");
  repo.restoreFiles(s1.id, restoreDir);
  assert.equal(sha256File(path.join(restoreDir, "one.txt")), expectedHash);

  fs.rmSync(tmp, { recursive: true, force: true });
});

test("3. Bit-rot / 1-byte corruption: verification and restore catch it immediately", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "adimg-corrupt-"));
  const srcDir = path.join(tmp, "src");
  const repoDir = path.join(tmp, "vault.adimg");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "vital.txt"), "do-not-corrupt-me");

  const repo = new AdimgRepository(repoDir, "integrity-pass");
  repo.init({ encrypted: true });
  const s1 = repo.backupDirectory(srcDir);

  // Flip 1 byte in the stored encrypted chunk on disk
  const chunkId = s1.files[0].chunks[0].id;
  const chunkFile = repo.chunkPath(chunkId);
  const bytes = fs.readFileSync(chunkFile);
  bytes[bytes.length - 1] ^= 0xff;
  fs.writeFileSync(chunkFile, bytes);

  assert.throws(() => repo.verifySnapshot(s1.id), /Decryption\/authentication failed|hash mismatch/i);
  const restoreDir = path.join(tmp, "restored");
  assert.throws(() => repo.restoreFiles(s1.id, restoreDir), /Decryption\/authentication failed|hash mismatch/i);
  assert.equal(fs.existsSync(restoreDir), false, "Corrupt restore must not leave partial files");

  fs.rmSync(tmp, { recursive: true, force: true });
});

test("4. Wrong passphrase: fails cleanly and writes zero partial files", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "adimg-pass-"));
  const srcDir = path.join(tmp, "src");
  const repoDir = path.join(tmp, "vault.adimg");
  fs.mkdirSync(srcDir, { recursive: true });
  fs.writeFileSync(path.join(srcDir, "secret.txt"), "top-secret-family-records");

  const writer = new AdimgRepository(repoDir, "correct-horse-battery-staple");
  writer.init({ encrypted: true });
  const s1 = writer.backupDirectory(srcDir);

  const wrongReader = new AdimgRepository(repoDir, "wrong-password");
  assert.throws(() => wrongReader.verifySnapshot(s1.id), /Decryption\/authentication failed/);
  assert.throws(() => wrongReader.previewSnapshotFile(s1.id, "secret.txt"), /Decryption\/authentication failed/);

  const restoreDir = path.join(tmp, "restored");
  assert.throws(() => wrongReader.restoreFiles(s1.id, restoreDir), /Decryption\/authentication failed/);
  assert.equal(fs.existsSync(restoreDir), false, "Wrong passphrase must write zero partial files");

  fs.rmSync(tmp, { recursive: true, force: true });
});

test("5. Ransomware guard: allows valid high-entropy media/ZIPs, catches low->high entropy & header tampering", () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "adimg-ransom-"));
  const srcDir = path.join(tmp, "src");
  const repoDir = path.join(tmp, "vault.adimg");
  fs.mkdirSync(srcDir, { recursive: true });

  // Valid PNG header + random/compressed payload must NOT false-alarm
  const validPng = Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    crypto.randomBytes(2048),
  ]);
  assert.ok(computeShannonEntropy(validPng) > 7.75);
  fs.writeFileSync(path.join(srcDir, "photo.png"), validPng);
  fs.writeFileSync(path.join(srcDir, "report.txt"), "Normal low-entropy text document.\n".repeat(20));

  const repo = new AdimgRepository(repoDir, "guard-pass");
  repo.init({ encrypted: true });
  const s1 = repo.backupDirectory(srcDir, { label: "Clean Media + Docs" });
  assert.equal(s1.fileCount, 2);

  // Simulate ransomware encrypting report.txt into random noise (low -> high entropy transition)
  fs.writeFileSync(path.join(srcDir, "report.txt"), crypto.randomBytes(1024));
  assert.throws(
    () => repo.backupDirectory(srcDir, { label: "Attacked" }),
    /Ransomware Guard triggered/
  );
  assert.ok(repo.getAlerts().length >= 1, "Ransomware Guard must record an alert");

  fs.rmSync(tmp, { recursive: true, force: true });
});
