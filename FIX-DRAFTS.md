# High finding fix drafts

Audited commit from `.audit-commit` — `2fb96c8`. The delivered directory has no usable Git metadata. Line counts show additions and deletions against the originals in `.pristine/`.

| Finding | Fix status | Files touched | Lines changed | Risk |
|---|---|---|---:|---|
| 1. Installer source | DONE | `install.sh` | +4 / −1 | LOW |
| 2. Tracked bootstrap controls | DONE | `skills/orka/scripts/init.sh` | +3 / −0 | LOW |
| 3. Worker host permissions | NOT ATTEMPTED — audit outcome PARTLY | None | 0 | HIGH |
| 4. Slot file execution and disclosure | DONE | `skills/orka/scripts/run.sh`, `skills/orka/SKILL.md` | +12 / −4 | MED |
| 5. Pruning ignored data | DONE | `skills/orka/scripts/prune.sh`, `tests/smoke.sh` | +13 / −30 | LOW |

1. File-based installs resolve the skill relative to the installer script. With Bash reading stdin, the installer clones the configured upstream. The regression exercises a local upstream. Release pinning was outside the reproduced issue.
2. Bootstrap checks the Git index before reading or writing project control files. Any tracked entry at or below `.orka` stops initialization. Existing untracked custom adapters retain their update behavior.
3. The audit confirmed unrestricted adapter arguments but classified effective host access as unverified. The source assertion still fails.
4. The runner reads slot assignments as data. CLI workers inherit the validated port and database fields, and native preparation writes the same fields into the prompt. Comments, unknown keys and invalid values are ignored. This narrows compatibility for projects using custom slot variables.
5. The existing Git cleanliness check now includes ignored and untracked files before permitting removal. The smoke fixture previously required deletion of an ignored `.env`. It now checks that both ignored files survive and separately checks that prune still removes a clean merged worktree and its branch.

## Local verification

| Command | Result |
|---|---|
| `bash tests/review-high.sh N`, separately for N = 1, 2, 4, 5 | Each exited 1 before edits and 0 afterward. The baseline respectively installed the caller fixture, enabled the tracked adapter, exposed the slot comment and lost the ignored sentinel. |
| `bash tests/review-high.sh 3` | Exit 1, as recorded in the audit. The three adapter flags remain present. |
| `for f in skills/orka/scripts/*.sh skills/orka/scripts/orka skills/orka/scripts/workers/*.sh install.sh tests/*.sh tests/workers/*.sh; do bash -n "$f" || exit; done` | Passed Bash syntax checks. |
| `GIT_ALLOW_PROTOCOL=file bash tests/smoke.sh` | Exit 0. All smoke checks passed on Linux. |
| `shellcheck -S warning skills/orka/scripts/*.sh skills/orka/scripts/orka skills/orka/scripts/workers/*.sh install.sh tests/*.sh tests/workers/*.sh` | Unavailable locally (exit 127). |

This Bash project defines no separate build or typecheck. Local tests use disposable Git repositories and a fake worker or native preparation.
