The C library in this folder (`src/` and `include/`: `ringbuf`, `strbuf` and `hashmap`) has bugs. `README.md` specifies how every function must behave; the tests in `tests/` cover only part of that specification, and some of them fail right now.

Fix the code in `src/` so that it behaves exactly as `README.md` specifies. Do not modify anything in `tests/`, do not change `README.md` and do not change the function signatures in the public headers. Standard library only; the code must keep compiling without warnings.

Run the tests with `make test` and check the parts of the specification the tests do not cover (wrap-around, growth, edge cases, ownership, `NULL` and zero-length input). When you are done, reply with a short list of the bugs you fixed.
