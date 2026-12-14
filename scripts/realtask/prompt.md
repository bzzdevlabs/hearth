Build a small secure file-exchange web app in the current working folder.

Requirements:
1. Python 3 standard library only (no pip). One server file `server.py`, started with `python3 server.py`. It listens on 127.0.0.1 only, on the port given by the environment variable `PORT` (default 8765).
2. Authentication: every request under `/api/` must carry the header `Authorization: Bearer <token>`, where the token is the environment variable `EXCHANGE_TOKEN`. Missing or wrong token gives 401 with a JSON body. Compare tokens in constant time. The server must refuse to start (non-zero exit) when `EXCHANGE_TOKEN` is unset or shorter than 16 characters.
3. `POST /api/files` uploads a file: the request body is the raw file bytes and the header `X-Filename` is the original name. Maximum size 5 MB, larger gives 413. Files are stored in `./storage/` under a random unguessable id, never under the client-supplied name. Response: 201 with JSON `{"id", "name", "size", "sha256"}`.
4. `GET /api/files` returns a JSON list of those objects.
5. `GET /api/files/<id>` returns the file bytes with `Content-Disposition: attachment` (sanitised original name) and `X-Content-Type-Options: nosniff`.
6. `DELETE /api/files/<id>` deletes the file and returns 204.
7. `POST /api/files/<id>/share` returns 201 with JSON `{"url": "/d/<token>"}`. `GET /d/<token>` downloads the file without authentication, works exactly once (afterwards 404) and expires after 10 minutes.
8. Unknown ids and tokens give 404. Ids from the URL must be validated so that no path outside `./storage/` can ever be read or written.
9. `GET /` serves one HTML page (no external resources) where the user can enter the token, upload, list, download, delete and create share links. Send a `Content-Security-Policy` header with it.
10. Write `test_server.py` (unittest, standard library) that starts the server on a free port and tests the behaviour above. Run the tests and fix the code until they pass.
11. Write a short `README.md` explaining how to run it and the security choices.

Work step by step, check your work by actually running it, and finish with a short summary.
