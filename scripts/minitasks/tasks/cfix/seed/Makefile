CC ?= clang
CFLAGS = -std=c11 -Wall -Wextra -fsanitize=address,undefined -g -Iinclude
SRC = $(wildcard src/*.c)

test: build/test_basic
	ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 ./build/test_basic

build/test_basic: $(SRC) tests/test_basic.c $(wildcard include/*.h)
	mkdir -p build
	$(CC) $(CFLAGS) $(SRC) tests/test_basic.c -o $@

clean:
	rm -rf build

.PHONY: test clean
