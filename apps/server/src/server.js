import http from "node:http";
import path from "node:path";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { AdimgRepository } from "./adimg.js";
import { getWindowsDisks } from "./disks.js";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT_DIR = path.resolve(__dirname, "..", "..", "..");
const DEFAULT_REPO = path.join(ROOT_DIR, "demo-vault.adimg");
const SAMPLE_SOURCE = path.join(ROOT_DIR, "sample-data");

// Seed a small sample folder if it doesn't exist so users can test immediately
function ensureSampleData() {
  if (!fs.existsSync(SAMPLE_SOURCE)) {
    fs.mkdirSync(path.join(SAMPLE_SOURCE, "Photos"), { recursive: true });
    fs.mkdirSync(path.join(SAMPLE_SOURCE, "Documents"), { recursive: true });
    fs.writeFileSync(
      path.join(SAMPLE_SOURCE, "Documents", "tax-notes-2026.txt"),
      "Snapgeist sample document: chainless encrypted backup test.\n"
    );
    fs.writeFileSync(
      path.join(SAMPLE_SOURCE, "Photos", "family-trip-readme.txt"),
      "Sample photo metadata placeholder for instant restore testing.\n"
    );
  }
}

ensureSampleData();
const repo = new AdimgRepository(process.env.SNAPGEIST_REPO || process.env.ANCHORDISK_REPO || DEFAULT_REPO);
repo.init({ encrypted: true });

function sendJson(res, status, data) {
  res.writeHead(status, {
    "Content-Type": "application/json",
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET,POST,DELETE,OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
  });
  res.end(JSON.stringify(data));
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let raw = "";
    req.on("data", (chunk) => (raw += chunk));
    req.on("end", () => {
      try {
        resolve(raw ? JSON.parse(raw) : {});
      } catch (e) {
        reject(e);
      }
    });
    req.on("error", reject);
  });
}

const PORT = Number(process.env.PORT || 4190);

let scheduleConfig = {
  intervalMinutes: 0, // 0 = manual only
  keepLastN: 10,
  lastAutoRunAt: null,
};
let scheduleTimer = null;

function applyScheduleTimer() {
  if (scheduleTimer) {
    clearInterval(scheduleTimer);
    scheduleTimer = null;
  }
  if (scheduleConfig.intervalMinutes > 0) {
    const ms = scheduleConfig.intervalMinutes * 60 * 1000;
    scheduleTimer = setInterval(() => {
      try {
        repo.backupDirectory(SAMPLE_SOURCE, { label: "Scheduled Auto-Backup" });
        repo.applyRetentionPolicy(scheduleConfig.keepLastN);
        scheduleConfig.lastAutoRunAt = new Date().toISOString();
      } catch (err) {
        console.error("Scheduled backup error:", err.message);
      }
    }, ms);
  }
}

const server = http.createServer(async (req, res) => {
  if (req.method === "OPTIONS") {
    res.writeHead(204, {
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET,POST,DELETE,OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type",
    });
    return res.end();
  }

  const url = new URL(req.url, `http://127.0.0.1:${PORT}`);
  try {
    if (req.method === "GET" && url.pathname === "/api/health") {
      return sendJson(res, 200, {
        ...repo.getHealthSummary(),
        defaultSource: SAMPLE_SOURCE,
      });
    }

    if (req.method === "GET" && url.pathname === "/api/disks") {
      const disks = await getWindowsDisks();
      return sendJson(res, 200, { disks });
    }

    if (req.method === "GET" && url.pathname === "/api/snapshots") {
      return sendJson(res, 200, { snapshots: repo.listSnapshots() });
    }

    if (req.method === "POST" && url.pathname === "/api/backup") {
      const body = await readBody(req);
      const source = body.sourcePath || SAMPLE_SOURCE;
      const snap = repo.backupDirectory(source, {
        label: body.label || null,
        kind: body.kind || "FilesAndFolders",
        simulateRansomware: Boolean(body.simulateRansomware),
      });
      return sendJson(res, 201, { snapshot: snap });
    }

    if (req.method === "POST" && url.pathname === "/api/verify") {
      const body = await readBody(req);
      const report = repo.verifySnapshot(body.snapshotId);
      return sendJson(res, 200, { report });
    }

    if (req.method === "POST" && url.pathname === "/api/prove-boot") {
      const body = await readBody(req);
      const proof = repo.runProofOfBoot(body.snapshotId);
      return sendJson(res, 200, { proof });
    }

    if (req.method === "POST" && url.pathname === "/api/restore") {
      const body = await readBody(req);
      const targetDir = body.targetDir || path.join(ROOT_DIR, "restored-files");
      const result = repo.restoreFiles(body.snapshotId, targetDir, body.fileFilter || null);
      return sendJson(res, 200, { result });
    }

    if (req.method === "GET" && url.pathname === "/api/search") {
      const q = url.searchParams.get("q") || "";
      return sendJson(res, 200, { matches: repo.searchFiles(q) });
    }

    if (req.method === "GET" && url.pathname.startsWith("/api/snapshots/") && url.pathname.endsWith("/preview")) {
      const id = url.pathname.slice("/api/snapshots/".length, -"/preview".length);
      const file = url.searchParams.get("file") || "";
      return sendJson(res, 200, repo.previewSnapshotFile(id, file));
    }

    if (req.method === "GET" && url.pathname === "/api/schedule") {
      return sendJson(res, 200, { schedule: scheduleConfig });
    }

    if (req.method === "POST" && url.pathname === "/api/schedule") {
      const body = await readBody(req);
      scheduleConfig = {
        ...scheduleConfig,
        intervalMinutes: Math.max(0, Number(body.intervalMinutes ?? scheduleConfig.intervalMinutes)),
        keepLastN: Math.max(1, Number(body.keepLastN ?? scheduleConfig.keepLastN)),
      };
      applyScheduleTimer();
      const retention = repo.applyRetentionPolicy(scheduleConfig.keepLastN);
      return sendJson(res, 200, { schedule: scheduleConfig, retention });
    }

    if (req.method === "DELETE" && url.pathname.startsWith("/api/snapshots/")) {
      const id = url.pathname.replace("/api/snapshots/", "");
      const result = repo.deleteSnapshotAndGc(id);
      return sendJson(res, 200, result);
    }

    return sendJson(res, 404, { error: "Not found" });
  } catch (err) {
    return sendJson(res, 400, { error: err.message });
  }
});

server.listen(PORT, "127.0.0.1", () => {
  console.log(`Snapgeist local engine listening on http://127.0.0.1:${PORT}`);
  console.log(`Repository: ${repo.repoDir}`);
});
