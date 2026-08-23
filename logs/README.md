# Local logs

`run.sh`, `test-boot.sh` and `gdb.sh` write local diagnostics here.
Generated logs, traces and frame captures are intentionally ignored by Git.

The default runtime can also save the first meaningful guest frame as a PPM
capture for bring-up diagnostics.

When sharing a bug report, include only the smallest relevant sanitized log.
Do not commit extracted game data or large local captures.
