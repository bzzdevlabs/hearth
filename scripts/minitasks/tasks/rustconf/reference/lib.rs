//! Reference implementation of the `conf` configuration language.
use std::fmt;
use std::time::Duration;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorKind {
    InvalidSection,
    InvalidKey,
    ExpectedEquals,
    MissingValue,
    InvalidValue,
    InvalidList,
    UnterminatedList,
    UnterminatedString,
    InvalidEscape,
    IntegerOverflow,
    TrailingGarbage,
    DuplicateSection,
    DuplicateKey,
    InvalidReference,
    UnresolvedReference,
    ReferenceNotString,
    ReferenceCycle,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfError {
    pub kind: ErrorKind,
    pub line: usize,
    pub column: usize,
}

impl fmt::Display for ConfError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?} at {}:{}", self.kind, self.line, self.column)
    }
}

impl std::error::Error for ConfError {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AccessError {
    Missing,
    WrongType,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Str(String),
    Int(i64),
    Float(f64),
    Bool(bool),
    Duration(Duration),
    List(Vec<Value>),
}

#[derive(Debug, Clone)]
pub struct Config {
    sections: Vec<(String, Vec<(String, Value)>)>,
}

#[derive(Debug, Clone)]
struct Ref {
    section: String,
    key: String,
    line: usize,
    col: usize,
}

#[derive(Debug, Clone)]
enum Seg {
    Lit(String),
    Ref(Ref),
}

#[derive(Debug, Clone)]
enum Raw {
    Plain(Value),
    Str(Vec<Seg>),
    List(Vec<Raw>),
}

fn is_ws(c: char) -> bool {
    c == ' ' || c == '\t' || c == '\r'
}
fn ident_start(c: char) -> bool {
    c.is_ascii_alphabetic() || c == '_'
}
fn ident_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}
fn valid_ident(s: &str) -> bool {
    let mut it = s.chars();
    matches!(it.next(), Some(c) if ident_start(c)) && it.all(ident_char)
}

fn valid_digits(s: &str, radix: u32) -> bool {
    let first = s.chars().next();
    let last = s.chars().last();
    match (first, last) {
        (Some(a), Some(b)) if a.is_digit(radix) && b.is_digit(radix) => {}
        _ => return false,
    }
    !s.contains("__") && s.chars().all(|c| c == '_' || c.is_digit(radix))
}

fn parse_int(text: &str) -> Option<Result<i64, ()>> {
    let (neg, rest) = match text.as_bytes().first() {
        Some(b'-') => (true, &text[1..]),
        Some(b'+') => (false, &text[1..]),
        _ => (false, text),
    };
    let (radix, digits) = match rest.strip_prefix("0x") {
        Some(d) => (16, d),
        None => (10, rest),
    };
    if !valid_digits(digits, radix) {
        return None;
    }
    let mut mag: u64 = 0;
    for c in digits.chars().filter(|&c| c != '_') {
        let d = c.to_digit(radix).unwrap() as u64;
        match mag.checked_mul(radix as u64).and_then(|m| m.checked_add(d)) {
            Some(m) => mag = m,
            None => return Some(Err(())),
        }
    }
    if neg {
        if mag <= 1u64 << 63 {
            Some(Ok((-(mag as i128)) as i64))
        } else {
            Some(Err(()))
        }
    } else if mag <= i64::MAX as u64 {
        Some(Ok(mag as i64))
    } else {
        Some(Err(()))
    }
}

fn parse_float(text: &str) -> Option<f64> {
    let s = text.strip_prefix(['+', '-']).unwrap_or(text);
    let (mant, exp) = match s.find(['e', 'E']) {
        Some(p) => (&s[..p], Some(&s[p + 1..])),
        None => (s, None),
    };
    let (ip, fp) = match mant.find('.') {
        Some(p) => (&mant[..p], Some(&mant[p + 1..])),
        None => (mant, None),
    };
    if fp.is_none() && exp.is_none() {
        return None;
    }
    if !valid_digits(ip, 10) || !fp.map_or(true, |f| valid_digits(f, 10)) {
        return None;
    }
    if let Some(e) = exp {
        if !valid_digits(e.strip_prefix(['+', '-']).unwrap_or(e), 10) {
            return None;
        }
    }
    let clean: String = text.chars().filter(|&c| c != '_').collect();
    clean.parse::<f64>().ok().filter(|v| v.is_finite())
}

fn parse_duration(text: &str) -> Option<Result<Duration, ()>> {
    let mut rest = text;
    let mut comps: Vec<(&str, u8)> = Vec::new();
    let mut last_rank: i8 = -1;
    while !rest.is_empty() {
        let n = rest.bytes().take_while(|b| b.is_ascii_digit()).count();
        if n == 0 {
            return None;
        }
        let (digits, tail) = rest.split_at(n);
        let (rank, len) = if tail.starts_with("ms") {
            (3, 2)
        } else if tail.starts_with('h') {
            (0, 1)
        } else if tail.starts_with('m') {
            (1, 1)
        } else if tail.starts_with('s') {
            (2, 1)
        } else {
            return None;
        };
        if rank as i8 <= last_rank {
            return None;
        }
        last_rank = rank as i8;
        comps.push((digits, rank));
        rest = &tail[len..];
    }
    if comps.is_empty() {
        return None;
    }
    let mut total: u64 = 0;
    for (digits, rank) in comps {
        let mut n: u64 = 0;
        for c in digits.chars() {
            match n
                .checked_mul(10)
                .and_then(|v| v.checked_add(c.to_digit(10).unwrap() as u64))
            {
                Some(v) => n = v,
                None => return Some(Err(())),
            }
        }
        let factor: u64 = [3_600_000, 60_000, 1_000, 1][rank as usize];
        match n.checked_mul(factor).and_then(|v| total.checked_add(v)) {
            Some(v) => total = v,
            None => return Some(Err(())),
        }
    }
    Some(Ok(Duration::from_millis(total)))
}

/// Classify a token that is not a quoted string or a list.
fn classify(text: &str, allow_bare: bool) -> Result<Raw, ErrorKind> {
    match text {
        "true" => return Ok(Raw::Plain(Value::Bool(true))),
        "false" => return Ok(Raw::Plain(Value::Bool(false))),
        _ => {}
    }
    let first = text.chars().next().unwrap_or(' ');
    if first.is_ascii_digit() || first == '+' || first == '-' || first == '.' {
        if let Some(r) = parse_int(text) {
            return r
                .map(|v| Raw::Plain(Value::Int(v)))
                .map_err(|_| ErrorKind::IntegerOverflow);
        }
        if let Some(f) = parse_float(text) {
            return Ok(Raw::Plain(Value::Float(f)));
        }
        if let Some(r) = parse_duration(text) {
            return r
                .map(|d| Raw::Plain(Value::Duration(d)))
                .map_err(|_| ErrorKind::IntegerOverflow);
        }
        return Err(ErrorKind::InvalidValue);
    }
    if allow_bare && first != '[' && first != '"' && !text.contains('"') {
        return Ok(Raw::Str(vec![Seg::Lit(text.to_string())]));
    }
    Err(ErrorKind::InvalidValue)
}

struct Parser {
    c: Vec<char>,
    i: usize,
    line: usize,
    col: usize,
}

type PResult<T> = Result<T, ConfError>;

impl Parser {
    fn peek(&self) -> Option<char> {
        self.c.get(self.i).copied()
    }
    fn bump(&mut self) -> Option<char> {
        let ch = self.peek()?;
        self.i += 1;
        if ch == '\n' {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        Some(ch)
    }
    fn err<T>(&self, kind: ErrorKind) -> PResult<T> {
        Err(ConfError {
            kind,
            line: self.line,
            column: self.col,
        })
    }
    fn err_at<T>(kind: ErrorKind, pos: (usize, usize)) -> PResult<T> {
        Err(ConfError {
            kind,
            line: pos.0,
            column: pos.1,
        })
    }
    fn pos(&self) -> (usize, usize) {
        (self.line, self.col)
    }
    fn skip_ws(&mut self) {
        while matches!(self.peek(), Some(c) if is_ws(c)) {
            self.bump();
        }
    }
    fn skip_comment(&mut self) {
        while matches!(self.peek(), Some(c) if c != '\n') {
            self.bump();
        }
    }
    fn end_of_line(&mut self) -> PResult<()> {
        self.skip_ws();
        match self.peek() {
            None | Some('\n') | Some('#') => Ok(()),
            _ => self.err(ErrorKind::TrailingGarbage),
        }
    }

    fn parse_file(&mut self) -> PResult<Vec<(String, Vec<(String, Raw)>)>> {
        let mut secs: Vec<(String, Vec<(String, Raw)>)> = vec![(String::new(), Vec::new())];
        loop {
            self.skip_ws();
            match self.peek() {
                None => break,
                Some('\n') => {
                    self.bump();
                }
                Some('#') => self.skip_comment(),
                Some('[') => {
                    let pos = self.pos();
                    self.bump();
                    let mut name = String::new();
                    loop {
                        match self.peek() {
                            Some(c) if ident_start(c) => {}
                            _ => return self.err(ErrorKind::InvalidSection),
                        }
                        while matches!(self.peek(), Some(c) if ident_char(c)) {
                            name.push(self.bump().unwrap());
                        }
                        if self.peek() == Some('.') {
                            self.bump();
                            name.push('.');
                        } else {
                            break;
                        }
                    }
                    if self.peek() != Some(']') {
                        return self.err(ErrorKind::InvalidSection);
                    }
                    self.bump();
                    self.end_of_line()?;
                    if secs.iter().any(|(n, _)| *n == name) {
                        return Self::err_at(ErrorKind::DuplicateSection, pos);
                    }
                    secs.push((name, Vec::new()));
                }
                Some(c) => {
                    let pos = self.pos();
                    if !ident_start(c) {
                        return self.err(ErrorKind::InvalidKey);
                    }
                    let mut key = String::new();
                    while matches!(self.peek(), Some(c) if ident_char(c)) {
                        key.push(self.bump().unwrap());
                    }
                    self.skip_ws();
                    if self.peek() != Some('=') {
                        return self.err(ErrorKind::ExpectedEquals);
                    }
                    self.bump();
                    self.skip_ws();
                    if matches!(self.peek(), None | Some('\n') | Some('#')) {
                        return self.err(ErrorKind::MissingValue);
                    }
                    let value = self.parse_value()?;
                    let cur = &mut secs.last_mut().unwrap().1;
                    if cur.iter().any(|(k, _)| *k == key) {
                        return Self::err_at(ErrorKind::DuplicateKey, pos);
                    }
                    cur.push((key, value));
                }
            }
        }
        Ok(secs)
    }

    fn parse_value(&mut self) -> PResult<Raw> {
        match self.peek() {
            Some('"') => {
                let s = self.parse_string()?;
                self.end_of_line()?;
                Ok(s)
            }
            Some('[') => {
                let l = self.parse_list()?;
                self.end_of_line()?;
                Ok(l)
            }
            _ => {
                let start = self.pos();
                let mut text: Vec<char> = Vec::new();
                while let Some(c) = self.peek() {
                    if c == '\n' {
                        break;
                    }
                    text.push(c);
                    self.bump();
                }
                let mut cut = text.len();
                for j in 1..text.len() {
                    if text[j] == '#' && is_ws(text[j - 1]) {
                        cut = j;
                        break;
                    }
                }
                let s: String = text[..cut].iter().collect();
                match classify(s.trim_end_matches(is_ws), true) {
                    Ok(v) => Ok(v),
                    Err(k) => Self::err_at(k, start),
                }
            }
        }
    }

    fn parse_string(&mut self) -> PResult<Raw> {
        let q = self.pos();
        self.bump();
        let mut segs: Vec<Seg> = Vec::new();
        let mut buf = String::new();
        loop {
            match self.peek() {
                None | Some('\n') => return Self::err_at(ErrorKind::UnterminatedString, q),
                Some('"') => {
                    self.bump();
                    break;
                }
                Some('\\') => {
                    let bs = self.pos();
                    self.bump();
                    match self.peek() {
                        Some('n') => buf.push('\n'),
                        Some('t') => buf.push('\t'),
                        Some('"') => buf.push('"'),
                        Some('\\') => buf.push('\\'),
                        Some('$') => buf.push('$'),
                        Some('u') => {
                            self.bump();
                            if self.peek() != Some('{') {
                                return Self::err_at(ErrorKind::InvalidEscape, bs);
                            }
                            self.bump();
                            let mut hex = String::new();
                            while matches!(self.peek(), Some(c) if c.is_ascii_hexdigit()) {
                                hex.push(self.bump().unwrap());
                            }
                            if self.peek() != Some('}') || hex.is_empty() || hex.len() > 6 {
                                return Self::err_at(ErrorKind::InvalidEscape, bs);
                            }
                            match char::from_u32(u32::from_str_radix(&hex, 16).unwrap()) {
                                Some(ch) => buf.push(ch),
                                None => return Self::err_at(ErrorKind::InvalidEscape, bs),
                            }
                        }
                        _ => return Self::err_at(ErrorKind::InvalidEscape, bs),
                    }
                    self.bump();
                }
                Some('$') => {
                    let dp = self.pos();
                    self.bump();
                    if self.peek() != Some('{') {
                        buf.push('$');
                        continue;
                    }
                    self.bump();
                    let mut path = String::new();
                    while matches!(self.peek(), Some(c) if ident_char(c) || c == '.') {
                        path.push(self.bump().unwrap());
                    }
                    if self.peek() != Some('}') || !path.split('.').all(valid_ident) {
                        return Self::err_at(ErrorKind::InvalidReference, dp);
                    }
                    self.bump();
                    let (section, key) = match path.rsplit_once('.') {
                        Some((s, k)) => (s.to_string(), k.to_string()),
                        None => (String::new(), path),
                    };
                    if !buf.is_empty() {
                        segs.push(Seg::Lit(std::mem::take(&mut buf)));
                    }
                    segs.push(Seg::Ref(Ref {
                        section,
                        key,
                        line: dp.0,
                        col: dp.1,
                    }));
                }
                Some(c) => {
                    buf.push(c);
                    self.bump();
                }
            }
        }
        if !buf.is_empty() || segs.is_empty() {
            segs.push(Seg::Lit(buf));
        }
        Ok(Raw::Str(segs))
    }

    fn skip_list_space(&mut self) {
        loop {
            match self.peek() {
                Some(c) if is_ws(c) || c == '\n' => {
                    self.bump();
                }
                Some('#') => self.skip_comment(),
                _ => break,
            }
        }
    }

    fn parse_list(&mut self) -> PResult<Raw> {
        let open = self.pos();
        self.bump();
        let mut items = Vec::new();
        loop {
            self.skip_list_space();
            match self.peek() {
                None => return Self::err_at(ErrorKind::UnterminatedList, open),
                Some(']') => {
                    self.bump();
                    break;
                }
                Some('"') => items.push(self.parse_string()?),
                Some('[') => return self.err(ErrorKind::InvalidValue),
                Some(_) => {
                    let start = self.pos();
                    let mut tok = String::new();
                    while let Some(c) = self.peek() {
                        if is_ws(c) || matches!(c, '\n' | ',' | ']' | '[' | '"' | '#') {
                            break;
                        }
                        tok.push(c);
                        self.bump();
                    }
                    if tok.is_empty() {
                        return Self::err_at(ErrorKind::InvalidValue, start);
                    }
                    match classify(&tok, false) {
                        Ok(v) => items.push(v),
                        Err(k) => return Self::err_at(k, start),
                    }
                }
            }
            self.skip_list_space();
            match self.peek() {
                None => return Self::err_at(ErrorKind::UnterminatedList, open),
                Some(',') => {
                    self.bump();
                }
                Some(']') => {
                    self.bump();
                    break;
                }
                _ => return self.err(ErrorKind::InvalidList),
            }
        }
        Ok(Raw::List(items))
    }
}

fn refs_of(raw: &Raw, out: &mut Vec<Ref>) {
    match raw {
        Raw::Plain(_) => {}
        Raw::Str(segs) => {
            for s in segs {
                if let Seg::Ref(r) = s {
                    out.push(r.clone());
                }
            }
        }
        Raw::List(items) => items.iter().for_each(|i| refs_of(i, out)),
    }
}

type Secs = Vec<(String, Vec<(String, Raw)>)>;

fn lookup<'a>(secs: &'a Secs, r: &Ref) -> Option<&'a Raw> {
    let (_, entries) = secs.iter().find(|(n, _)| *n == r.section)?;
    entries.iter().find(|(k, _)| *k == r.key).map(|(_, v)| v)
}

fn reaches(secs: &Secs, from: &Raw, goal: *const Raw) -> bool {
    let mut seen: Vec<*const Raw> = Vec::new();
    let mut stack = vec![from];
    while let Some(cur) = stack.pop() {
        if std::ptr::eq(cur, goal) {
            return true;
        }
        if seen.contains(&(cur as *const Raw)) {
            continue;
        }
        seen.push(cur as *const Raw);
        let mut rs = Vec::new();
        refs_of(cur, &mut rs);
        for r in rs {
            if let Some(t @ Raw::Str(_)) = lookup(secs, &r) {
                stack.push(t);
            }
        }
    }
    false
}

fn expand(secs: &Secs, raw: &Raw) -> Value {
    match raw {
        Raw::Plain(v) => v.clone(),
        Raw::List(items) => Value::List(items.iter().map(|i| expand(secs, i)).collect()),
        Raw::Str(segs) => {
            let mut out = String::new();
            for s in segs {
                match s {
                    Seg::Lit(t) => out.push_str(t),
                    Seg::Ref(r) => match expand(secs, lookup(secs, r).unwrap()) {
                        Value::Str(t) => out.push_str(&t),
                        _ => unreachable!(),
                    },
                }
            }
            Value::Str(out)
        }
    }
}

impl Config {
    pub fn parse(input: &str) -> Result<Config, ConfError> {
        let text = input.replace("\r\n", "\n");
        let mut p = Parser {
            c: text.chars().collect(),
            i: 0,
            line: 1,
            col: 1,
        };
        let secs = p.parse_file()?;
        for (_, entries) in &secs {
            for (_, raw) in entries {
                let mut rs = Vec::new();
                refs_of(raw, &mut rs);
                for r in rs {
                    let pos = (r.line, r.col);
                    match lookup(&secs, &r) {
                        None => return Parser::err_at(ErrorKind::UnresolvedReference, pos),
                        Some(Raw::Str(_)) => {}
                        Some(_) => return Parser::err_at(ErrorKind::ReferenceNotString, pos),
                    }
                    if let Some(t) = lookup(&secs, &r) {
                        if reaches(&secs, t, raw as *const Raw) {
                            return Parser::err_at(ErrorKind::ReferenceCycle, pos);
                        }
                    }
                }
            }
        }
        let sections = secs
            .iter()
            .map(|(n, es)| {
                (
                    n.clone(),
                    es.iter()
                        .map(|(k, r)| (k.clone(), expand(&secs, r)))
                        .collect(),
                )
            })
            .collect();
        Ok(Config { sections })
    }

    fn get(&self, section: &str, key: &str) -> Result<&Value, AccessError> {
        let (_, entries) = self
            .sections
            .iter()
            .find(|(n, _)| n == section)
            .ok_or(AccessError::Missing)?;
        entries
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v)
            .ok_or(AccessError::Missing)
    }

    pub fn get_str(&self, section: &str, key: &str) -> Result<&str, AccessError> {
        match self.get(section, key)? {
            Value::Str(s) => Ok(s),
            _ => Err(AccessError::WrongType),
        }
    }
    pub fn get_int(&self, section: &str, key: &str) -> Result<i64, AccessError> {
        match self.get(section, key)? {
            Value::Int(i) => Ok(*i),
            _ => Err(AccessError::WrongType),
        }
    }
    pub fn get_float(&self, section: &str, key: &str) -> Result<f64, AccessError> {
        match self.get(section, key)? {
            Value::Float(f) => Ok(*f),
            Value::Int(i) => Ok(*i as f64),
            _ => Err(AccessError::WrongType),
        }
    }
    pub fn get_bool(&self, section: &str, key: &str) -> Result<bool, AccessError> {
        match self.get(section, key)? {
            Value::Bool(b) => Ok(*b),
            _ => Err(AccessError::WrongType),
        }
    }
    pub fn get_duration(&self, section: &str, key: &str) -> Result<Duration, AccessError> {
        match self.get(section, key)? {
            Value::Duration(d) => Ok(*d),
            _ => Err(AccessError::WrongType),
        }
    }
    pub fn get_list(&self, section: &str, key: &str) -> Result<&[Value], AccessError> {
        match self.get(section, key)? {
            Value::List(l) => Ok(l),
            _ => Err(AccessError::WrongType),
        }
    }

    pub fn sections(&self) -> Vec<&str> {
        self.sections
            .iter()
            .filter(|(n, es)| !(n.is_empty() && es.is_empty()))
            .map(|(n, _)| n.as_str())
            .collect()
    }

    pub fn keys(&self, section: &str) -> Option<Vec<&str>> {
        let (_, es) = self.sections.iter().find(|(n, _)| n == section)?;
        Some(es.iter().map(|(k, _)| k.as_str()).collect())
    }
}
