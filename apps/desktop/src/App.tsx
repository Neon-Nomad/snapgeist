import { useEffect, useState } from "react";
import {
  ShieldCheck,
  ShieldAlert,
  HardDrive,
  RotateCcw,
  ArrowRightLeft,
  MonitorCheck,
  Lock,
  Sparkles,
  Trash2,
  Play,
  Cpu,
  FolderSearch,
  CheckCircle2,
  FolderOpen,
  Clock,
  Eye,
} from "lucide-react";

type Mode = "easy" | "expert";

const API_BASE = "http://127.0.0.1:4190/api";

interface SnapshotFile {
  path: string;
  sizeBytes: number;
  mtime: string;
}

interface ProofOfBoot {
  testedAt: string;
  passed: boolean;
  hypervisor: string;
  bootDurationMs: number;
  notes: string;
}

interface Snapshot {
  id: string;
  createdAt: string;
  hostname: string;
  kind: string;
  label: string;
  sourcePath: string;
  fileCount: number;
  totalPlainBytes: number;
  totalStoredBytes: number;
  dedupedChunks: number;
  verifiedAt: string | null;
  proofOfBoot: ProofOfBoot | null;
  files: SnapshotFile[];
}

interface PartitionInfo {
  index: number;
  driveLetter: string | null;
  label: string;
  filesystem: string;
  totalBytes: number;
  usedBytes: number;
  isBoot: boolean;
  isSystem: boolean;
}

interface DiskInfo {
  id: string;
  number: number;
  model: string;
  sizeBytes: number;
  table: string;
  healthStatus: string;
  partitions: PartitionInfo[];
}

interface SearchMatch {
  snapshotId: string;
  createdAt: string;
  label: string;
  filePath: string;
  sizeBytes: number;
}

interface HealthSummary {
  status: string;
  message: string;
  snapshotCount: number;
  encrypted: boolean;
  repoDir: string;
  defaultSource?: string;
}

function formatBytes(bytes: number): string {
  if (!bytes) return "0 B";
  const units = ["B", "KB", "MB", "GB", "TB"];
  const i = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  return `${(bytes / Math.pow(1024, i)).toFixed(i === 0 ? 0 : 1)} ${units[i]}`;
}

export default function App() {
  const [mode, setMode] = useState<Mode>("easy");
  const [connected, setConnected] = useState(false);
  const [health, setHealth] = useState<HealthSummary | null>(null);
  const [snapshots, setSnapshots] = useState<Snapshot[]>([]);
  const [disks, setDisks] = useState<DiskInfo[]>([]);
  const [sourcePath, setSourcePath] = useState("");
  const [backupLabel, setBackupLabel] = useState("");
  const [restoreTarget, setRestoreTarget] = useState("");
  const [searchQuery, setSearchQuery] = useState("");
  const [matches, setMatches] = useState<SearchMatch[]>([]);
  const [browsingSnapshot, setBrowsingSnapshot] = useState<Snapshot | null>(null);
  const [previewData, setPreviewData] = useState<{ filePath: string; text: string } | null>(null);
  const [intervalMinutes, setIntervalMinutes] = useState(0);
  const [keepLastN, setKeepLastN] = useState(10);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<{ kind: "success" | "error"; text: string } | null>(null);

  const refreshAll = async () => {
    try {
      const [hRes, sRes, dRes, schRes] = await Promise.all([
        fetch(`${API_BASE}/health`),
        fetch(`${API_BASE}/snapshots`),
        fetch(`${API_BASE}/disks`),
        fetch(`${API_BASE}/schedule`),
      ]);
      if (!hRes.ok || !sRes.ok) throw new Error("Engine unavailable");
      const hData: HealthSummary = await hRes.json();
      const sData = await sRes.json();
      const dData = dRes.ok ? await dRes.json() : { disks: [] };
      const schData = schRes.ok ? await schRes.json() : null;

      setHealth(hData);
      setSnapshots(sData.snapshots || []);
      setDisks(dData.disks || []);
      if (schData?.schedule) {
        setIntervalMinutes(schData.schedule.intervalMinutes);
        setKeepLastN(schData.schedule.keepLastN);
      }
      if (!sourcePath && hData.defaultSource) {
        setSourcePath(hData.defaultSource);
      }
      setConnected(true);
    } catch {
      setConnected(false);
    }
  };

  useEffect(() => {
    refreshAll();
  }, []);

  const runBackup = async (simulateRansomware = false) => {
    setBusy(true);
    setNotice(null);
    try {
      const res = await fetch(`${API_BASE}/backup`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          sourcePath: sourcePath || undefined,
          label: backupLabel || undefined,
          simulateRansomware,
        }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Backup failed");
      setNotice({
        kind: "success",
        text: `Created encrypted snapshot ${data.snapshot.id} (${data.snapshot.fileCount} files, ${formatBytes(data.snapshot.totalStoredBytes)} stored).`,
      });
      setBackupLabel("");
      await refreshAll();
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  };

  const runProofOfBoot = async (snapshotId: string) => {
    setBusy(true);
    setNotice(null);
    try {
      const res = await fetch(`${API_BASE}/prove-boot`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ snapshotId }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Proof-of-Boot failed");
      setNotice({ kind: "success", text: `${snapshotId}: ${data.proof.notes}` });
      await refreshAll();
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  };

  const restoreSnapshot = async (snapshotId: string, fileFilter?: string) => {
    setBusy(true);
    setNotice(null);
    try {
      const res = await fetch(`${API_BASE}/restore`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          snapshotId,
          targetDir: restoreTarget || undefined,
          fileFilter: fileFilter || undefined,
        }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Restore failed");
      setNotice({
        kind: "success",
        text: `Restored ${data.result.restoredCount} file(s) (${formatBytes(data.result.restoredBytes)}) to ${data.result.targetDir}`,
      });
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  };

  const deleteSnapshot = async (snapshotId: string) => {
    setBusy(true);
    setNotice(null);
    try {
      const res = await fetch(`${API_BASE}/snapshots/${snapshotId}`, { method: "DELETE" });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Delete failed");
      setNotice({
        kind: "success",
        text: `Deleted ${snapshotId} cleanly (chainless GC removed ${data.removedChunks} unreferenced chunk(s)).`,
      });
      await refreshAll();
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  };

  const searchBackups = async () => {
    try {
      const res = await fetch(`${API_BASE}/search?q=${encodeURIComponent(searchQuery)}`);
      const data = await res.json();
      setMatches(data.matches || []);
    } catch {
      setMatches([]);
    }
  };

  const previewFile = async (snapshotId: string, filePath: string) => {
    try {
      const res = await fetch(
        `${API_BASE}/snapshots/${snapshotId}/preview?file=${encodeURIComponent(filePath)}`
      );
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Preview failed");
      setPreviewData({ filePath: data.filePath, text: data.text });
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    }
  };

  const saveSchedule = async () => {
    setBusy(true);
    setNotice(null);
    try {
      const res = await fetch(`${API_BASE}/schedule`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ intervalMinutes, keepLastN }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || "Schedule update failed");
      setNotice({
        kind: "success",
        text: `Schedule updated (${intervalMinutes === 0 ? "Manual" : `Every ${intervalMinutes}m`}, keep last ${keepLastN} chainless snapshots).`,
      });
      await refreshAll();
    } catch (err) {
      setNotice({ kind: "error", text: (err as Error).message });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="app-shell">
      <header className="topbar">
        <div className="brand">
          <ShieldCheck size={28} color="#10b981" />
          <div>
            <h1>Snapgeist</h1>
            <div className="brand-sub">Chainless, self-verifying backup &amp; disk imaging</div>
          </div>
        </div>

        <div className="topbar-controls">
          <span className={`pill ${connected ? "pill-ok" : "pill-warn"}`}>
            {connected ? "Local Engine Online" : "Engine Offline (start apps/server)"}
          </span>
          <div className="mode-toggle" role="group" aria-label="UI Mode">
            <button
              className={`mode-btn ${mode === "easy" ? "active" : ""}`}
              onClick={() => setMode("easy")}
            >
              Easy Mode
            </button>
            <button
              className={`mode-btn ${mode === "expert" ? "active" : ""}`}
              onClick={() => setMode("expert")}
            >
              Expert Mode
            </button>
          </div>
        </div>
      </header>

      {notice && <div className={`toast ${notice.kind}`}>{notice.text}</div>}

      <section className={`status-strip ${notice?.kind === "error" ? "alert" : "protected"}`}>
        <div className="status-left">
          {notice?.kind === "error" ? (
            <ShieldAlert size={30} color="#ef4444" />
          ) : (
            <ShieldCheck size={30} color="#10b981" />
          )}
          <div>
            <p className="status-title">
              {health ? health.message : "Connecting to local Snapgeist engine..."}
            </p>
            <p className="status-meta tabular">
              {snapshots.length} chainless snapshot(s) • AES-256-GCM (OpenSSL / scrypt) •{" "}
              {disks.length} physical disk(s) detected • Note: Lost passphrases cannot be recovered
            </p>
          </div>
        </div>
        <button className="btn btn-primary" disabled={busy || !connected} onClick={() => runBackup(false)}>
          <Play size={15} /> Back Up Now
        </button>
      </section>

      {mode === "easy" ? (
        <div className="workspace-split">
          <div className="stack">
            <section className="panel">
              <div className="panel-header">
                <h2 className="panel-title">
                  <HardDrive size={18} color="#3b82f6" /> Protect
                </h2>
                <span className="pill pill-accent">Chainless .orimg</span>
              </div>
              <div className="field-group">
                <label className="field-label" htmlFor="src-path">
                  Folder or drive path to back up
                </label>
                <input
                  id="src-path"
                  className="input mono"
                  value={sourcePath}
                  onChange={(e) => setSourcePath(e.target.value)}
                  placeholder="C:\Users\...\Documents"
                />
              </div>
              <div className="field-group">
                <label className="field-label" htmlFor="snap-label">
                  Snapshot label (optional)
                </label>
                <input
                  id="snap-label"
                  className="input"
                  value={backupLabel}
                  onChange={(e) => setBackupLabel(e.target.value)}
                  placeholder="Before Windows Update"
                />
              </div>
              <button
                className="btn btn-primary"
                style={{ width: "100%" }}
                disabled={busy || !connected}
                onClick={() => runBackup(false)}
              >
                <Play size={14} /> Create Verified Snapshot
              </button>
            </section>

            <section className="panel">
              <div className="panel-header">
                <h2 className="panel-title">
                  <Clock size={18} color="#3b82f6" /> Auto-Schedule &amp; Retention
                </h2>
              </div>
              <div className="inline-controls">
                <select
                  aria-label="Backup schedule interval"
                  className="input"
                  style={{ flex: 1 }}
                  value={intervalMinutes}
                  onChange={(e) => setIntervalMinutes(Number(e.target.value))}
                >
                  <option value={0}>Manual only</option>
                  <option value={5}>Every 5 minutes</option>
                  <option value={60}>Hourly</option>
                  <option value={1440}>Daily (2:00 AM)</option>
                </select>
                <input
                  aria-label="Keep last N snapshots"
                  type="number"
                  min={1}
                  max={100}
                  className="input tabular"
                  style={{ width: 90 }}
                  value={keepLastN}
                  onChange={(e) => setKeepLastN(Number(e.target.value))}
                  title="Keep last N snapshots (chainless GC)"
                />
                <button className="btn" disabled={busy || !connected} onClick={saveSchedule}>
                  Apply
                </button>
              </div>
            </section>

            <section className="panel">
              <div className="panel-header">
                <h2 className="panel-title">
                  <Lock size={18} color="#93c5fd" /> Defend &amp; Prove
                </h2>
              </div>
              <div className="action-list">
                <div className="action-row">
                  <div>
                    <h3>
                      <MonitorCheck size={15} color="#10b981" /> Proof-of-Boot
                    </h3>
                    <p className="muted">Verify chunks &amp; boot readiness on your latest backup.</p>
                  </div>
                  <button
                    className="btn"
                    disabled={busy || snapshots.length === 0}
                    onClick={() => snapshots[0] && runProofOfBoot(snapshots[0].id)}
                  >
                    Test
                  </button>
                </div>
                <div className="action-row">
                  <div>
                    <h3>
                      <ShieldAlert size={15} color="#f59e0b" /> Ransomware Guard
                    </h3>
                    <p className="muted">Pauses backups if sudden bulk encryption is detected.</p>
                  </div>
                  <button
                    className="btn btn-warn"
                    disabled={busy || !connected}
                    onClick={() => runBackup(true)}
                  >
                    Simulate
                  </button>
                </div>
                <div className="action-row">
                  <div>
                    <h3>
                      <ArrowRightLeft size={15} color="#3b82f6" /> Move / Clone
                    </h3>
                    <p className="muted">Larger-to-smaller SSD cloning &amp; Rescue USB.</p>
                  </div>
                  <button className="btn" onClick={() => setMode("expert")}>
                    Disks
                  </button>
                </div>
              </div>
            </section>
          </div>

          <div className="stack">
            <section className="panel">
              <div className="panel-header">
                <h2 className="panel-title">
                  <Sparkles size={18} color="#a78bfa" /> Recover &amp; AI Search (MCP)
                </h2>
                <span className="muted">Search across all chainless snapshots</span>
              </div>
              <div className="search-row">
                <input
                  className="input"
                  placeholder="Find a file to recover (e.g. tax-notes, photo, .txt)..."
                  value={searchQuery}
                  onChange={(e) => setSearchQuery(e.target.value)}
                  onKeyDown={(e) => e.key === "Enter" && searchBackups()}
                />
                <button className="btn btn-primary" onClick={searchBackups} disabled={!connected}>
                  <FolderSearch size={15} /> Find
                </button>
              </div>
              {matches.length > 0 && (
                <div className="match-list">
                  {matches.map((m) => (
                    <div key={`${m.snapshotId}-${m.filePath}`} className="match-item">
                      <div>
                        <strong className="mono">{m.filePath}</strong>
                        <div className="muted tabular">
                          {m.snapshotId} ({m.label}) • {formatBytes(m.sizeBytes)}
                        </div>
                      </div>
                      <button
                        className="btn"
                        disabled={busy}
                        onClick={() => restoreSnapshot(m.snapshotId, m.filePath)}
                      >
                        <RotateCcw size={14} /> Restore File
                      </button>
                    </div>
                  ))}
                </div>
              )}
            </section>

            <section className="panel">
              <div className="panel-header">
                <h2 className="panel-title">Recent Snapshots</h2>
                <span className="muted tabular">{snapshots.length} available</span>
              </div>
              {snapshots.length === 0 ? (
                <p className="muted">No snapshots yet. Click &ldquo;Create Verified Snapshot&rdquo; to begin.</p>
              ) : (
                <table className="table">
                  <thead>
                    <tr>
                      <th>Snapshot</th>
                      <th>Label</th>
                      <th>Files</th>
                      <th>Size</th>
                      <th>Proof</th>
                      <th>Actions</th>
                    </tr>
                  </thead>
                  <tbody>
                    {snapshots.map((s) => (
                      <tr key={s.id}>
                        <td className="mono">{s.id}</td>
                        <td>{s.label}</td>
                        <td className="tabular">{s.fileCount}</td>
                        <td className="tabular">
                          {formatBytes(s.totalPlainBytes)} → {formatBytes(s.totalStoredBytes)}
                        </td>
                        <td>
                          {s.proofOfBoot?.passed ? (
                            <span className="pill pill-ok">
                              <CheckCircle2 size={12} /> Verified
                            </span>
                          ) : (
                            <button className="btn" disabled={busy} onClick={() => runProofOfBoot(s.id)}>
                              Verify
                            </button>
                          )}
                        </td>
                        <td>
                          <div style={{ display: "flex", gap: 6 }}>
                            <button
                              className="btn"
                              disabled={busy}
                              onClick={() => {
                                setBrowsingSnapshot(s);
                                setPreviewData(null);
                              }}
                            >
                              <FolderOpen size={13} /> Browse
                            </button>
                            <button
                              className="btn"
                              disabled={busy}
                              onClick={() => restoreSnapshot(s.id)}
                            >
                              <RotateCcw size={13} /> Restore
                            </button>
                            <button
                              className="btn btn-danger"
                              disabled={busy}
                              onClick={() => deleteSnapshot(s.id)}
                              title="Delete snapshot without breaking others"
                            >
                              <Trash2 size={13} />
                            </button>
                          </div>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              )}
            </section>

            {browsingSnapshot && (
              <section className="panel">
                <div className="panel-header">
                  <h2 className="panel-title">
                    <FolderOpen size={18} color="#10b981" /> Snapshot Explorer —{" "}
                    <span className="mono">{browsingSnapshot.id}</span>
                  </h2>
                  <button className="btn" onClick={() => setBrowsingSnapshot(null)}>
                    Close
                  </button>
                </div>
                <div className="match-list">
                  {browsingSnapshot.files.map((f) => (
                    <div key={f.path} className="match-item">
                      <div>
                        <strong className="mono">{f.path}</strong>
                        <div className="muted tabular">{formatBytes(f.sizeBytes)}</div>
                      </div>
                      <div style={{ display: "flex", gap: 6 }}>
                        <button
                          className="btn"
                          onClick={() => previewFile(browsingSnapshot.id, f.path)}
                        >
                          <Eye size={13} /> Preview
                        </button>
                        <button
                          className="btn btn-primary"
                          onClick={() => restoreSnapshot(browsingSnapshot.id, f.path)}
                        >
                          <RotateCcw size={13} /> Restore
                        </button>
                      </div>
                    </div>
                  ))}
                </div>
                {previewData && (
                  <pre className="preview-box mono">
                    {`// ${previewData.filePath}\n${previewData.text}`}
                  </pre>
                )}
              </section>
            )}
          </div>
        </div>
      ) : (
        <div className="stack">
          <section className="panel">
            <div className="panel-header">
              <h2 className="panel-title">
                <Cpu size={18} color="#3b82f6" /> Live Windows Physical Disks &amp; Partitions
              </h2>
              <button className="btn" onClick={refreshAll}>
                Refresh Disks
              </button>
            </div>
            {disks.map((d) => (
              <div key={d.id} style={{ marginBottom: 18 }}>
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center" }}>
                  <strong>
                    Disk {d.number} — {d.model} ({d.table})
                  </strong>
                  <span className="pill pill-ok tabular">
                    {d.healthStatus} • {formatBytes(d.sizeBytes)}
                  </span>
                </div>
                <div className="partition-bar">
                  {d.partitions.length === 0 ? (
                    <div className="part-seg" style={{ width: "100%", background: "#1f2937" }}>
                      Unpartitioned / Raw ({formatBytes(d.sizeBytes)})
                    </div>
                  ) : (
                    d.partitions.map((p, idx) => {
                      const pct = Math.max(8, Math.round((p.totalBytes / d.sizeBytes) * 100));
                      const bg = p.isBoot ? "#1e3a8a" : p.driveLetter ? "#065f46" : "#374151";
                      return (
                        <div
                          key={p.index ?? idx}
                          className="part-seg"
                          style={{ width: `${pct}%`, background: bg }}
                          title={`${p.driveLetter || ""} ${p.label} (${p.filesystem}) ${formatBytes(p.totalBytes)}`}
                        >
                          {p.driveLetter || p.label} ({p.filesystem})
                        </div>
                      );
                    })
                  )}
                </div>
              </div>
            ))}
          </section>

          <section className="panel">
            <div className="panel-header">
              <h2 className="panel-title">Chainless Snapshot Repository ({health?.repoDir})</h2>
              <div style={{ display: "flex", gap: 8, alignItems: "center" }}>
                <input
                  className="input mono"
                  style={{ width: 260 }}
                  value={restoreTarget}
                  onChange={(e) => setRestoreTarget(e.target.value)}
                  placeholder="Optional restore target folder"
                />
              </div>
            </div>
            <table className="table">
              <thead>
                <tr>
                  <th>ID</th>
                  <th>Created</th>
                  <th>Source</th>
                  <th>Files</th>
                  <th>Logical → Stored</th>
                  <th>Proof-of-Boot</th>
                  <th>Actions</th>
                </tr>
              </thead>
              <tbody>
                {snapshots.map((s) => (
                  <tr key={s.id}>
                    <td className="mono">{s.id}</td>
                    <td className="tabular">{new Date(s.createdAt).toLocaleString()}</td>
                    <td className="mono">{s.sourcePath}</td>
                    <td className="tabular">{s.fileCount}</td>
                    <td className="tabular">
                      {formatBytes(s.totalPlainBytes)} → {formatBytes(s.totalStoredBytes)}
                    </td>
                    <td>
                      {s.proofOfBoot?.passed ? (
                        <span className="pill pill-ok">Passed ({s.proofOfBoot.bootDurationMs}ms)</span>
                      ) : (
                        <button className="btn" disabled={busy} onClick={() => runProofOfBoot(s.id)}>
                          Run Proof-of-Boot
                        </button>
                      )}
                    </td>
                    <td>
                      <div style={{ display: "flex", gap: 6 }}>
                        <button className="btn" disabled={busy} onClick={() => restoreSnapshot(s.id)}>
                          Restore
                        </button>
                        <button className="btn btn-danger" disabled={busy} onClick={() => deleteSnapshot(s.id)}>
                          <Trash2 size={13} /> Delete
                        </button>
                      </div>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </section>
        </div>
      )}
    </div>
  );
}
