use conf::*;
use std::time::Duration;

#[test]
fn basic_values() {
    let c = Config::parse("name = demo\n[server]\nport = 0x1F_90\ntimeout = 1h30m\ndebug = true\n")
        .unwrap();
    assert_eq!(c.get_str("", "name"), Ok("demo"));
    assert_eq!(c.get_int("server", "port"), Ok(8080));
    assert_eq!(
        c.get_duration("server", "timeout"),
        Ok(Duration::from_secs(5400))
    );
    assert_eq!(c.get_bool("server", "debug"), Ok(true));
    assert_eq!(c.get_int("server", "nope"), Err(AccessError::Missing));
    assert_eq!(c.get_int("server", "debug"), Err(AccessError::WrongType));
}

#[test]
fn references_and_lists() {
    let src =
        "[paths]\nroot = \"/srv\"\nlogs = \"${paths.root}/log\"\nports = [80,\n  443, # tls\n]\n";
    let c = Config::parse(src).unwrap();
    assert_eq!(c.get_str("paths", "logs"), Ok("/srv/log"));
    assert_eq!(
        c.get_list("paths", "ports"),
        Ok(&[Value::Int(80), Value::Int(443)][..])
    );
    assert_eq!(c.sections(), vec!["paths"]);
    assert_eq!(c.keys("paths"), Some(vec!["root", "logs", "ports"]));
}

#[test]
fn error_position() {
    let e = Config::parse("a = 1\nb = \"x\\q\"\n").unwrap_err();
    assert_eq!((e.kind, e.line, e.column), (ErrorKind::InvalidEscape, 2, 7));
}
