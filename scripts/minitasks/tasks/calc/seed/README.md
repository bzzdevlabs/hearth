# calc

`calc.evaluate(expression, variables=None)` evaluates an arithmetic / logic expression given as a string and returns
an `int`, a `float` or a `bool`. `variables` is an optional dict of names to values.

## Values

- Integers (`42`) are Python `int`s of any size. Numbers with a fraction or an exponent (`3.14`, `.5`, `2.`, `1e3`,
  `2.5E-3`) are `float`s.
- `true` and `false` are the booleans.
- A name (`[A-Za-z_][A-Za-z0-9_]*`) is looked up in `variables`; `pi` and `e` are predefined constants that
  `variables` may override.

## Operators, from lowest to highest precedence

| Level | Operators | Notes |
|---|---|---|
| 1 | `or` | short-circuits; the result is always a `bool` |
| 2 | `and` | short-circuits; the result is always a `bool` |
| 3 | `not` | prefix; the result is a `bool` |
| 4 | `==` `!=` `<` `<=` `>` `>=` | can be chained as in Python: `1 < x < 10` means `1 < x and x < 10` |
| 5 | `+` `-` | left associative |
| 6 | `*` `/` `//` `%` | left associative |
| 7 | unary `-` and `+` | |
| 8 | `**` | right associative; binds tighter than a unary minus on its left (`-2 ** 2` is `-4`), and its right operand may start with a unary minus (`2 ** -1` is `0.5`) |

Parentheses group. Arithmetic follows Python: `int` operations give an `int`, `/` always gives a `float`,
`//` and `%` round toward negative infinity (`-7 // 2` is `-4`, `-7 % 3` is `2`).
In `and`, `or`, `not` and `if`, a value is false when it is `false` or equal to zero, true otherwise.

## Functions

| Call | Result |
|---|---|
| `min(a, b, ...)`, `max(a, b, ...)` | one or more arguments |
| `abs(x)` | |
| `round(x)` | nearest `int` (Python's `round`) |
| `round(x, n)` | `x` rounded to `n` decimals |
| `sqrt(x)` | `float` |
| `if(cond, a, b)` | `a` when `cond` is true, else `b`; only the chosen branch is evaluated |

## Errors

All errors derive from `calc.CalcError`:

- `CalcSyntaxError`: the expression is not well formed (empty input, unexpected character, missing operand or
  parenthesis, text left over after a complete expression such as `1 2`).
- `CalcNameError`: unknown variable or unknown function.
- `CalcArgumentError`: a known function called with the wrong number of arguments.
- `CalcMathError`: division or modulo by zero, `sqrt` of a negative number, or a result that is not a real number
  (for example `(-8) ** 0.5`).

No expression may run arbitrary code: `__import__('os')` must raise a `CalcError`.
