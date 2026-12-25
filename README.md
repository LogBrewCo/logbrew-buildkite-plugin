# LogBrew Buildkite Plugin

Send Buildkite step logs and grouped failure issues to [LogBrew](https://logbrew.co) from a `post-command` hook. LogBrew is an observability platform for developers and AI coding agents, with a generous free tier and no card needed on the [pricing page](https://logbrew.co/en/pricing).

## What this plugin sends

After each step command completes, `hooks/post-command` posts a batch to `POST /v1/events` on your LogBrew API:

- On exit status `0` (when `capture-on` is `all`), it sends one `info` `log` event with deterministic ID `bk-<job_id>-log`.
- On a non-zero exit status, it sends an `error` `log` event and an `issue` event (`bk-<job_id>-issue`) with `exception.type` and `metadata.errorName` set to `BuildkiteCommandError`, grouped by `buildkite:<pipeline>:<label>`.

By default, `fail-on-error` is `false`, so telemetry errors never break your Buildkite job.

## Mapped Buildkite environment variables

`hooks/post-command` reads these standard Buildkite variables at runtime:

| Buildkite variable | LogBrew field or attribute | Notes |
| --- | --- | --- |
| `BUILDKITE_COMMAND_EXIT_STATUS` | `buildkite.exit_status` | Exit `0` sends an `info` log when `capture-on` is `all`; non-zero sends an `error` log and a `BuildkiteCommandError` issue. |
| `BUILDKITE_PIPELINE_SLUG` | `buildkite.pipeline` | Pipeline slug and prefix of `issueGroupingKey` (`buildkite:<pipeline>:<label>`). |
| `BUILDKITE_BRANCH` | `buildkite.branch` | Git branch name. |
| `BUILDKITE_COMMIT` | `buildkite.commit` and `context.resource.deployment.release` | Git commit SHA attached as the deployment release when non-empty and valid. |
| `BUILDKITE_BUILD_ID` | `buildkite.build_id` | Build UUID (fallback event ID source when `BUILDKITE_JOB_ID` is unset). |
| `BUILDKITE_JOB_ID` | `buildkite.job_id` | Job UUID used in `bk-<job_id>-log` and `bk-<job_id>-issue` event IDs. |
| `BUILDKITE_BUILD_URL` | `buildkite.build_url` | Direct link to the Buildkite build. |
| `BUILDKITE_LABEL` | `buildkite.label` | Step label used in log messages, issue titles, and `issueGroupingKey`. |

## Setup

Create a project-scoped write-only ingest key (`lbw_ingest_...`) in LogBrew and expose it to your Buildkite agent as `LOGBREW_SERVER_API_KEY` through Buildkite Secrets or an agent `environment` hook. Do not pass a read-only key (`lbw_read_...`); the hook rejects read-only keys locally and never prints secret values to build logs.

See the [LogBrew Buildkite guide](https://docs.logbrew.co/guides/buildkite) and [Verify setup](https://docs.logbrew.co/guides/verify-setup) for key setup and telemetry verification.

## Usage

Add the plugin to any step in `.buildkite/pipeline.yml`:

```yaml
steps:
  - label: "Run tests"
    command: "npm test"
    plugins:
      - LogBrewCo/logbrew#v1.0.1:
          service: "checkout-api"
```

Capture only failed steps with a custom environment and API key variable:

```yaml
steps:
  - label: "Deploy service"
    command: "./scripts/deploy.sh"
    plugins:
      - LogBrewCo/logbrew#v1.0.1:
          service: "checkout-api"
          environment: "staging"
          api-url: "https://api.logbrew.co"
          api-key-env: "LOGBREW_DEPLOY_INGEST_KEY"
          capture-on: "failure"
          fail-on-error: false
```

## Configuration

| Option | Type | Required | Default | Description |
| --- | --- | --- | --- | --- |
| `service` | string | yes | none | Logical service name attached to Buildkite events. |
| `environment` | string | no | `ci` | Deployment environment attached to events. |
| `api-url` | string | no | `https://api.logbrew.co` | Base URL of the LogBrew API. |
| `api-key-env` | string | no | `LOGBREW_SERVER_API_KEY` | Environment variable holding a LogBrew write-only ingest key (`lbw_ingest_...`). |
| `capture-on` | string | no | `all` | Send telemetry on `all` completed commands or only on `failure` (non-zero exit status). |
| `fail-on-error` | boolean | no | `false` | Fail the Buildkite job when telemetry upload fails. |

## Verify arrival

Check your connection and inspect Buildkite step logs and grouped `BuildkiteCommandError` issues with the [LogBrew CLI](https://docs.logbrew.co/guides/cli):

```bash
logbrew doctor --json
logbrew read logs --service checkout-api --environment ci --since 15m --json
logbrew read issues --service checkout-api --environment ci --since 15m --json
```

Read [Verify setup](https://docs.logbrew.co/guides/verify-setup) to confirm ingestion from CI or a read key. Any AI coding agent, including Claude Code, Codex, Cursor, Windsurf, Gemini CLI, and OpenCode, can inspect the same Buildkite logs and issues through the [LogBrew MCP server](https://docs.logbrew.co/guides/mcp) at `https://logbrew.co/mcp`.

## Companion Buildkite workflows

Combine this plugin with two additional Buildkite workflows documented in the [LogBrew Buildkite guide](https://docs.logbrew.co/guides/buildkite):

- Track completed deployment markers from a Buildkite deploy step with `logbrew deploy` using a project `artifact` key in `LOGBREW_TOKEN`.
- Export logs, traces, and metrics from Buildkite test runners or build tools over [OpenTelemetry OTLP/HTTP](https://docs.logbrew.co/guides/opentelemetry) to `https://api.logbrew.co/v1/logs`, `/v1/traces`, and `/v1/metrics` with `gzip` compression.

## Requirements

The Buildkite agent needs `bash` and `curl`. The hook uses `jq` when present and falls back to built-in JSON escaping when `jq` is absent.

## Development

Run the syntax check, ShellCheck, manifest validation, and loopback test suite:

```bash
bash -n hooks/post-command tests/test_post_command.sh
shellcheck -x hooks/post-command tests/test_post_command.sh
python3 tests/validate_plugin.py
bash tests/test_post_command.sh
```

## License

MIT. See [LICENSE](LICENSE).
