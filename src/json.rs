/// 零依赖安全 JSON 编解码工具，供 FFI 快照、规则分析与本地持久化使用。
#[derive(Debug, Clone, PartialEq)]
pub enum JsonValue {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    Str(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

impl JsonValue {
    pub fn as_str(&self) -> Option<&str> {
        match self { Self::Str(s) => Some(s), _ => None }
    }
    pub fn as_bool(&self) -> Option<bool> {
        match self { Self::Bool(b) => Some(*b), _ => None }
    }
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Self::Int(n) => Some(*n),
            Self::Float(f) if f.is_finite() && *f >= i64::MIN as f64 && *f <= i64::MAX as f64 => Some(*f as i64),
            _ => None,
        }
    }
    pub fn as_u64(&self) -> Option<u64> {
        self.as_i64().filter(|&v| v >= 0).map(|v| v as u64)
    }
    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Self::Float(f) if f.is_finite() => Some(*f),
            Self::Int(n) => Some(*n as f64),
            _ => None,
        }
    }
    pub fn as_array(&self) -> Option<&[JsonValue]> {
        match self { Self::Array(items) => Some(items), _ => None }
    }
    pub fn get(&self, key: &str) -> Option<&JsonValue> {
        match self {
            Self::Object(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
}

pub fn escape_json_str(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 8);
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\u{08}' => out.push_str("\\b"),
            '\u{0C}' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

pub fn json_str(input: &str) -> String { format!("\"{}\"", escape_json_str(input)) }
pub fn json_opt_str(input: Option<&str>) -> String { input.map(json_str).unwrap_or_else(|| "null".into()) }
pub fn json_opt_u64(input: Option<u64>) -> String { input.map(|v| v.to_string()).unwrap_or_else(|| "null".into()) }
pub fn json_opt_u32(input: Option<u32>) -> String { input.map(|v| v.to_string()).unwrap_or_else(|| "null".into()) }

pub fn json_f64(value: f64) -> String {
    if !value.is_finite() { return "0.0".into(); }
    let s = format!("{:.6}", if value == 0.0 { 0.0 } else { value });
    let t = s.trim_end_matches('0').trim_end_matches('.');
    if t.is_empty() || t == "-" { "0.0".into() }
    else if t.contains('.') { t.into() } else { format!("{t}.0") }
}

pub fn ok_json(message: &str, extra: &str) -> String {
    if extra.is_empty() { format!("{{\"ok\":true,\"message\":{}}}", json_str(message)) }
    else { format!("{{\"ok\":true,\"message\":{},{extra}}}", json_str(message)) }
}
pub fn err_json(message: &str) -> String { format!("{{\"ok\":false,\"message\":{}}}", json_str(message)) }

pub fn parse_json(input: &str) -> Result<JsonValue, String> {
    let mut p = Parser { b: input.as_bytes(), i: 0 };
    let v = p.val()?;
    p.ws();
    if p.i != p.b.len() { return Err(format!("JSON 尾部多余字符（位置 {}）", p.i)); }
    Ok(v)
}

struct Parser<'a> { b: &'a [u8], i: usize }

impl<'a> Parser<'a> {
    fn ws(&mut self) { while matches!(self.peek(), Some(b' ' | b'\n' | b'\r' | b'\t')) { self.i += 1; } }
    fn peek(&self) -> Option<u8> { self.b.get(self.i).copied() }
    fn val(&mut self) -> Result<JsonValue, String> {
        self.ws();
        match self.peek() {
            Some(b'{') => self.obj(),
            Some(b'[') => self.arr(),
            Some(b'"') => self.str().map(JsonValue::Str),
            Some(b't') => self.lit(b"true", JsonValue::Bool(true)),
            Some(b'f') => self.lit(b"false", JsonValue::Bool(false)),
            Some(b'n') => self.lit(b"null", JsonValue::Null),
            Some(b'-' | b'0'..=b'9') => self.num(),
            Some(c) => Err(format!("JSON 语法错误：意外字符 '{}'（位置 {}）", c as char, self.i)),
            None => Err("JSON 输入意外结束".into()),
        }
    }
    fn lit(&mut self, lit: &[u8], v: JsonValue) -> Result<JsonValue, String> {
        if self.b.get(self.i..self.i + lit.len()) == Some(lit) { self.i += lit.len(); Ok(v) }
        else { Err(format!("JSON 字面量解析失败（位置 {}）", self.i)) }
    }
    fn digits(&mut self) -> bool {
        let s = self.i;
        while matches!(self.peek(), Some(b'0'..=b'9')) { self.i += 1; }
        self.i > s
    }
    fn num(&mut self) -> Result<JsonValue, String> {
        let s = self.i;
        if self.peek() == Some(b'-') { self.i += 1; }
        if !self.digits() { return Err(format!("JSON 数字格式错误（位置 {s}）")); }
        let mut flt = false;
        if self.peek() == Some(b'.') {
            flt = true; self.i += 1;
            if !self.digits() { return Err(format!("JSON 小数部分格式错误（位置 {s}）")); }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            flt = true; self.i += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) { self.i += 1; }
            if !self.digits() { return Err(format!("JSON 指数部分格式错误（位置 {s}）")); }
        }
        let raw = std::str::from_utf8(&self.b[s..self.i]).map_err(|e| format!("UTF-8 错误: {e}"))?;
        if !flt {
            if let Ok(n) = raw.parse::<i64>() { return Ok(JsonValue::Int(n)); }
        }
        let f: f64 = raw.parse().map_err(|e| format!("数字解析失败: {e}"))?;
        if !f.is_finite() { return Err(format!("JSON 不支持非有限浮点数: {raw}")); }
        Ok(JsonValue::Float(f))
    }
    fn hex4(&mut self) -> Result<u32, String> {
        let slice = self.b.get(self.i..self.i + 4).ok_or("JSON \\u 转义长度不足")?;
        let s = std::str::from_utf8(slice).map_err(|_| "无效 \\u 编码")?;
        self.i += 4;
        u32::from_str_radix(s, 16).map_err(|_| "无效 \\u 十六进制值".into())
    }
    fn str(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') { return Err(format!("预期字符串引号（位置 {}）", self.i)); }
        self.i += 1;
        let mut out = String::new();
        while self.i < self.b.len() {
            match self.b[self.i] {
                b'"' => { self.i += 1; return Ok(out); }
                b'\\' => {
                    self.i += 1;
                    let esc = *self.b.get(self.i).ok_or("JSON 转义序列未结束")?;
                    self.i += 1;
                    match esc {
                        b'"' => out.push('"'), b'\\' => out.push('\\'), b'/' => out.push('/'),
                        b'n' => out.push('\n'), b'r' => out.push('\r'), b't' => out.push('\t'),
                        b'b' => out.push('\u{08}'), b'f' => out.push('\u{0C}'),
                        b'u' => {
                            let code = self.hex4()?;
                            if (0xD800..=0xDBFF).contains(&code) && self.b.get(self.i..self.i + 2) == Some(b"\\u") {
                                let saved = self.i;
                                self.i += 2;
                                if let Some(low) = self.hex4().ok().filter(|c| (0xDC00..=0xDFFF).contains(c)) {
                                    let cp = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
                                    if let Some(ch) = char::from_u32(cp) { out.push(ch); continue; }
                                }
                                self.i = saved;
                            }
                            out.push(char::from_u32(code).ok_or("无效 Unicode 码点")?);
                        }
                        c => return Err(format!("不支持的转义字符 \\{}", c as char)),
                    }
                }
                _ => {
                    let rest = std::str::from_utf8(&self.b[self.i..]).map_err(|e| format!("无效 UTF-8: {e}"))?;
                    let ch = rest.chars().next().ok_or("空字符串片段")?;
                    out.push(ch);
                    self.i += ch.len_utf8();
                }
            }
        }
        Err("JSON 字符串缺少闭合引号".into())
    }
    fn arr(&mut self) -> Result<JsonValue, String> {
        self.i += 1; self.ws();
        let mut items = Vec::new();
        if self.peek() == Some(b']') { self.i += 1; return Ok(JsonValue::Array(items)); }
        loop {
            items.push(self.val()?);
            self.ws();
            match self.peek() {
                Some(b',') => self.i += 1,
                Some(b']') => { self.i += 1; return Ok(JsonValue::Array(items)); }
                _ => return Err(format!("JSON 数组缺少 ',' 或 ']'（位置 {}）", self.i)),
            }
        }
    }
    fn obj(&mut self) -> Result<JsonValue, String> {
        self.i += 1; self.ws();
        let mut entries = Vec::new();
        if self.peek() == Some(b'}') { self.i += 1; return Ok(JsonValue::Object(entries)); }
        loop {
            self.ws();
            let k = self.str()?;
            self.ws();
            if self.peek() != Some(b':') { return Err(format!("JSON 对象键后缺少 ':'（位置 {}）", self.i)); }
            self.i += 1;
            entries.push((k, self.val()?));
            self.ws();
            match self.peek() {
                Some(b',') => self.i += 1,
                Some(b'}') => { self.i += 1; return Ok(JsonValue::Object(entries)); }
                _ => return Err(format!("JSON 对象缺少 ',' 或 '}}'（位置 {}）", self.i)),
            }
        }
    }
}
