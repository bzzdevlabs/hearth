# Mini tasks

Eight small, self-checking tasks to compare models on real work: what they get right, and how long they take.

| Task | What the model does | Hidden checks |
|---|---|---|
| `bugfix` | fixes a small Python package so it matches its README (the visible tests cover part of it) | 50 |
| `logstat` | writes a command-line log analyser from a specification | 50 |
| `calc` | writes an expression parser and evaluator, no `eval` | 92 |
| `orders` | answers ten questions on messy CSV exports | 13 |
| `billing` | implements an invoicing function with a dozen interacting rules | 71 |
| `gokv` | writes a concurrent key-value store in Go (LRU, expiry, callbacks), tested under the race detector | 48 |
| `rustconf` | writes a configuration-language parser in Rust with typed access and exact error positions | 54 |
| `cfix` | finds and fixes eleven memory and logic bugs in a small C library, checked under sanitizers | 54 |

Each task folder holds `prompt.md` (what the model is told), `seed/` (the files it starts from), `check.py`
(the hidden checks, with `hidden/` test sources for the compiled languages; none of it goes into the work folder) and `reference/` (a solution that passes them all).

    scripts/minitasks/run_hearth.sh <runs folder> <label> <task> <model> [effort] [time limit s] [data dir]
    scripts/minitasks/summary.py <runs folder> [label ...]

`run_hearth.sh` copies the seed into `<runs folder>/<label>/<task>/work`, runs the prompt through `build/Hearth.app`
with that folder as working directory, then runs the checks. To score another agent, create the work folder with
`prepare.sh`, let the agent work there with the text of `prompt.md`, then run `tasks/<task>/check.py <work folder>`.

Keep the runs folder outside the repository, so that an agent exploring its surroundings does not find the checks.
One run says little: the same model on the same task took between 7 and 49 turns here. Repeat before concluding.
