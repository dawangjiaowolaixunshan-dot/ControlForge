/// 零依赖安全 JSON 编解码工具，供 FFI 快照、规则分析与本地配置文件持久化使用。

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
        match self {
            JsonValue::Str(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            JsonValue::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_i64(&self) -> Option<i64> {
        match self {
            JsonValue::Int(n) => Some(*n),
            JsonValue::Float(f) => {
                if f.is_finite() && *f >= (i64::MIN as f64) && *f <= (i64::MAX as f64) {
                    Some(*f as i64)
                } else {
                    None
                }
            }
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        self.as_i64().and_then(|v| if v >= 0 { Some(v as u64) } else { None })
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            JsonValue::Float(f) => {
                if f.is_finite() {
                    Some(*f)
                } else {
                    None
                }
            }
            JsonValue::Int(n) => Some(*n as f64),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[JsonValue]> {
        match self {
            JsonValue::Array(items) => Some(items.as_slice()),
            _ => None,
        }
    }

    pub fn get(&self, key: &str) -> Option<&JsonValue> {
        match self {
            JsonValue::Object(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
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
            c if (c as u32) < 0x20 => {
                out.push_str(&format!("\\u{:04x}", c as u32));
            }
            c => out.push(c),
        }
    }
    out
}

pub fn json_str(input: &str) -> String {
    format!("\"{}\"", escape_json_str(input))
}

pub fn json_opt_str(input: Option<&str>) -> String {
    match input {
        Some(s) => json_str(s),
        None => "null".to_string(),
    }
}

pub fn json_opt_u64(input: Option<u64>) -> String {
    match input {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    }
}

pub fn json_opt_u32(input: Option<u32>) -> String {
    match input {
        Some(v) => v.to_string(),
        None => "null".to_string(),
    }
}

/// 格式化合法有限浮点为 JSON 数字（规避 NaN、Infinity 与 -0.0）
pub fn json_f64(value: f64) -> String {
    if !value.is_finite() {
        return "0.0".to_string();
    }
    let normalized = if value == 0.0 { 0.0 } else { value };
    let s = format!("{normalized:.6}");
    let trimmed = s.trim_end_matches('0').trim_end_matches('.');
    if trimmed.contains('.') || !s.contains('.') {
        if trimmed.is_empty() || trimmed == "-" {
            "0.0".to_string()
        } else {
            trimmed.to_string()
        }
    } else {
        format!("{trimmed}.0")
    }
}

pub fn ok_json(message: &str, extra_fields: &str) -> String {
    if extra_fields.is_empty() {
        format!("{{\"ok\":true,\"message\":{}}}", json_str(message))
    } else {
        format!(
            "{{\"ok\":true,\"message\":{},{}}}",
            json_str(message),
            extra_fields
        )
    }
}

pub fn err_json(message: &str) -> String {
    format!("{{\"ok\":false,\"message\":{}}}", json_str(message))
}

pub fn parse_json(input: &str) -> Result<JsonValue, String> {
    let mut parser = Parser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    let val = parser.parse_value()?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(format!("JSON 尾部存在多余字符（位置 {}）", parser.pos));
    }
    Ok(val)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\n' | b'\r' | b'\t' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> Result<JsonValue, String> {
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_object(),
            Some(b'[') => self.parse_array(),
            Some(b'"') => self.parse_string().map(JsonValue::Str),
            Some(b't') => self.expect_literal(b"true", JsonValue::Bool(true)),
            Some(b'f') => self.expect_literal(b"false", JsonValue::Bool(false)),
            Some(b'n') => self.expect_literal(b"null", JsonValue::Null),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            Some(other) => Err(format!("JSON 语法错误：意外字符 '{}'（位置 {}）", other as char, self.pos)),
            None => Err("JSON 输入意外结束".to_string()),
        }
    }

    fn expect_literal(&mut self, lit: &[u8], value: JsonValue) -> Result<JsonValue, String> {
        if self.bytes.len() >= self.pos + lit.len() && &self.bytes[self.pos..self.pos + lit.len()] == lit {
            self.pos += lit.len();
            Ok(value)
        } else {
            Err(format!("JSON 字面量解析失败（位置 {}）", self.pos))
        }
    }

    fn parse_number(&mut self) -> Result<JsonValue, String> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        let digits_start = self.pos;
        while let Some(b'0'..=b'9') = self.peek() {
            self.pos += 1;
        }
        if self.pos == digits_start {
            return Err(format!("JSON 数字格式错误（位置 {}）", start));
        }

        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            let frac_start = self.pos;
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
            if self.pos == frac_start {
                return Err(format!("JSON 小数部分格式错误（位置 {}）", start));
            }
        }

        if matches!(self.peek(), Some(b'e' | b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            let exp_start = self.pos;
            while let Some(b'0'..=b'9') = self.peek() {
                self.pos += 1;
            }
            if self.pos == exp_start {
                return Err(format!("JSON 指数部分格式错误（位置 {}）", start));
            }
        }

        let slice = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|e| format!("UTF-8 错误: {e}"))?;

        if is_float {
            let f: f64 = slice.parse().map_err(|e| format!("浮点解析失败: {e}"))?;
            if !f.is_finite() {
                return Err(format!("JSON 不支持非有限浮点数: {slice}"));
            }
            return Ok(JsonValue::Float(f));
        }

        match slice.parse::<i64>() {
            Ok(n) => Ok(JsonValue::Int(n)),
            Err(_) => {
                let f: f64 = slice.parse().map_err(|e| format!("数字解析失败: {e}"))?;
                if !f.is_finite() {
                    return Err(format!("JSON 数字溢出: {slice}"));
                }
                Ok(JsonValue::Float(f))
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, String> {
        if self.peek() != Some(b'"') {
            return Err(format!("预期字符串引号（位置 {}）", self.pos));
        }
        self.pos += 1;
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                if self.pos >= self.bytes.len() {
                    return Err("JSON 转义序列未结束".to_string());
                }
                let esc = self.bytes[self.pos];
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'b' => out.push('\u{08}'),
                    b'f' => out.push('\u{0C}'),
                    b'u' => {
                        if self.pos + 4 > self.bytes.len() {
                            return Err("JSON \\u 转义长度不足".to_string());
                        }
                        let hex = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
                            .map_err(|_| "无效 \\u 编码".to_string())?;
                        let code = u32::from_str_radix(hex, 16)
                            .map_err(|_| "无效 \\u 十六进制值".to_string())?;
                        self.pos += 4;
                        // 处理 UTF-16 代理对
                        if (0xD800..=0xDBFF).contains(&code)
                            && self.pos + 6 <= self.bytes.len()
                            && self.bytes[self.pos] == b'\\'
                            && self.bytes[self.pos + 1] == b'u'
                        {
                            let low_hex = std::str::from_utf8(&self.bytes[self.pos + 2..self.pos + 6])
                                .map_err(|_| "无效代理对编码".to_string())?;
                            if let Ok(low) = u32::from_str_radix(low_hex, 16) {
                                if (0xDC00..=0xDFFF).contains(&low) {
                                    self.pos += 6;
                                    let cp = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
                                    if let Some(ch) = char::from_u32(cp) {
                                        out.push(ch);
                                        continue;
                                    }
                                }
                            }
                        }
                        let ch = char::from_u32(code).ok_or_else(|| "无效 Unicode 码点".to_string())?;
                        out.push(ch);
                    }
                    other => return Err(format!("不支持的转义字符 \\{}", other as char)),
                }
            } else {
                // 直接提取完整 UTF-8 字符
                let rest = std::str::from_utf8(&self.bytes[self.pos..])
                    .map_err(|e| format!("无效 UTF-8 字符串: {e}"))?;
                let ch = rest.chars().next().ok_or_else(|| "空字符串片段".to_string())?;
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err("JSON 字符串缺少闭合引号".to_string())
    }

    fn parse_array(&mut self) -> Result<JsonValue, String> {
        self.pos += 1; // skip '['
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            let val = self.parse_value()?;
            items.push(val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(JsonValue::Array(items));
                }
                _ => return Err(format!("JSON 数组缺少 ',' 或 ']'（位置 {}）", self.pos)),
            }
        }
    }

    fn parse_object(&mut self) -> Result<JsonValue, String> {
        self.pos += 1; // skip '{'
        let mut entries = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(entries));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(format!("JSON 对象键后缺少 ':'（位置 {}）", self.pos));
            }
            self.pos += 1;
            let val = self.parse_value()?;
            entries.push((key, val));
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(JsonValue::Object(entries));
                }
                _ => return Err(format!("JSON 对象缺少 ',' 或 '}}'（位置 {}）", self.pos)),
            }
        }
    }
}
