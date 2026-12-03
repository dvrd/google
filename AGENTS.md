# Developing google

Install go-task. Build `dvrd/Odin` at the commit in `ODIN_COMMIT` (`54322e177b44c492ea86fecbbcff124e9d45e286`) and pass it as `ODIN`. Put the `src` trees of the pinned `async` and `surf` releases on `WEBTOOLS_SHARED` (default `~/dev/oss/Odin/shared`) as directories named `async` and `surf`.

`task check` is the gate. It runs `build`, `test:tasks`, `test`, `consumer`, and `qualify:cli`. `task version` prints the current version, the pending commits, and the version a release would publish. `task qualify --live` is the only command that calls Google. It is not part of `task check`.

`ODIN`, `WEBTOOLS_SHARED`, and `GOOGLE_TASK_TIMEOUT_SCALE` are the environment variables. They are not secrets. There is no `.env` file.

Do not tag by hand. `docs/releases.md` describes the merge from `develop` into `main`.
