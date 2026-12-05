Shell commands highlight embedded jq, SQL, awk and Nix programs

Shell tool calls highlight inline filters passed to `jq` and supported `gh --jq` commands, SQL passed to `sqlite3`, `psql`, `mysql`, `mariadb` and `duckdb`, programs passed to `awk` and `gawk`, and expressions passed to `nix --expr`, `nix eval --apply` and `nix-instantiate -E`. SQL sent through a heredoc appears as a highlighted SQL block when the database client reads its program from stdin.

Interpreter commands such as `python3 -c`, `node -e` and `perl -e` can also highlight programs with recognized extra flags or script arguments. Unknown options leave the command in ordinary shell highlighting instead of guessing where the embedded program starts.
