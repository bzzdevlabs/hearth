use conf::*;
use std::time::Duration;

fn ok(s: &str) -> Config {
    Config::parse(s).unwrap_or_else(|e| panic!("{s:?} should parse, got {e}"))
}

fn err(s: &str) -> (ErrorKind, usize, usize) {
    match Config::parse(s) {
        Err(e) => (e.kind, e.line, e.column),
        Ok(_) => panic!("{s:?} should fail"),
    }
}

fn s(v: &str) -> Value {
    Value::Str(v.to_string())
}

#[test]
fn sections_in_declaration_order_with_root_first() {
    let c = ok("z = 1\n[b]\nx = 1\n[a.c]\n[a]\ny = 2\n");
    assert_eq!(c.sections(), vec!["", "b", "a.c", "a"]);
    assert_eq!(c.keys("b"), Some(vec!["x"]));
    assert_eq!(c.keys("a.c"), Some(vec![]));
    assert_eq!(c.keys(""), Some(vec!["z"]));
    assert_eq!(c.keys("zz"), None);
}

#[test]
fn root_not_listed_when_empty() {
    let c = ok("# nothing\n[s]\n");
    assert_eq!(c.sections(), vec!["s"]);
    assert_eq!(c.keys(""), Some(vec![]));
    assert_eq!(c.keys("s"), Some(vec![]));
}

#[test]
fn empty_input() {
    for src in ["", "\n\n  \n", "# only a comment"] {
        let c = ok(src);
        assert!(c.sections().is_empty());
        assert_eq!(c.keys(""), Some(vec![]));
    }
}

#[test]
fn keys_in_definition_order() {
    let c = ok("[s]\nb = 1\na = 2\nc = 3");
    assert_eq!(c.keys("s"), Some(vec!["b", "a", "c"]));
}

#[test]
fn no_implicit_parent_section() {
    let c = ok("[a.b]\nx = 1\n");
    assert_eq!(c.sections(), vec!["a.b"]);
    assert_eq!(c.keys("a"), None);
    assert_eq!(c.get_int("a", "x"), Err(AccessError::Missing));
    assert_eq!(c.get_int("a.b", "x"), Ok(1));
}

#[test]
fn comments_blank_lines_and_whitespace() {
    let c = ok("# c\n\n   # d\n  [s]   # header\n\tk\t=\t 3 \t# t\n  q=\"x\"   \n");
    assert_eq!(c.get_int("s", "k"), Ok(3));
    assert_eq!(c.get_str("s", "q"), Ok("x"));
}

#[test]
fn crlf_line_endings() {
    let c = ok("a = 1\r\nb = \"x\"\r\n[s]\r\nl = [1,\r\n2]\r\n");
    assert_eq!(c.get_int("", "a"), Ok(1));
    assert_eq!(c.get_str("", "b"), Ok("x"));
    assert_eq!(
        c.get_list("s", "l"),
        Ok(&[Value::Int(1), Value::Int(2)][..])
    );
    assert_eq!(err("a = 1\r\n= 2\r\n"), (ErrorKind::InvalidKey, 2, 1));
}

#[test]
fn bare_strings() {
    let c = ok("a = hello  big world  \nb = x#y\nc = x # y\nd = /usr/bin:${no}\ne = True\nf = inf\ng = a,b=c[d]\nh = ya\\nb\ni = nan\n");
    assert_eq!(c.get_str("", "a"), Ok("hello  big world"));
    assert_eq!(c.get_str("", "b"), Ok("x#y"));
    assert_eq!(c.get_str("", "c"), Ok("x"));
    assert_eq!(c.get_str("", "d"), Ok("/usr/bin:${no}"));
    assert_eq!(c.get_str("", "e"), Ok("True"));
    assert_eq!(c.get_str("", "f"), Ok("inf"));
    assert_eq!(c.get_str("", "g"), Ok("a,b=c[d]"));
    assert_eq!(c.get_str("", "h"), Ok("ya\\nb"));
    assert_eq!(c.get_str("", "i"), Ok("nan"));
}

#[test]
fn bare_string_errors() {
    for src in [
        "a = -x",
        "a = .hidden",
        "a = +",
        "a = a\"b",
        "a = 1x",
        "a = 12 34",
    ] {
        assert_eq!(err(src), (ErrorKind::InvalidValue, 1, 5), "{src}");
    }
}

#[test]
fn hash_needs_whitespace_before_it_to_be_a_comment() {
    assert_eq!(err("a = 5#c"), (ErrorKind::InvalidValue, 1, 5));
    assert_eq!(ok("a = 5 #c").get_int("", "a"), Ok(5));
    assert_eq!(ok("a = \"x\"#c\n[s]#c\n").get_str("", "a"), Ok("x"));
    assert_eq!(ok("a = true#c").get_str("", "a"), Ok("true#c"));
}

#[test]
fn booleans() {
    let c = ok("a = true\nb = false\nc = TRUE\nd = true false\n");
    assert_eq!(c.get_bool("", "a"), Ok(true));
    assert_eq!(c.get_bool("", "b"), Ok(false));
    assert_eq!(c.get_bool("", "c"), Err(AccessError::WrongType));
    assert_eq!(c.get_str("", "c"), Ok("TRUE"));
    assert_eq!(c.get_str("", "d"), Ok("true false"));
}

#[test]
fn quoted_escapes() {
    let c = ok("a = \"x\\ty\\n\\\"q\\\" \\\\ \\u{e9}\\u{1F600}\\u{000041}\\u{4a}\"");
    assert_eq!(c.get_str("", "a"), Ok("x\ty\n\"q\" \\ é😀AJ"));
}

#[test]
fn quoted_keeps_special_characters_literally() {
    let c = ok("a = \"# not [a] = comment, \\u{24}{x}\"\nb = \"\"\nc = \"héllo ✓  \"\n");
    assert_eq!(c.get_str("", "a"), Ok("# not [a] = comment, ${x}"));
    assert_eq!(c.get_str("", "b"), Ok(""));
    assert_eq!(c.get_str("", "c"), Ok("héllo ✓  "));
}

#[test]
fn integer_forms() {
    let c = ok("a = 42\nb = -7\nc = +7\nd = 1_000_000\ne = 0xFF\nf = -0xff\ng = 0x1_F\nh = 007\ni = -0\nj = 0xAbC\n");
    let got: Vec<i64> = "abcdefghij"
        .chars()
        .map(|k| c.get_int("", &k.to_string()).unwrap())
        .collect();
    assert_eq!(got, vec![42, -7, 7, 1_000_000, 255, -255, 31, 7, 0, 0xabc]);
}

#[test]
fn integer_limits() {
    let c = ok("a = 9223372036854775807\nb = -9223372036854775808\nc = -0x8000000000000000\nd = 0x7FFFFFFFFFFFFFFF\n");
    assert_eq!(c.get_int("", "a"), Ok(i64::MAX));
    assert_eq!(c.get_int("", "b"), Ok(i64::MIN));
    assert_eq!(c.get_int("", "c"), Ok(i64::MIN));
    assert_eq!(c.get_int("", "d"), Ok(i64::MAX));
}

#[test]
fn integer_overflow() {
    for src in [
        "a = 9223372036854775808",
        "a = -9223372036854775809",
        "a = 0xFFFFFFFFFFFFFFFF",
        "a = 0x8000000000000000",
        "a = 99999999999999999999999999",
        "a = 0x1_0000_0000_0000_0000",
    ] {
        assert_eq!(err(src), (ErrorKind::IntegerOverflow, 1, 5), "{src}");
    }
}

#[test]
fn integer_malformed() {
    for src in [
        "a = 1__0",
        "a = 1_",
        "a = 0x_1",
        "a = 0x1_",
        "a = 0X10",
        "a = 0x",
        "a = 0xg1",
        "a = 0b101",
        "a = 1,000",
        "a = ++1",
        "a = 1_.5",
    ] {
        assert_eq!(err(src), (ErrorKind::InvalidValue, 1, 5), "{src}");
    }
}

#[test]
fn float_forms() {
    let c =
        ok("a = 1.5\nb = -0.25\nc = 1e3\nd = 2.5E-3\ne = 1_0.2_5\nf = +1e+2\ng = 1e1_0\nh = 0.0\n");
    assert_eq!(c.get_float("", "a"), Ok(1.5));
    assert_eq!(c.get_float("", "b"), Ok(-0.25));
    assert_eq!(c.get_float("", "c"), Ok(1000.0));
    assert_eq!(c.get_float("", "d"), Ok(2.5e-3));
    assert_eq!(c.get_float("", "e"), Ok(10.25));
    assert_eq!(c.get_float("", "f"), Ok(100.0));
    assert_eq!(c.get_float("", "g"), Ok(1e10));
    assert_eq!(c.get_float("", "h"), Ok(0.0));
    assert_eq!(c.get_int("", "c"), Err(AccessError::WrongType));
}

#[test]
fn float_malformed() {
    for src in [
        "a = 1.",
        "a = .5",
        "a = 1.e3",
        "a = 1e",
        "a = 1e+",
        "a = 1.5.2",
        "a = 0x1.5",
        "a = 1e999",
        "a = 1._5",
        "a = -.5",
    ] {
        assert_eq!(err(src), (ErrorKind::InvalidValue, 1, 5), "{src}");
    }
}

#[test]
fn get_float_accepts_integers_only_one_way() {
    let c = ok("a = 3\nb = 3.0\nc = \"3\"\n");
    assert_eq!(c.get_float("", "a"), Ok(3.0));
    assert_eq!(c.get_int("", "b"), Err(AccessError::WrongType));
    assert_eq!(c.get_float("", "c"), Err(AccessError::WrongType));
    assert_eq!(c.get_str("", "c"), Ok("3"));
    assert_eq!(c.get_str("", "a"), Err(AccessError::WrongType));
}

#[test]
fn durations() {
    let c = ok("a = 250ms\nb = 3s\nc = 2m\nd = 1h30m\ne = 1s250ms\nf = 0s\ng = 90m\nh = 1h2m3s4ms\ni = 5m\nj = 007ms\n");
    let ms = |k: &str| c.get_duration("", k).unwrap();
    assert_eq!(ms("a"), Duration::from_millis(250));
    assert_eq!(ms("b"), Duration::from_secs(3));
    assert_eq!(ms("c"), Duration::from_secs(120));
    assert_eq!(ms("d"), Duration::from_secs(5400));
    assert_eq!(ms("e"), Duration::from_millis(1250));
    assert_eq!(ms("f"), Duration::ZERO);
    assert_eq!(ms("g"), Duration::from_secs(5400));
    assert_eq!(ms("h"), Duration::from_millis(3_723_004));
    assert_eq!(ms("i"), Duration::from_secs(300));
    assert_eq!(ms("j"), Duration::from_millis(7));
}

#[test]
fn duration_malformed() {
    for src in [
        "a = 30m1h",
        "a = 1m1m",
        "a = 1h30",
        "a = 1.5s",
        "a = -5s",
        "a = +5s",
        "a = 1_0s",
        "a = 10 s",
        "a = 5 m",
        "a = 1S",
        "a = 1d",
        "a = 5mm",
        "a = 1s2m",
    ] {
        let (kind, l, c) = err(src);
        assert_eq!((kind, l, c), (ErrorKind::InvalidValue, 1, 5), "{src}");
    }
}

#[test]
fn duration_overflow() {
    let c = ok("a = 18446744073709551615ms\n");
    assert_eq!(c.get_duration("", "a"), Ok(Duration::from_millis(u64::MAX)));
    for src in [
        "a = 18446744073709551616ms",
        "a = 18446744073709552s",
        "a = 9999999999999999h",
        "a = 18446744073709551s999ms",
    ] {
        assert_eq!(err(src), (ErrorKind::IntegerOverflow, 1, 5), "{src}");
    }
}

#[test]
fn lists_with_mixed_kinds() {
    let c = ok("a = [1, \"two\", 3.5, true, 2s, 0x10]\nb = []\nc = [ ]\nd = [1,2,]\ne = [\"x\"]\nf = [-1,+2 , 3_0]\n");
    let want = vec![
        Value::Int(1),
        s("two"),
        Value::Float(3.5),
        Value::Bool(true),
        Value::Duration(Duration::from_secs(2)),
        Value::Int(16),
    ];
    assert_eq!(c.get_list("", "a"), Ok(&want[..]));
    assert_eq!(c.get_list("", "b"), Ok(&[][..]));
    assert_eq!(c.get_list("", "c"), Ok(&[][..]));
    assert_eq!(c.get_list("", "d"), Ok(&[Value::Int(1), Value::Int(2)][..]));
    assert_eq!(c.get_list("", "e"), Ok(&[s("x")][..]));
    assert_eq!(
        c.get_list("", "f"),
        Ok(&[Value::Int(-1), Value::Int(2), Value::Int(30)][..])
    );
}

#[test]
fn lists_spanning_lines_with_comments() {
    let c = ok("l = [\n  1, # one\n  2 ,\n\n  # whole-line comment\n  \"a,]#b\"\n]  # end\nafter = 1\n[s]\nm = [1#x\n,2]\n");
    assert_eq!(
        c.get_list("", "l"),
        Ok(&[Value::Int(1), Value::Int(2), s("a,]#b")][..])
    );
    assert_eq!(c.get_int("", "after"), Ok(1));
    assert_eq!(
        c.get_list("s", "m"),
        Ok(&[Value::Int(1), Value::Int(2)][..])
    );
}

#[test]
fn list_syntax_errors_and_positions() {
    assert_eq!(err("a = [1 2]"), (ErrorKind::InvalidList, 1, 8));
    assert_eq!(err("a = [1\n 2]"), (ErrorKind::InvalidList, 2, 2));
    assert_eq!(err("a = [1\"x\"]"), (ErrorKind::InvalidList, 1, 7));
    assert_eq!(err("a = [1,,2]"), (ErrorKind::InvalidValue, 1, 8));
    assert_eq!(err("a = [,]"), (ErrorKind::InvalidValue, 1, 6));
    assert_eq!(err("a = [,1]"), (ErrorKind::InvalidValue, 1, 6));
    assert_eq!(err("a = [[1]]"), (ErrorKind::InvalidValue, 1, 6));
    assert_eq!(err("a = [abc]"), (ErrorKind::InvalidValue, 1, 6));
    assert_eq!(err("a = [1, 2x]"), (ErrorKind::InvalidValue, 1, 9));
    assert_eq!(
        err("a = [1,\n 99999999999999999999]"),
        (ErrorKind::IntegerOverflow, 2, 2)
    );
}

#[test]
fn list_unterminated_reports_the_opening_bracket() {
    assert_eq!(err("a = [1, 2"), (ErrorKind::UnterminatedList, 1, 5));
    assert_eq!(
        err("x = 1\n  a = [1,\n2,\n"),
        (ErrorKind::UnterminatedList, 2, 7)
    );
    assert_eq!(err("a = [1 # x"), (ErrorKind::UnterminatedList, 1, 5));
    assert_eq!(err("a = ["), (ErrorKind::UnterminatedList, 1, 5));
    assert_eq!(err("a = [1\nb = 2\n"), (ErrorKind::InvalidList, 2, 1));
}

#[test]
fn list_unterminated_string_position() {
    assert_eq!(
        err("a = [1,\n  \"x]"),
        (ErrorKind::UnterminatedString, 2, 3)
    );
}

#[test]
fn trailing_garbage_positions() {
    assert_eq!(err("a = \"x\" y"), (ErrorKind::TrailingGarbage, 1, 9));
    assert_eq!(err("a = \"x\"\"y\""), (ErrorKind::TrailingGarbage, 1, 8));
    assert_eq!(err("[s] x"), (ErrorKind::TrailingGarbage, 1, 5));
    assert_eq!(err("[s]]"), (ErrorKind::TrailingGarbage, 1, 4));
    assert_eq!(err("a = [\n1,\n]]"), (ErrorKind::TrailingGarbage, 3, 2));
    assert_eq!(err("a = [1]x"), (ErrorKind::TrailingGarbage, 1, 8));
}

#[test]
fn string_escape_errors_report_the_backslash() {
    for tail in [
        "\\q\"",
        "\\u12\"",
        "\\u{}\"",
        "\\u{1234567}\"",
        "\\u{D800}\"",
        "\\u{110000}\"",
        "\\u{zz}\"",
        "\\r\"",
        "\\u{41\"",
        "\\\n",
    ] {
        let src = format!("a = \"x{tail}");
        assert_eq!(err(&src), (ErrorKind::InvalidEscape, 1, 7), "{src:?}");
    }
    assert_eq!(err("b = 1\nc = \"\\x\""), (ErrorKind::InvalidEscape, 2, 6));
}

#[test]
fn unterminated_string_reports_the_opening_quote() {
    assert_eq!(err("a = \"abc"), (ErrorKind::UnterminatedString, 1, 5));
    assert_eq!(
        err("a = 1\n b = \"abc\nc = 1"),
        (ErrorKind::UnterminatedString, 2, 6)
    );
    assert_eq!(err("a = \"abc\\\""), (ErrorKind::UnterminatedString, 1, 5));
}

#[test]
fn invalid_section_headers() {
    assert_eq!(err("[]"), (ErrorKind::InvalidSection, 1, 2));
    assert_eq!(err("[a"), (ErrorKind::InvalidSection, 1, 3));
    assert_eq!(err("[a b]"), (ErrorKind::InvalidSection, 1, 3));
    assert_eq!(err("[a..b]"), (ErrorKind::InvalidSection, 1, 4));
    assert_eq!(err("[1a]"), (ErrorKind::InvalidSection, 1, 2));
    assert_eq!(err("[a.]"), (ErrorKind::InvalidSection, 1, 4));
    assert_eq!(err("[ a]"), (ErrorKind::InvalidSection, 1, 2));
    assert_eq!(err("  [a ]"), (ErrorKind::InvalidSection, 1, 5));
    assert_eq!(err("[é]"), (ErrorKind::InvalidSection, 1, 2));
    assert_eq!(err("x = 1\n[a.b\n"), (ErrorKind::InvalidSection, 2, 5));
    assert_eq!(
        ok("[my-sec.sub_1.X]\nmy-key = 1\n_x = 2\nk9 = 3\n").keys("my-sec.sub_1.X"),
        Some(vec!["my-key", "_x", "k9"])
    );
}

#[test]
fn invalid_key_and_missing_equals() {
    for (src, col) in [
        ("1a = 2", 1),
        ("  -x = 1", 3),
        ("é = 1", 1),
        ("\"a\" = 1", 1),
        ("=1", 1),
        ("]", 1),
    ] {
        assert_eq!(err(src), (ErrorKind::InvalidKey, 1, col), "{src}");
    }
    assert_eq!(err("ab"), (ErrorKind::ExpectedEquals, 1, 3));
    assert_eq!(err("a b = 1"), (ErrorKind::ExpectedEquals, 1, 3));
    assert_eq!(err("a # c"), (ErrorKind::ExpectedEquals, 1, 3));
    assert_eq!(err("a: 1"), (ErrorKind::ExpectedEquals, 1, 2));
    assert_eq!(err("a.b = 1"), (ErrorKind::ExpectedEquals, 1, 2));
    assert_eq!(err("[s]\nkey  "), (ErrorKind::ExpectedEquals, 2, 6));
}

#[test]
fn missing_value() {
    assert_eq!(err("a ="), (ErrorKind::MissingValue, 1, 4));
    assert_eq!(err("a =   "), (ErrorKind::MissingValue, 1, 7));
    assert_eq!(err("a = # c"), (ErrorKind::MissingValue, 1, 5));
    assert_eq!(err("a =\nb = 1"), (ErrorKind::MissingValue, 1, 4));
}

#[test]
fn duplicate_keys() {
    assert_eq!(err("a=1\na=2"), (ErrorKind::DuplicateKey, 2, 1));
    assert_eq!(
        err("[s]\n  x = 1\n  x = 2"),
        (ErrorKind::DuplicateKey, 3, 3)
    );
    let c = ok("x = 1\n[s]\nx = 2\n[t]\nx = 3\nX = 4\n");
    assert_eq!(c.get_int("s", "x"), Ok(2));
    assert_eq!(c.get_int("t", "X"), Ok(4));
}

#[test]
fn duplicate_sections() {
    assert_eq!(
        err("[a]\n[b]\n [a] # c"),
        (ErrorKind::DuplicateSection, 3, 2)
    );
    assert_eq!(
        err("[a]\nx = 1\n[a]\ny = 2"),
        (ErrorKind::DuplicateSection, 3, 1)
    );
    assert_eq!(err("[a]\n[a] x"), (ErrorKind::TrailingGarbage, 2, 5));
    assert!(Config::parse("[a]\n[a.b]\n[A]\n").is_ok());
}

#[test]
fn syntax_error_in_value_beats_duplicate_key() {
    assert_eq!(err("a = 1\na = 1x"), (ErrorKind::InvalidValue, 2, 5));
    assert_eq!(err("a = 1\na = \"x"), (ErrorKind::UnterminatedString, 2, 5));
}

#[test]
fn first_error_in_file_order_and_syntax_before_references() {
    assert_eq!(
        err("a = 1\nb = 1x\nc = \"x\n"),
        (ErrorKind::InvalidValue, 2, 5)
    );
    assert_eq!(
        err("a = \"${nope}\"\nb = 1x"),
        (ErrorKind::InvalidValue, 2, 5)
    );
    assert_eq!(err("a = 1\na = 2\nb = ["), (ErrorKind::DuplicateKey, 2, 1));
}

#[test]
fn references_basic_forward_chain_and_root() {
    let c = ok("name = demo\n[s]\nv = \"<${name}>\"\nw = \"${t.w}!\"\n[t]\nw = \"hi\"\nx = \"1\"\ny = \"${t.x}2\"\nz = \"${t.y}3${t.y}\"\n[u.v]\nk = \"${s.v}${t.w}\"\n");
    assert_eq!(c.get_str("s", "v"), Ok("<demo>"));
    assert_eq!(c.get_str("s", "w"), Ok("hi!"));
    assert_eq!(c.get_str("t", "y"), Ok("12"));
    assert_eq!(c.get_str("t", "z"), Ok("12312"));
    assert_eq!(c.get_str("u.v", "k"), Ok("<demo>hi"));
}

#[test]
fn references_in_lists() {
    let c = ok("q = \"Q\"\nb = bare word\nl = [\"${q}\", 1, \"x${q}y\",\n \"${b}\"]\n");
    assert_eq!(
        c.get_list("", "l"),
        Ok(&[s("Q"), Value::Int(1), s("xQy"), s("bare word")][..])
    );
}

#[test]
fn escaped_dollar_never_starts_a_reference() {
    let c = ok("s = \"\\${q}\"\na = \"\\${x}\"\nb = \"\\u{24}{x}\"\nc = \"$\"\nd = \"$x\"\ne = \"a$\"\nf = \"${s}\"\ng = \"$$\"\nh = \"$${c}\"\ni = \"{x}\"\n");
    assert_eq!(c.get_str("", "a"), Ok("${x}"));
    assert_eq!(c.get_str("", "b"), Ok("${x}"));
    assert_eq!(c.get_str("", "c"), Ok("$"));
    assert_eq!(c.get_str("", "d"), Ok("$x"));
    assert_eq!(c.get_str("", "e"), Ok("a$"));
    assert_eq!(c.get_str("", "f"), Ok("${q}"));
    assert_eq!(c.get_str("", "g"), Ok("$$"));
    assert_eq!(c.get_str("", "h"), Ok("$$"));
    assert_eq!(c.get_str("", "i"), Ok("{x}"));
}

#[test]
fn reference_syntax_errors_report_the_dollar() {
    for body in [
        "${}", "${a b}", "${a.}", "${.a}", "${abc", "${a.b\"", "${ a}", "${a..b}", "${1a}",
    ] {
        let src = format!("a = \"{body}\"");
        let src = if body.ends_with('"') {
            format!("a = \"{body}")
        } else {
            src
        };
        assert_eq!(err(&src), (ErrorKind::InvalidReference, 1, 6), "{src}");
    }
    assert_eq!(
        err("a = \"ok ${s}\"\nb = [\"x\", \"y${\"]"),
        (ErrorKind::InvalidReference, 2, 13)
    );
}

#[test]
fn unresolved_references() {
    assert_eq!(err("a = \"x${b}\""), (ErrorKind::UnresolvedReference, 1, 7));
    assert_eq!(
        err("a = \"${no.b}\""),
        (ErrorKind::UnresolvedReference, 1, 6)
    );
    assert_eq!(
        err("[s]\nk = \"v\"\n[t]\na = \"${k}\""),
        (ErrorKind::UnresolvedReference, 4, 6)
    );
    assert_eq!(
        err("[a.b]\nk = \"v\"\n[t]\na = \"${a.k}\""),
        (ErrorKind::UnresolvedReference, 4, 6)
    );
    assert_eq!(
        err("a = \"${K}\"\nk = \"v\""),
        (ErrorKind::UnresolvedReference, 1, 6)
    );
    assert_eq!(
        err("l = [1,\n  \"${zz}\"]"),
        (ErrorKind::UnresolvedReference, 2, 4)
    );
    assert_eq!(
        err("a = \"${a-b.c_d}\""),
        (ErrorKind::UnresolvedReference, 1, 6)
    );
}

#[test]
fn reference_to_non_string() {
    for (target, name) in [
        ("5", "int"),
        ("1.5", "float"),
        ("true", "bool"),
        ("3s", "duration"),
        ("[\"x\"]", "list"),
    ] {
        let src = format!("n = {target}\n[s]\na = \"${{n}}\"");
        assert_eq!(err(&src), (ErrorKind::ReferenceNotString, 3, 6), "{name}");
    }
    assert_eq!(
        err("a = \"${n}${nope}\"\nn = 5"),
        (ErrorKind::ReferenceNotString, 1, 6)
    );
    assert_eq!(
        err("a = \"${nope}${n}\"\nn = 5"),
        (ErrorKind::UnresolvedReference, 1, 6)
    );
    assert_eq!(
        err("a = \"${b}\"\nb = bare\nc = \"${l}\"\nl = [\"${b}\"]"),
        (ErrorKind::ReferenceNotString, 3, 6)
    );
    assert_eq!(
        ok("b = 5\na = \"${c}\"\nc = \"5\"").get_str("", "a"),
        Ok("5")
    );
}

#[test]
fn reference_cycles() {
    assert_eq!(err("a = \"${a}\""), (ErrorKind::ReferenceCycle, 1, 6));
    assert_eq!(
        err("a = \"${b}\"\nb = \"${a}\""),
        (ErrorKind::ReferenceCycle, 1, 6)
    );
    assert_eq!(
        err("a = \"x\"\n[s]\np = \"${s.q}\"\nq = \"${s.r}\"\nr = \"${s.p}\""),
        (ErrorKind::ReferenceCycle, 3, 6)
    );
    assert_eq!(
        err("a = \"${s.a}\"\n[s]\na = \"y${a}\""),
        (ErrorKind::ReferenceCycle, 1, 6)
    );
}

#[test]
fn only_references_on_a_cycle_are_cycle_errors() {
    assert_eq!(
        err("c = \"${a}\"\na = \"${b}\"\nb = \"${a}\""),
        (ErrorKind::ReferenceCycle, 2, 6)
    );
    let c = ok("a = \"${c}\"\nb = \"${c}${c}\"\nc = \"z\"\n");
    assert_eq!(c.get_str("", "b"), Ok("zz"));
}

#[test]
fn access_errors_missing_versus_wrong_type() {
    let c = ok("Key = 1\n[s]\nl = [1]\nb = true\nd = 1s\nt = x\n");
    assert_eq!(c.get_int("", "key"), Err(AccessError::Missing));
    assert_eq!(c.get_int("S", "l"), Err(AccessError::Missing));
    assert_eq!(c.get_str("nope", "a"), Err(AccessError::Missing));
    assert_eq!(c.get_list("s", "zz"), Err(AccessError::Missing));
    assert_eq!(c.get_bool("s", "zz"), Err(AccessError::Missing));
    assert_eq!(c.get_int("s", "l"), Err(AccessError::WrongType));
    assert_eq!(c.get_list("", "Key"), Err(AccessError::WrongType));
    assert_eq!(c.get_bool("s", "t"), Err(AccessError::WrongType));
    assert_eq!(c.get_duration("s", "b"), Err(AccessError::WrongType));
    assert_eq!(c.get_duration("s", "d"), Ok(Duration::from_secs(1)));
    assert_eq!(c.get_float("s", "l"), Err(AccessError::WrongType));
}

#[test]
fn columns_count_characters_not_bytes() {
    assert_eq!(err("a = \"é✓\" x"), (ErrorKind::TrailingGarbage, 1, 10));
    assert_eq!(err("a = \"é✓\n"), (ErrorKind::UnterminatedString, 1, 5));
    assert_eq!(
        err("x = \"日本語\"\n\t\"é\" = 1"),
        (ErrorKind::InvalidKey, 2, 2)
    );
}

#[test]
fn realistic_configuration() {
    let src = "\
# service config
name = \"edge\"   # the name
[server]
host = localhost
port = 8_080
timeout = 1m30s
tls = true
ratio = 0.75
[server.paths]
root = \"/srv/${name}\"
logs = \"${server.paths.root}/log\"
allow = [ \"${server.paths.logs}\", \"/tmp\",
          \"\\u{2603}\" ]
[empty]
";
    let c = ok(src);
    assert_eq!(c.sections(), vec!["", "server", "server.paths", "empty"]);
    assert_eq!(c.get_str("", "name"), Ok("edge"));
    assert_eq!(c.get_str("server", "host"), Ok("localhost"));
    assert_eq!(c.get_int("server", "port"), Ok(8080));
    assert_eq!(
        c.get_duration("server", "timeout"),
        Ok(Duration::from_secs(90))
    );
    assert_eq!(c.get_bool("server", "tls"), Ok(true));
    assert_eq!(c.get_float("server", "ratio"), Ok(0.75));
    assert_eq!(c.get_str("server.paths", "logs"), Ok("/srv/edge/log"));
    assert_eq!(
        c.get_list("server.paths", "allow"),
        Ok(&[s("/srv/edge/log"), s("/tmp"), s("☃")][..])
    );
    assert_eq!(c.keys("empty"), Some(vec![]));
}
