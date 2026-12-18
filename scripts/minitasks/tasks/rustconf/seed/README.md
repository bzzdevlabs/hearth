# `conf` — a small configuration language

Implement the crate `conf` (edition 2021, standard library only, no dependencies) in `src/lib.rs`.
The public types and signatures in the stub must stay exactly as they are (you may add private items and fields).
Every rule below is part of the specification; the crate will be tested on many more inputs than the examples.

## 1. Text and positions

* The input is a `&str`. Every `\r\n` is first replaced by `\n`. After that, a `\r` that remains is ordinary whitespace.
* **Whitespace** means exactly: space, tab, `\r`. A newline is *not* whitespace.
* Lines are separated by `\n` and are numbered from 1. **Columns** are numbered from 1 and count Unicode scalar values (`char`s, not bytes) from the start of the line; leading whitespace counts.
* The position of the end of a line (or of the end of the input) is the column just after its last character.
* A **comment** starts with `#` and runs to the end of the line. Where `#` starts a comment is stated per construct below.
* An **identifier** is an ASCII letter or `_`, followed by any number of ASCII letters, digits, `_` or `-`. Non-ASCII characters are never part of identifiers.

## 2. Lines

The input is a sequence of lines, processed from the first to the last. On each line, leading whitespace is skipped, then:

1. Empty line, or the first character is `#`: ignored.
2. First character `[`: a **section header** (section 3).
3. Anything else: a **key line** (section 4). The line must start with an identifier, otherwise the error is `InvalidKey` at that first character.

Values are never allowed to continue on another line, except for lists (section 6), which may span lines.

## 3. Sections

* Header: `[` *name* `]` where *name* is one or more identifiers separated by single `.` characters, e.g. `[server.tls]`. No whitespace is allowed inside the brackets. After `]` only whitespace and an optional comment may follow.
* If, while reading the name, the next character is not what the grammar requires (the name is empty, an identifier is missing after a `.`, a character is neither an identifier character, `.` nor `]`, or the line ends), the error is `InvalidSection` at that offending character (or at the end-of-line position).
* Anything other than whitespace or a comment after `]` is `TrailingGarbage` at the first such character.
* A section name is just a string: `[a.b]` does **not** create a section `a`; there is no nesting. Sections `a` and `a.b` are unrelated.
* A section is declared at most once. A second header with the same name is `DuplicateSection`, reported at the `[` of the second header (after the whole header was read without other errors).
* The keys that appear before the first header belong to the **root section**, whose name is the empty string `""`. It cannot be declared by a header.
* A section header with no keys after it is valid: the section exists and has no keys.

## 4. Key lines

`key = value`:

* *key* is an identifier (no dots). Whitespace is allowed before and after `=`, none inside the key.
* After the key and optional whitespace, the next character must be `=`; otherwise `ExpectedEquals` at that character (or at the end-of-line position).
* After `=` and optional whitespace, if the line ends or a `#` follows, the error is `MissingValue`, reported at the `#` or at the end-of-line position.
* The value is then parsed (sections 5 to 8). After a quoted string or a list, only whitespace and an optional comment may follow the value on that line; anything else is `TrailingGarbage` at its first character (on the line where the string or list ends).
* Within one section a key may be defined only once, otherwise `DuplicateKey`, reported at the first character of the key of the second definition. A syntax error in the value of that line takes priority over `DuplicateKey`. The same key name in different sections is fine.
* The first error in file order is the one reported (the reference checks of section 8 only run when the whole file parsed without syntax errors).

## 5. Value kinds

A value is one of: string, integer, float, boolean, duration, list. The kind is decided by the text:

**Quoted string**: the value starts with `"`. It ends at the next unescaped `"`. Raw characters other than newline are taken literally (including `#`, `[`, `=`). Escapes:

| escape | meaning |
|---|---|
| `\n` `\t` `\"` `\\` | newline, tab, quote, backslash |
| `\$` | a literal `$` (never starts a reference) |
| `\u{X}` | the Unicode scalar value with 1 to 6 hex digits (either case) |

Any other escape is `InvalidEscape`, reported at the backslash. This includes: a backslash at the end of the line, `\r`, `\u` without `{`, empty `\u{}`, more than 6 digits, a non-hex character before `}`, a value that is a surrogate or above U+10FFFF. If the line ends (or the input ends) before the closing quote, the error is `UnterminatedString` at the opening quote. A string cannot span lines.

**Bare tokens** (everything that does not start with `"` or `[`). At the top level of a key line, the *token* is the rest of the line, up to a `#` that is preceded by whitespace (that `#` and everything after it is a comment), with trailing whitespace removed. A `#` that is not preceded by whitespace belongs to the token: in `a = x#y` the value is `x#y`. (Inside lists the rules differ, see section 6.) The token is classified in this order:

1. exactly `true` or `false` (lowercase only): boolean.
2. If the first character is an ASCII digit, `+`, `-` or `.`: it must be an integer, a float or a duration, tried in that order (below). If it is none of them: `InvalidValue` at the first character of the token. If it is a well-formed integer or duration whose value does not fit, `IntegerOverflow` at the first character of the token.
3. Otherwise it is a **bare string**: the token text itself, with internal whitespace kept (`a = hello  big world` gives `hello  big world`). It must not contain `"`, otherwise `InvalidValue` at the first character of the token. Bare strings have no escapes and no references: `\n` and `${x}` are literal text. Words like `True`, `inf`, `nan`, `yes` or `null` are bare strings.

**Integer**: optional sign `+` or `-`, then either decimal digits or `0x` followed by hex digits (the prefix is lowercase `0x` only; hex digits are of either case). `_` may be used as a separator, but only strictly between two digits of the same digit group: not first, not last, not doubled, not directly after `0x`. Leading zeros are allowed in decimal (`007` is 7); there is no octal or binary. The value must fit in `i64`; for hex the sign applies to the magnitude, so `0xFF` is 255, `-0xFF` is -255, `0xFFFFFFFFFFFFFFFF` overflows (it is **not** -1) and `-0x8000000000000000` is `i64::MIN`. `-9223372036854775808` is valid, `9223372036854775808` overflows. `-0` is 0.

**Float**: optional sign, decimal digits, then a fraction `.` digits and/or an exponent `e` or `E` with an optional sign and digits. At least one of the fraction and the exponent must be present (`1e3` and `1.0` are floats, `1` is an integer). Digits are required on both sides of the `.` (`1.` and `.5` are invalid). `_` separators follow the same rule as for integers in each digit group (integer part, fraction, exponent). Hex floats do not exist. A float whose value is not finite (`1e999`) is invalid (it is not a float, so `InvalidValue`).

**Duration**: one or more components `<digits><unit>` written without spaces, with unit `h`, `m`, `s` or `ms` (hours, minutes, seconds, milliseconds); digits are decimal, unsigned, without `_`. Units must be in strictly descending order `h` > `m` > `s` > `ms`, each at most once: `1h30m`, `2m`, `1s250ms` are valid; `30m1h`, `1m1m`, `1h30` are not (`InvalidValue`). Note `m` is minutes and `ms` is milliseconds (`5m` is 5 minutes). The total is computed in milliseconds as `u64`; if any component or the sum does not fit, `IntegerOverflow`. The value is a `std::time::Duration`. A duration with a leading sign is invalid. `0s` is valid.

A bare number-like text with a space inside (`10 s`) is not a number nor a duration: `InvalidValue`.

## 6. Lists

`[` elements separated by `,` `]`. Inside a list (the whole text between `[` and the matching `]`), newlines, whitespace and comments (`#` to the end of the line) may appear anywhere between tokens, so a list may span several lines. Elements:

* a quoted string (same rules and the same escapes and references as above), or
* a **list token**: the maximal run of characters that are none of: whitespace, newline, `,` `]` `[` `"` `#`. It must be `true`, `false`, an integer, a float or a duration (same grammar, same overflow rule: `IntegerOverflow` at the first character of the token). Bare strings are **not** allowed in lists: any other token is `InvalidValue` at its first character.
* Elements may have different kinds. Nested lists are not supported: a `[` where an element is expected is `InvalidValue` at that `[`.

Further rules:

* A trailing comma is allowed (`[1, 2,]`); the empty list `[]` is allowed; `[,]` is not.
* A `,` where an element is expected (`[,1]`, `[1,,2]`) is `InvalidValue` at that comma.
* After an element, the next token must be `,` or `]`; otherwise `InvalidList` at that character (`[1 2]` is `InvalidList` at the `2`).
* If the input ends before the matching `]`: `UnterminatedList`, reported at the opening `[` of the list. (This takes priority over a missing comma at the end of the input.)
* Elements that are strings can contain references, and the unterminated-string, escape and reference errors have the positions given elsewhere (the line and column of the real position, even on later lines).
* After the closing `]`, only whitespace and an optional comment may follow on that line (`TrailingGarbage` otherwise).

## 7. References

Inside a **quoted string** (top level or in a list), `${` *path* `}` is a reference, replaced after the whole file was parsed by the text of the referenced string value.

* *path* is one or more identifiers separated by `.`. The last identifier is the key and everything before the last `.` is the section name: `${server.tls.cert}` is key `cert` of section `server.tls`; `${name}` (no dot) is key `name` of the **root** section. No whitespace is allowed inside the braces.
* A `$` not followed by `{` is a literal `$`. A `${` that does not continue with a valid path and `}` (`${}`, `${a b}`, `${a.}`, `${abc` , `${a.b"`) is `InvalidReference` at the `$`.
* The expansion happens on the parsed text: an escaped dollar (`\$` or `\u{24}`) never starts a reference, so `"\${x}"` is the text `${x}`, and the text produced by a reference is not scanned again.
* The target must be a key whose value is a string (a bare string or a quoted string, after its own references were expanded; chains are fine). References are only allowed to keys, never to list elements.
* Checks run after the whole file parsed without syntax errors. Go through all the keys in file order (root keys first, then each section in order of declaration, keys in order of definition); in each value (list elements in order), go through the references from left to right; the first reference that fails any of the following checks, in this order, gives the error, reported at the `$` of that reference:
  1. `UnresolvedReference`: the section or the key does not exist.
  2. `ReferenceNotString`: the target exists but is an integer, float, boolean, duration or list.
  3. `ReferenceCycle`: the target string refers (directly or through other strings) back to the string that contains this reference; `a = "${a}"` is a cycle of length one.

## 8. The API

```rust
Config::parse(&str) -> Result<Config, ConfError>
```
`ConfError { kind: ErrorKind, line, column }` as described above.

Typed access: `get_str`, `get_int`, `get_float`, `get_bool`, `get_duration`, `get_list` take `(section, key)`. The root section is `""`. They return `Err(AccessError::Missing)` if the section or the key does not exist, and `Err(AccessError::WrongType)` if the key exists with another kind. Exact kinds, with one exception:

* `get_str` accepts strings only: a bare `5` is an integer, `"5"` is a string; `true` is a boolean.
* `get_int` accepts integers only (not floats).
* `get_float` accepts floats **and integers** (an integer is converted with `as f64`).
* `get_bool`, `get_duration`: only booleans / durations.
* `get_list` returns the elements as `&[Value]`; the elements keep their own kind (`Value::Int(1)` stays an integer in a list, strings have their references expanded).
* Sections and keys are compared exactly (case-sensitive).

`sections()` returns the names of the sections in **order of declaration** (the order of the headers in the text, not sorted). The root section `""` comes first, and only if at least one key appeared before the first header. Declared sections with no keys are included.

`keys(section)` returns `Some(keys in order of definition)`, or `None` if that section does not exist. `keys("")` is `Some(vec![])` when the root has no keys (the root always exists for `keys`).

## 9. Examples

```
# comment
name = demo                      # bare string "demo"
title = "Hello, \"world\"\n"     # quoted, escapes
[server.tls]
port = 0x1F_90                   # integer 8080
timeout = 1h30m                  # duration of 5400 s
ratio = -1_0.5e1                 # float -105.0
paths = [ "a", "${name}-b",      # a list may span lines
          3 ]
```
