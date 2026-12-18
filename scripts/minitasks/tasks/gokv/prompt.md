Implement the package specified in `README.md` in the file `kv.go` (a stub with the exported signatures is there). Go standard library only, no network access: the machine is offline, so do not add dependencies.

`kv_example_test.go` holds a few examples from the specification; the package will be tested on many more cases that combine the rules (eviction order, expiry, callbacks, concurrency under the race detector), so read every rule in the README carefully, and do not edit the example tests.

Check your work by running `go build ./...`, `go vet ./...` and `go test ./...`. When you are done, reply with one or two sentences.
