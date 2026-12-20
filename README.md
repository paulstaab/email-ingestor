# Email Ingestor

A small Rust service that forwards original messages from a public IMAP inbox to a private mail server such as Stalwart using SMTP. It aims for at-least-once delivery: uncertain attempts are retried, and occasional duplicates are acceptable.

After final SMTP acceptance, the ingestor immediately moves the message to a configured upstream folder, normally the provider's Trash. Source-folder membership is the only durable processing state. No database or persistent volume is needed. Messages up to 250 MiB are streamed through bounded buffers without loading the complete message into memory. IMAP IDLE provides fast discovery when available, with polling and periodic reconciliation. Stalwart owns subsequent Sieve/spam processing; final mailbox verification is outside this project.

**Status:** the Rust runtime, deterministic tests, disposable TLS peer tests, Dockerfile, and CI/GHCR workflow definitions are implemented. This is a development build, not a validated release. Real IMAP/Stalwart interoperability, selected-provider conformance, container execution, and the 24h soak remain release gates; see [implementation status](docs/implementation.md). No published image is assumed.

## Development

Use the pinned Rust 1.100.1 toolchain (including rustfmt and Clippy). The devcontainer installs it automatically. Dependencies and the lockfile are pinned; update them together after checking compatibility.

For local development on Linux, [install mise](https://mise.jdx.dev/installing-mise.html) and have a system C compiler, linker, and OpenSSL 3 available. From the repository root, run:

```sh
mise trust
mise install
mise run check
mise run smoke
```

mise reads Rust and its components from `rust-toolchain.toml` and installs the Python and ripgrep versions in `mise.toml`. Use `mise exec --` to run any individual command below with those tools. The image checks also require Docker.

```sh
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked
python3 scripts/check_docs.py
cargo build --locked --release
python3 scripts/protocol_smoke.py --binary target/release/email-ingestor --large --thresholds
python3 scripts/protocol_smoke.py --binary target/release/email-ingestor --plaintext --large --thresholds
python3 scripts/protocol_smoke.py --binary target/release/email-ingestor --plaintext --smtp-host ::1
```

The Python harness requires Python 3 and OpenSSL. It creates temporary test certificates, runs disposable authenticated TLS or loopback SMTP peers (IMAP always TLS), independently checks raw-byte SHA-256 digests and acceptance, and inspects process exits and logs. No live mail credentials are used. Large fixtures are generated in bounded chunks. To check the non-root container with a read-only root:

```sh
docker build -t email-ingestor:local .
python3 scripts/protocol_smoke.py --image email-ingestor:local
python3 scripts/protocol_smoke.py --image email-ingestor:local --plaintext
```

CI checks branches and PRs without publishing. Main checks gate a separate job that builds, smoke-tests, and pushes the same local image. Configure branch protection and GHCR access separately. Publication does not deploy the service.

## Deployment

Run one instance per upstream account on the private server. V1 targets one provider validated before deployment; that provider must support native IMAP MOVE and password/app-password authentication. IMAP always uses validated implicit TLS, normally port 993. SMTP defaults to validated implicit TLS on port 465. Plaintext SMTP requires explicit loopback opt-in. Configure a private authenticated Stalwart listener that accepts the configured recipient and forwarded envelope senders, with its message-size limit at least as large as the ingestor limit.

1. Find the provider's actual Trash folder path, or choose another existing writable folder. The destination must differ from the source. The ingestor does not discover or create folders; the provider's policy controls destination retention.
2. Create a private environment file outside the repository, for example `/etc/email-ingestor.env`:

   ```dotenv
   INGESTOR_IMAP_HOST=imap.provider.example
   INGESTOR_IMAP_USERNAME=upstream-account
   INGESTOR_IMAP_PASSWORD=replace-with-provider-app-password
   INGESTOR_SMTP_HOST=stalwart.internal.example
   INGESTOR_SMTP_USERNAME=ingestor-account
   INGESTOR_SMTP_PASSWORD=replace-with-smtp-password
   INGESTOR_SMTP_RECIPIENT=local-user@example.internal
   INGESTOR_DESTINATION_FOLDER=Trash
   ```

   `Trash` is an example: use the exact folder path from your provider. For a private certificate authority, also set `INGESTOR_SMTP_CA_FILE` and mount its PEM file read-only.

3. Once the first image is published, run it on an existing private Docker network that reaches Stalwart (`mail` here):

   ```sh
   chmod 600 /etc/email-ingestor.env
   docker pull ghcr.io/paulstaab/email-ingestor:latest
   docker run -d --name email-ingestor --restart no \
     --network mail --read-only --cap-drop ALL --memory 512m \
     --env-file /etc/email-ingestor.env \
     ghcr.io/paulstaab/email-ingestor:latest
   ```

The container runs as non-root and exposes no ports. Optional secret/CA file variables require read-only mounts at their container paths. Use an image digest to pin a specific build; private GHCR packages require login. To update configuration or the image, stop/remove the old container before starting its replacement.

### Shared-pod loopback SMTP

When Stalwart and the ingestor share a rootless Podman pod network namespace, explicitly configure authenticated plaintext SMTP:

```dotenv
INGESTOR_SMTP_SECURITY=plaintext-loopback
INGESTOR_SMTP_HOST=127.0.0.1
INGESTOR_SMTP_PORT=1465
INGESTOR_SMTP_USERNAME=ingestor@mail.test
INGESTOR_SMTP_PASSWORD=replace-with-app-password
INGESTOR_SMTP_RECIPIENT=paul@mail.test
```

Keep the IMAP credentials and folder settings from the main example. Omit the SMTP CA variable entirely. Only literal IPv4 `127.0.0.0/8` and IPv6 `::1` are accepted; DNS names (including `localhost`), mapped IPv6, unspecified and non-loopback IPs are rejected before networking. Each connection uses the validated socket address without DNS and checks its peer before any SMTP exchange. EHLO and successful AUTH PLAIN are mandatory before MAIL FROM. This mode never negotiates STARTTLS or infers transport from a port. TLS mode never falls back to plaintext; IMAP remains TLS-only.

Bind the Stalwart listener to pod loopback and explicitly advertise/accept AUTH on that plaintext listener. Loopback traffic stays within the network namespace; every pod member can reach the listener, so retain SMTP credentials. This mode does not protect against a compromised host. Preserve local-recipient restrictions and the listener-specific external-envelope-sender exception.

After a tested latest image is published, record its revision and digest before removing ingestion certificate generation, SMTP certificate/CA mounts, the SMTP CA variable, and renewal instructions from the home-server integration. Retain the staged dry-run/deployment process and verify one disposable mailbox.org `Test` message reaches Stalwart and moves to `Test-Processed`. Do not enable production folders as part of this change.

### Loopback SMTP without authentication

For a listener that accepts unauthenticated local submissions, set:

```dotenv
INGESTOR_SMTP_SECURITY=plaintext-loopback-no-auth
INGESTOR_SMTP_HOST=127.0.0.1
INGESTOR_SMTP_PORT=25
```

Set the port to match the listener. Omit all SMTP username, password, credential-file and CA settings. The ingestor connects directly to `127.0.0.1`, checks that peer address on every connection and sends EHLO before MAIL FROM without issuing AUTH. Bind the listener to `127.0.0.1` in the same network namespace, and restrict it to the intended local recipients. Every process in that namespace can reach the listener.


## Configuration

All application options use environment variables. There is no application configuration file or CLI override; Docker's `--env-file` injects environment values. Existing source mail is processed on startup regardless of read status or custom flags.

| Variable | Default / meaning |
| --- | --- |
| `INGESTOR_IMAP_HOST` | Required provider hostname |
| `INGESTOR_IMAP_PORT` | `993`; implicit TLS only |
| `INGESTOR_IMAP_CA_FILE` | Optional mounted CA PEM path; otherwise public trust roots |
| `INGESTOR_IMAP_MAILBOX` | `INBOX`; source folder |
| `INGESTOR_IMAP_USERNAME` | Required upstream username, or its `_FILE` alternative |
| `INGESTOR_IMAP_PASSWORD` | Required password/app password, or its `_FILE` alternative |
| `INGESTOR_SMTP_SECURITY` | `implicit-tls` (default) or explicit `plaintext-loopback` or `plaintext-loopback-no-auth`; empty/unknown values rejected |
| `INGESTOR_SMTP_HOST` | Required SMTP hostname in TLS mode; literal loopback IP for `plaintext-loopback`; exactly `127.0.0.1` for `plaintext-loopback-no-auth` |
| `INGESTOR_SMTP_EHLO_NAME` | Optional fully qualified hostname sent in EHLO in every SMTP mode. Defaults to `email-ingestor.invalid`. |
| `INGESTOR_SMTP_PORT` | `465` in all modes; set the plaintext listener port explicitly |
| `INGESTOR_SMTP_CA_FILE` | Optional mounted CA PEM path for implicit TLS; otherwise public roots. Forbidden in plaintext mode, even empty |
| `INGESTOR_SMTP_USERNAME` | Required for authenticated SMTP, or use its `_FILE` alternative |
| `INGESTOR_SMTP_PASSWORD` | Required for authenticated SMTP, or use its `_FILE` alternative |
| `INGESTOR_SMTP_RECIPIENT` | Required single local envelope recipient |
| `INGESTOR_DESTINATION_FOLDER` | Required exact upstream destination path, normally actual Trash; must already exist |
| `INGESTOR_MAX_MESSAGE_BYTES` | `262144000` (250 MiB); limit counts raw RFC822 bytes including encoded attachments; larger messages stay upstream and cause failure exit |
| `INGESTOR_LOG_LEVEL` | `info`; allowed: `error`, `warn`, `info`, `debug`, `trace` |

For example, set `INGESTOR_SMTP_EHLO_NAME=ingestor.example.net`. Use a dotted ASCII hostname without a trailing dot. Empty values, whitespace, and control characters fail startup validation. The EHLO name affects only SMTP greetings. `INGESTOR_SMTP_HOST` still determines the connection destination and the TLS certificate identity, and the selected mode still controls AUTH.

Credential alternatives are `INGESTOR_IMAP_USERNAME_FILE`, `INGESTOR_IMAP_PASSWORD_FILE`, `INGESTOR_SMTP_USERNAME_FILE`, and `INGESTOR_SMTP_PASSWORD_FILE`. Set exactly one direct or file form per required credential. Files contain UTF-8; remove one final newline without trimming other characters. Unknown `INGESTOR_` variables, empty required values, invalid numbers/log levels, and conflicting credential forms fail validation before connecting. Ports are 1–65535; message size is a positive integer. Secrets never belong in source control or logs.

Streaming buffers, IDLE negotiation, timing, retry delays, queue bounds, and single-message concurrency are fixed implementation defaults, described in the [technology stack](design/tech-stack.md#3-fixed-operational-defaults).

## Failure behavior

Unrecoverable errors exit `1` immediately. Recoverable errors back off and exit `1` on the fifth consecutive failed attempt in the affected stream; there is no sixth attempt. Connection streaks are separate for IMAP and SMTP. Only successful connection setup resets its connection streak; only final SMTP acceptance resets the SMTP submission streak. Required IMAP fetch/move jobs have their own per-message/stage streaks. Unrelated successes cannot hide repeated failures. Normal shutdown exits `0`.

Invalid configuration/credentials/TLS trust, unavailable required folders or MOVE capability, permanent SMTP rejection, oversize/unsupported content, and observed disappearance of unaccepted source mail are fatal. The ingestor never moves unaccepted mail or hard-deletes anything. If a move fails after known acceptance, it retries the move in the running process; after a restart, source mail can be delivered again.

Monitor exit status and structured logs. The example leaves failures stopped and visible; an operator-managed restart/backoff policy can resume processing after recovery. Counters reset on restart. Eventual delivery depends on the source remaining available, the destination accepting mail, and restarting after failure. Returning a processed message to the source triggers another delivery.

## Development and releases

Use short-lived branches and reviewed PRs into protected `main`. Planned CI checks Rust formatting, Clippy, locked tests, protocol/container integration, and documentation/configuration consistency. Branch/PR image builds are smoke-tested without publishing.

After a successful merge and main validation, one main-only job builds, smoke-tests, and publishes that same image as `:latest` directly to [GitHub Container Registry](https://github.com/paulstaab/email-ingestor/pkgs/container/email-ingestor), with a recorded digest and OCI revision. A weekly schedule rebuilds `main` and refreshes `:latest` even when no merge occurs. Pull-request CI builds and smoke-tests the image only when `Dockerfile` changes; branch and PR jobs never publish. Host deployment remains operator-managed. Workflow definitions are present; validation on GitHub and the release gates remain outstanding; see the [workflow design](design/tech-stack.md#5-github-actions-and-branch-workflow).

See [architecture](design/architecture.md), [requirements](design/requirements.md), [acceptance test plan](design/test-cases.md), and [technology stack](design/tech-stack.md).
