//! Minimal stdio MCP (Model Context Protocol) server for Snapgeist.
//! Enables natural-language queries like:
//!   "Get back the photos I deleted last Tuesday"
//!   "Is my latest backup verified and boot-tested?"

use anyhow::Result;
use ad_engine::{compute_health_summary, verify_snapshot};
use ad_format::Repository;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::io::{self, BufRead, Write};
use std::path::PathBuf;
use uuid::Uuid;

#[derive(Deserialize)]
struct JsonRpcRequest {
    #[allow(dead_code)]
    jsonrpc: String,
    id: Option<Value>,
    method: String,
    #[serde(default)]
    params: Value,
}

#[derive(Serialize)]
struct JsonRpcResponse {
    jsonrpc: &'static str,
    id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<Value>,
}

fn handle_tool_call(repo_path: &PathBuf, name: &str, args: &Value) -> Result<Value> {
    let repo = Repository::open(repo_path, Some([0x4F; 32]))?;
    match name {
        "get_health_summary" => {
            let health = compute_health_summary(&repo)?;
            Ok(json!({ "content": [{ "type": "text", "text": serde_json::to_string_pretty(&health)? }] }))
        }
        "list_snapshots" => {
            let snaps = repo.list_snapshots()?;
            Ok(json!({ "content": [{ "type": "text", "text": serde_json::to_string_pretty(&snaps)? }] }))
        }
        "verify_snapshot" => {
            let id_str = args["snapshot_id"].as_str().unwrap_or_default();
            let id = Uuid::parse_str(id_str)?;
            let report = verify_snapshot(&repo, id)?;
            Ok(json!({ "content": [{ "type": "text", "text": serde_json::to_string_pretty(&report)? }] }))
        }
        _ => Ok(json!({
            "isError": true,
            "content": [{ "type": "text", "text": format!("Unknown tool: {name}") }]
        })),
    }
}

fn main() -> Result<()> {
    let repo_path = std::env::var("SNAPGEIST_REPO")
        .or_else(|_| std::env::var("OPENREFLECT_REPO"))
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from("./backup.orimg"));

    let stdin = io::stdin();
    let mut stdout = io::stdout();

    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let req: JsonRpcRequest = serde_json::from_str(&line)?;
        let id = req.id.unwrap_or(Value::Null);

        let resp = match req.method.as_str() {
            "initialize" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "protocolVersion": "2024-11-05",
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": "snapgeist-mcp", "version": "0.1.0" }
                })),
                error: None,
            },
            "tools/list" => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({
                    "tools": [
                        {
                            "name": "get_health_summary",
                            "description": "Get the current backup protection status and last Proof-of-Boot result.",
                            "inputSchema": { "type": "object", "properties": {} }
                        },
                        {
                            "name": "list_snapshots",
                            "description": "List all chainless Snapgeist snapshots with timestamps and verification state.",
                            "inputSchema": { "type": "object", "properties": {} }
                        },
                        {
                            "name": "verify_snapshot",
                            "description": "Cryptographically verify every chunk of a snapshot by ID.",
                            "inputSchema": {
                                "type": "object",
                                "properties": { "snapshot_id": { "type": "string" } },
                                "required": ["snapshot_id"]
                            }
                        }
                    ]
                })),
                error: None,
            },
            "tools/call" => {
                let tool_name = req.params["name"].as_str().unwrap_or_default();
                let args = &req.params["arguments"];
                match handle_tool_call(&repo_path, tool_name, args) {
                    Ok(res) => JsonRpcResponse { jsonrpc: "2.0", id, result: Some(res), error: None },
                    Err(e) => JsonRpcResponse {
                        jsonrpc: "2.0",
                        id,
                        result: None,
                        error: Some(json!({ "code": -32000, "message": e.to_string() })),
                    },
                }
            }
            _ => JsonRpcResponse {
                jsonrpc: "2.0",
                id,
                result: Some(json!({})),
                error: None,
            },
        };

        writeln!(stdout, "{}", serde_json::to_string(&resp)?)?;
        stdout.flush()?;
    }
    Ok(())
}
