# Google Antigravity worker

No third-party worker plug-in, API key forwarding, private endpoint discovery or permission bypass. The two run modes are deliberately different:

| | CLI (`agy`) | Existing Antigravity App conversation |
|---|---|---|
| Provider entry point | Official authenticated `agy` CLI on PATH | Official `agentapi send-message` in an approved one-shot App sidecar |
| Completion | Parse final SUCCESS + nonempty response; verify requested conversation | Delivery is **not** task completion; observe the response independently and finish the pending attempt |
| Workspace | Starts in the linked worktree; a resumed chat is plan-mode only | Read-only handoff. An existing chat does not move to the new worktree or acquire a new sandbox |
| Model | Exact local `agy models` ID and supported effort; no silent retry with another model | Inherits the chat by default. Optional model override uses official `--as-user --model=<ID>` **only** with explicit `asUser: true`; there is no separate documented effort option |
| Screen needed | None after local CLI authentication | UI/native approval to enable a sidecar and, in this implementation, to observe the agent's actual answer |

Requires Python 3.9+ alongside Orka's normal dependencies. Both routes are opt-in. The adapter never changes global model, approvals, plans, credentials, or other projects. It does not install `agy`, create an App conversation, automatically map similarly named conversations, or assume CLI and App share conversation IDs. A worktree is not an access boundary; use OS isolation for untrusted work. Check the actual platform sandbox in the CLI; `--sandbox` is not a substitute for OS isolation.

## 1. Headless CLI

Add an `agy` role in your private project `.orka/orka.json`. Use names **from the authenticated account's `agy models`**, not guessed product labels. `effort` accepts `low|medium|high|xhigh|max` subject to the selected model. For a fixed model/effort use `budget: 0`. Set `autoMerge: false` for review. The adapter does not weaken permission defaults.

```json
{"team":{"review":{"cli":"agy","model":"","effort":""}},"budget":0,"autoMerge":false,
 "antigravity":{"transport":"cli","conversation":"<known CLI conversation UUID>"}}
```

For **explicitly requested new** CLI conversations, omit `conversation` and set `allowNew: true`; each card starts a fresh agent in its linked worktree. No implicit `--continue` (that might resume an unrelated project). A completed run writes `agy-conversation.json` so an operator can deliberately pin it. With a pinned conversation the run always uses plan mode; do not treat a planning response as implemented code. Under this adapter Orka never automatically retries a rejected `agy` model on a different model. Explicit provider model/effort selection is validated by the provider; verify the CLI login and quota before using.

## 2. Existing desktop conversation

1. Visually match the actual existing project conversation and its UUID in the Antigravity App; never guess from a title. Keep it only in private project configuration.
2. Add a role with an empty model/effort. Set `"antigravity":{"transport":"desktop","conversation":"<existing App UUID>","readOnly":true}`. Keep parallelism at one per conversation. The App's own permission preset remains in force; only send trusted, read-only cards in this route. If you specifically need a model and accept posting as the user, set a verified exact model ID on the role and `"asUser":true` in `antigravity`. The App must support those switches. A non-empty desktop effort is rejected rather than silently ignored.
3. `.orka/bin/orka run <card> <role>` creates a locked, **pending** native attempt and prints the full attempt directory. Review the entire generated `prompt.md` for privacy, scope, and target first.
4. Inside a native, user-reviewed one-shot Google sidecar (restart policy `never`, no extra workspace/tool grants), invoke `python3 -I <trusted-absolute-path-to-agy.py> desktop-send <absolute-attempt-dir> --conversation <visually-confirmed-id>`. On Windows add `--language-server <absolute-installed-Google-language_server.exe>`; never pass shell/batch wrappers or values taken from project text. Use a user-controlled copy outside an untrusted checkout as the sidecar program. Do not modify native app settings to skip consent, recover tokens, guess the language-server address or poll the desktop's private API. Deliver only once. There is no permanent service, automatic outside sharing or busy-polling in the adapter.
5. A successful delivery writes `agy-delivery.json`, **not** `report.txt`. Open that exact chat, verify its actual answer, then pipe the observed reply into `python3 -I <trusted-agy.py> record-observed <absolute-attempt-dir> --conversation <verified-id>`. This records an **operator observation**, not a signed provider response. Verify acceptance independently. Then run `.orka/bin/orka finish <card>`. A missing observed result must not count as success. Use `finish <card> --abandon` on irrecoverable failure. If a delivery times out/is interrupted, the exclusive claim blocks duplicates; inspect the chat rather than blindly resending.
6. Keep real chat IDs, receipts and transcripts out of shared commits and PRs. No automatic merges.

Docs: [headless CLI](https://antigravity.google/docs/cli/headless/), [CLI flags](https://antigravity.google/docs/cli/reference/), [App sidecars](https://antigravity.google/docs/sidecars/).


## Platform and verification

The adapter has offline Python contract tests and native Windows App delivery/observed-response verification. Full Orka runner integration on Windows is not verified: its upstream Bash runner requires jq, GNU timeout and POSIX symlink semantics. Do not treat Git Bash alone as sufficient. The official standalone CLI also needs local installation and sign-in before a real CLI smoke test. A reviewed native sidecar is required on the App route; it is not headless CLI completion. Keep the original permission-bypassing adapters out of the installation. This contribution does not change them.
