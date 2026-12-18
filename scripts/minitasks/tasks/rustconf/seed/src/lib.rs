//! `conf`: parser and typed accessor for a small configuration language.
//! The language is specified in README.md. Standard library only.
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

/// A parse error. `line` and `column` are 1-based; see README.md for the exact position of each kind.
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
    /// The section or the key does not exist.
    Missing,
    /// The key exists but holds a value of another type.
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
    // Add your own fields.
}

impl Config {
    pub fn parse(input: &str) -> Result<Config, ConfError> {
        todo!()
    }

    pub fn get_str(&self, section: &str, key: &str) -> Result<&str, AccessError> {
        todo!()
    }

    pub fn get_int(&self, section: &str, key: &str) -> Result<i64, AccessError> {
        todo!()
    }

    pub fn get_float(&self, section: &str, key: &str) -> Result<f64, AccessError> {
        todo!()
    }

    pub fn get_bool(&self, section: &str, key: &str) -> Result<bool, AccessError> {
        todo!()
    }

    pub fn get_duration(&self, section: &str, key: &str) -> Result<Duration, AccessError> {
        todo!()
    }

    pub fn get_list(&self, section: &str, key: &str) -> Result<&[Value], AccessError> {
        todo!()
    }

    /// Sections in order of declaration (see README.md for the root section).
    pub fn sections(&self) -> Vec<&str> {
        todo!()
    }

    /// Keys of a section in order of definition, or `None` if the section does not exist.
    pub fn keys(&self, section: &str) -> Option<Vec<&str>> {
        todo!()
    }
}
