use std::collections::BTreeSet;
use std::io::{self, BufRead, Write};
use std::sync::Mutex;

use crate::bundle::{export_basket_json, export_bug_report_json};
use crate::config::{
    invoice_dedup_key, is_invoice_record, BasketItem, CaptureRecord, StateStore,
    MAX_FULL_HISTORY_ITEMS,
};
use crate::json::{json_opt_str, json_str, parse_json, JsonValue};
use crate::platform::epoch_to_local_datetime;

fn rpc_id_json(id: &JsonValue) -> String {
    match id {
        JsonValue::Int(n) => n.to_string(),
        JsonValue::Float(f) if f.is_finite() => format!("{}", *f as i64),
        JsonValue::Str(s) => json_str(s),
        _ => "null".into(),
    }
}

fn rpc_ok(id: &JsonValue, result_json: &str) -> String {
    format!("{{\"jsonrpc\":\"2.0\",\"id\":{},\"result\":{result_json}}}", rpc_id_json(id))
}

fn rpc_err(id: Option<&JsonValue>, code: i32, message: &str) -> String {
    let id_s = id.map(rpc_id_json).unwrap_or_else(|| "null".into());
    format!(
        "{{\"jsonrpc\":\"2.0\",\"id\":{id_s},\"error\":{{\"code\":{code},\"message\":{}}}}}",
        json_str(message)
    )
}

fn tool_text_result(text: &str, is_error: bool) -> String {
    format!(
        "{{\"content\":[{{\"type\":\"text\",\"text\":{}}}],\"isError\":{is_error}}}",
        json_str(text)
    )
}

fn opt_str_param(args: &JsonValue, key: &str) -> Option<String> {
    args.get(key)
        .and_then(JsonValue::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn basket_items_to_export_json(items: &[BasketItem]) -> String {
    format!("[{}]", items.iter().map(BasketItem::to_json).collect::<Vec<_>>().join(","))
}

fn latest_capture_json(store: &StateStore) -> String {
    let item = store
        .full_history
        .first()
        .or_else(|| store.history.first())
        .map(CaptureRecord::to_json)
        .unwrap_or_else(|| "null".into());
    format!("{{\"ok\":true,\"item\":{item}}}")
}

fn invoice_summary_json(store: &StateStore, query: &str, month: Option<&str>, limit: usize) -> String {
    let tokens: Vec<String> = query
        .split_whitespace()
        .map(|t| t.trim().to_lowercase())
        .filter(|t| !t.is_empty())
        .collect();
    let month_filter = month.map(str::trim).filter(|s| !s.is_empty());
    let eff_limit = if limit == 0 { 100 } else { limit.min(MAX_FULL_HISTORY_ITEMS) };

    let matched: Vec<&CaptureRecord> = store
        .full_history
        .iter()
        .filter(|rec| {
            let is_inv = is_invoice_record(
                rec.category.as_deref(),
                rec.invoice_no.as_deref(),
                rec.amount_cents,
            );
            if !is_inv {
                return false;
            }
            if let Some(m) = month_filter {
                let date_hit = rec.content_date.as_deref().is_some_and(|cd| cd.starts_with(m));
                let epoch_hit = if rec.content_date.as_deref().is_none_or(|s| s.is_empty()) {
                    let dt = epoch_to_local_datetime(rec.created_at_epoch as i64, None);
                    format!("{:04}-{:02}", dt.year, dt.month) == m
                } else {
                    false
                };
                if !date_hit && !epoch_hit {
                    return false;
                }
            }
            if !tokens.is_empty() {
                let hay = format!(
                    "{} {} {} {} {} {} {}",
                    rec.display_title.as_deref().unwrap_or(""),
                    rec.summary.as_deref().unwrap_or(""),
                    rec.ocr_text.as_deref().unwrap_or(""),
                    rec.app_name.as_deref().unwrap_or(""),
                    rec.content_date.as_deref().unwrap_or(""),
                    rec.invoice_no.as_deref().unwrap_or(""),
                    rec.path,
                )
                .to_lowercase();
                if !tokens.iter().all(|t| hay.contains(t)) {
                    return false;
                }
            }
            true
        })
        .collect();

    let mut seen = BTreeSet::<String>::new();
    let mut unique_count = 0usize;
    let mut duplicate_count = 0usize;
    let mut total_cents: i64 = 0;

    for rec in &matched {
        let key = invoice_dedup_key(
            rec.invoice_no.as_deref(),
            rec.content_date.as_deref(),
            rec.display_title.as_deref(),
            rec.summary.as_deref(),
            rec.amount_cents,
        );
        if let Some(k) = key {
            if !seen.insert(k) {
                duplicate_count += 1;
                continue;
            }
        }
        unique_count += 1;
        if let Some(c) = rec.amount_cents {
            total_cents = total_cents.saturating_add(c);
        }
    }

    let abs = total_cents.unsigned_abs();
    let sign = if total_cents < 0 { "-" } else { "" };
    let total_yuan = format!("{sign}{}.{:02}", abs / 100, abs % 100);
    let items_json: Vec<String> = matched.iter().take(eff_limit).map(|r| r.to_json()).collect();

    format!(
        "{{\"ok\":true,\"month\":{},\"invoice_count\":{},\"unique_count\":{unique_count},\"duplicate_invoice_count\":{duplicate_count},\"total_amount_cents\":{total_cents},\"total_amount_yuan\":{},\"items\":[{}]}}",
        json_opt_str(month_filter),
        matched.len(),
        json_str(&total_yuan),
        items_json.join(","),
    )
}

fn resolve_export_payload(
    store: &Mutex<StateStore>,
    args: &JsonValue,
    default_safe_redact: bool,
    include_title: bool,
) -> Result<String, String> {
    let (default_dir, basket_json) = {
        let s = store.lock().unwrap_or_else(|e| e.into_inner());
        (s.config.screenshot_dir.clone(), basket_items_to_export_json(&s.basket))
    };
    let base_dir = opt_str_param(args, "base_dir").unwrap_or(default_dir);
    let safe_redact = args
        .get("safe_redact")
        .and_then(JsonValue::as_bool)
        .unwrap_or(default_safe_redact);

    let items_json = if let Some(arr) = args.get("items").and_then(JsonValue::as_array) {
        let mut out = Vec::with_capacity(arr.len());
        for (i, v) in arr.iter().enumerate() {
            if let Some(item) = BasketItem::from_json(v, i + 1) {
                out.push(item.to_json());
            }
        }
        format!("[{}]", out.join(","))
    } else {
        basket_json
    };

    if include_title {
        let title = opt_str_param(args, "title").unwrap_or_else(|| "控台问题复现".into());
        Ok(format!(
            "{{\"base_dir\":{},\"title\":{},\"safe_redact\":{safe_redact},\"items\":{items_json}}}",
            json_str(&base_dir),
            json_str(&title),
        ))
    } else {
        Ok(format!(
            "{{\"base_dir\":{},\"safe_redact\":{safe_redact},\"items\":{items_json}}}",
            json_str(&base_dir),
        ))
    }
}

fn execute_tool(store: &Mutex<StateStore>, name: &str, args: &JsonValue) -> Result<String, String> {
    match name {
        "get_latest_capture" => {
            let s = store.lock().unwrap_or_else(|e| e.into_inner());
            Ok(latest_capture_json(&s))
        }
        "search_captures" => {
            let q = opt_str_param(args, "query").unwrap_or_default();
            let cat = opt_str_param(args, "category");
            let month = opt_str_param(args, "month");
            let kind = opt_str_param(args, "kind");
            let limit = args.get("limit").and_then(JsonValue::as_u64).unwrap_or(30) as usize;
            let s = store.lock().unwrap_or_else(|e| e.into_inner());
            Ok(s.search_history(&q, cat.as_deref(), month.as_deref(), kind.as_deref(), limit))
        }
        "get_basket" => {
            let s = store.lock().unwrap_or_else(|e| e.into_inner());
            Ok(format!("{{\"ok\":true,\"count\":{},\"items\":{}}}", s.basket.len(), s.basket_to_json()))
        }
        "export_agent_bundle" => {
            let payload = resolve_export_payload(store, args, false, false)?;
            export_basket_json(&payload)
        }
        "get_invoice_summary" => {
            let q = opt_str_param(args, "query").unwrap_or_default();
            let month = opt_str_param(args, "month");
            let limit = args.get("limit").and_then(JsonValue::as_u64).unwrap_or(100) as usize;
            let s = store.lock().unwrap_or_else(|e| e.into_inner());
            Ok(invoice_summary_json(&s, &q, month.as_deref(), limit))
        }
        "export_bug_report" => {
            let payload = resolve_export_payload(store, args, true, true)?;
            export_bug_report_json(&payload)
        }
        _ => Err(format!("未知工具: {name}")),
    }
}

fn tools_list_json() -> &'static str {
    concat!(
        "{\"tools\":[",
        "{\"name\":\"get_latest_capture\",\"description\":\"获取最新一次截屏或录屏记录及其离线分析结果\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}},",
        "{\"name\":\"search_captures\",\"description\":\"按关键词、分类、月份或类型搜索本地截屏/录屏记忆库（最多5000条）\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"query\":{\"type\":\"string\",\"description\":\"空格分隔的多关键词\"},\"category\":{\"type\":\"string\",\"description\":\"分类，如 发票/报错/代码/聊天\"},\"month\":{\"type\":\"string\",\"description\":\"月份 YYYY-MM\"},\"kind\":{\"type\":\"string\",\"description\":\"screenshot 或 recording\"},\"limit\":{\"type\":\"integer\",\"description\":\"返回条数上限\"}}}},",
        "{\"name\":\"get_basket\",\"description\":\"读取当前持久化素材篮中的待整理截图与录屏条目\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}},",
        "{\"name\":\"export_agent_bundle\",\"description\":\"将素材篮或指定条目极速导出为含 manifest.json 与故事板的 AI 素材包\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"base_dir\":{\"type\":\"string\"},\"safe_redact\":{\"type\":\"boolean\",\"description\":\"是否优先打包隐私脱敏版图片\"},\"items\":{\"type\":\"array\"}}}},",
        "{\"name\":\"get_invoice_summary\",\"description\":\"按月份或关键词汇总去重后的发票/付款记录与总金额\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"month\":{\"type\":\"string\",\"description\":\"月份 YYYY-MM\"},\"query\":{\"type\":\"string\"},\"limit\":{\"type\":\"integer\"}}}},",
        "{\"name\":\"export_bug_report\",\"description\":\"将报错截图、录屏与 OCR 文本打包为脱敏优先的 Bug复现单.md\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"base_dir\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"safe_redact\":{\"type\":\"boolean\"},\"items\":{\"type\":\"array\"}}}}",
        "]}"
    )
}

fn resources_list_json() -> &'static str {
    concat!(
        "{\"resources\":[",
        "{\"uri\":\"controlforge://basket\",\"name\":\"当前素材篮\",\"description\":\"ControlForge 持久化的当前素材篮 JSON\",\"mimeType\":\"application/json\"},",
        "{\"uri\":\"controlforge://recent\",\"name\":\"最近捕获记录\",\"description\":\"最近 30 条截屏与录屏记录 JSON\",\"mimeType\":\"application/json\"}",
        "]}"
    )
}

pub fn handle_mcp_request(store: &Mutex<StateStore>, line: &str) -> Option<String> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    let root = match parse_json(trimmed) {
        Ok(v) => v,
        Err(_) => return Some(rpc_err(None, -32700, "JSON 解析失败")),
    };
    let id = root.get("id")?;
    let Some(method) = root.get("method").and_then(JsonValue::as_str) else {
        return Some(rpc_err(Some(id), -32600, "请求缺少 method 字段"));
    };
    let empty_obj = JsonValue::Object(Vec::new());
    let params = root.get("params").unwrap_or(&empty_obj);

    match method {
        "notifications/initialized" | "notifications/cancelled" => None,
        "initialize" => {
            let res = format!(
                "{{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{{\"tools\":{{}},\"resources\":{{}}}},\"serverInfo\":{{\"name\":\"controlforge\",\"version\":{}}}}}",
                json_str(env!("CARGO_PKG_VERSION"))
            );
            Some(rpc_ok(id, &res))
        }
        "ping" => Some(rpc_ok(id, "{}")),
        "tools/list" => Some(rpc_ok(id, tools_list_json())),
        "tools/call" => {
            let Some(name) = params.get("name").and_then(JsonValue::as_str) else {
                return Some(rpc_err(Some(id), -32602, "tools/call 缺少 name 参数"));
            };
            store.lock().unwrap_or_else(|e| e.into_inner()).sync_from_disk_if_changed();
            let args = params.get("arguments").unwrap_or(&empty_obj);
            let res = match execute_tool(store, name, args) {
                Ok(out) => tool_text_result(&out, false),
                Err(err) => tool_text_result(&err, true),
            };
            Some(rpc_ok(id, &res))
        }
        "resources/list" => Some(rpc_ok(id, resources_list_json())),
        "resources/read" => {
            let Some(uri) = params.get("uri").and_then(JsonValue::as_str) else {
                return Some(rpc_err(Some(id), -32602, "resources/read 缺少 uri 参数"));
            };
            let text = {
                let mut s = store.lock().unwrap_or_else(|e| e.into_inner());
                s.sync_from_disk_if_changed();
                match uri {
                    "controlforge://basket" => s.basket_to_json(),
                    "controlforge://recent" => s.history_to_json(),
                    _ => return Some(rpc_err(Some(id), -32602, &format!("未知资源 URI: {uri}"))),
                }
            };
            let res = format!(
                "{{\"contents\":[{{\"uri\":{},\"mimeType\":\"application/json\",\"text\":{}}}]}}",
                json_str(uri),
                json_str(&text)
            );
            Some(rpc_ok(id, &res))
        }
        _ => Some(rpc_err(Some(id), -32601, &format!("不支持的方法: {method}"))),
    }
}

pub fn run_mcp_stdio(store: &Mutex<StateStore>) -> i32 {
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = stdout.lock();
    for line_res in stdin.lock().lines() {
        let Ok(line) = line_res else { break };
        if let Some(resp) = handle_mcp_request(store, &line) {
            if writeln!(out, "{resp}").is_err() || out.flush().is_err() {
                return 1;
            }
        }
    }
    0
}

fn parse_argv_to_obj(arr: &[JsonValue]) -> Result<JsonValue, String> {
    let tokens: Vec<String> = arr
        .iter()
        .filter_map(JsonValue::as_str)
        .map(str::to_string)
        .collect();
    let cmd = tokens.first().ok_or("CLI 参数为空")?.clone();
    let mut entries: Vec<(String, JsonValue)> = vec![("command".into(), JsonValue::Str(cmd))];
    let mut i = 1usize;
    while i < tokens.len() {
        let tok = &tokens[i];
        if let Some(flag) = tok.strip_prefix("--") {
            let key = flag.replace('-', "_");
            if let Some((k, v)) = key.split_once('=') {
                entries.push((k.into(), JsonValue::Str(v.into())));
            } else if matches!(key.as_str(), "safe_redact") {
                entries.push((key, JsonValue::Bool(true)));
            } else if i + 1 < tokens.len() && !tokens[i + 1].starts_with("--") {
                let val = &tokens[i + 1];
                if key == "limit" {
                    if let Ok(n) = val.parse::<i64>() {
                        entries.push((key, JsonValue::Int(n)));
                    }
                } else if val == "true" || val == "false" {
                    entries.push((key, JsonValue::Bool(val == "true")));
                } else {
                    entries.push((key, JsonValue::Str(val.clone())));
                }
                i += 1;
            } else {
                entries.push((key, JsonValue::Bool(true)));
            }
        } else if !entries.iter().any(|(k, _)| k == "query") {
            entries.push(("query".into(), JsonValue::Str(tok.clone())));
        }
        i += 1;
    }
    Ok(JsonValue::Object(entries))
}

pub fn run_cli_json(store: &Mutex<StateStore>, args_json: &str) -> Result<String, String> {
    let parsed = parse_json(args_json)?;
    let obj = if let Some(arr) = parsed.as_array() {
        parse_argv_to_obj(arr)?
    } else if let Some(arr) = parsed.get("argv").or_else(|| parsed.get("args")).and_then(JsonValue::as_array) {
        parse_argv_to_obj(arr)?
    } else {
        parsed
    };

    let cmd = opt_str_param(&obj, "command")
        .or_else(|| opt_str_param(&obj, "cmd"))
        .ok_or("缺少 command 参数")?;
    let args = obj.get("params").unwrap_or(&obj);
    store.lock().unwrap_or_else(|e| e.into_inner()).sync_from_disk_if_changed();

    match cmd.as_str() {
        "latest" => execute_tool(store, "get_latest_capture", args),
        "search" => execute_tool(store, "search_captures", args),
        "basket" => execute_tool(store, "get_basket", args),
        "export-basket" => execute_tool(store, "export_agent_bundle", args),
        "invoices" => execute_tool(store, "get_invoice_summary", args),
        "bug-report" => execute_tool(store, "export_bug_report", args),
        "mcp-config" => {
            let bin = opt_str_param(args, "binary_path")
                .or_else(|| opt_str_param(args, "binary"))
                .unwrap_or_else(|| "controlforge".into());
            let mcp_json = format!(
                "{{\"mcpServers\":{{\"controlforge\":{{\"command\":{},\"args\":[\"--mcp\"]}}}}}}",
                json_str(&bin)
            );
            Ok(format!(
                "{{\"ok\":true,\"command\":{},\"args\":[\"--mcp\"],\"mcp_config_json\":{},\"clients\":[\"Claude Code\",\"Cursor\",\"Codex\",\"Antigravity\"]}}",
                json_str(&bin),
                json_str(&mcp_json),
            ))
        }
        _ => Err(format!("未知 CLI 子命令: {cmd}")),
    }
}
