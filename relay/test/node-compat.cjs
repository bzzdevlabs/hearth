// Test-only shim: lets wrangler (which wants Node >= 22.19) start on Node 23.0–23.7, whose zlib has
// no zstd. Only zstd-encoded HTTP responses would fail, and nothing in these tests uses them.
// Loaded with `node --require ./test/node-compat.cjs` by test/run.mjs when the Node version needs it.
const zlib = require("node:zlib");
if (typeof zlib.createZstdDecompress !== "function") {
  zlib.createZstdDecompress = function () {
    throw new Error("zstd is not available in this Node version");
  };
  zlib.createZstdCompress = zlib.createZstdDecompress;
}
