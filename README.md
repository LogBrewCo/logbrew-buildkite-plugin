# LogBrew Buildkite Plugin

Send Buildkite step logs and failure issues to [LogBrew](https://logbrew.co) from a `post-command` hook. LogBrew starts with a generous free tier on the [pricing page](https://logbrew.co/en/pricing) and works with your applications, CI pipelines, and any AI agent.

## What this plugin sends

After each step command completes, the `post-command` hook posts a batch to `POST /v1/events` on your LogBrew API:

- On exit status `0` (when `capture-on` is `all`), it sends one structured `log` event with Buildkite pipeline, branch, commit, build ID, job ID, build URL, and exit status attributes.
- On a non-zero exit status, it sends an `error` `log` event and an `issue` event carrying error metadata and the Buildkite build URL so failures group in LogBrew.

By default, `fail-on-error` is `false`, so telemetry errors never break your Buildkite job.

## Setup

Create a project-scoped write-only ingest key (`lbw_ingest_...`) in LogBrew and expose it to your Buildkite agent as `LOGBREW_SERVER_API_KEY` through your Buildkite secrets manager. Do not pass a read-only key (`lbw_read_...`); the hook rejects read-only keys and never prints secret values to build logs.

See the [LogBrew Buildkite guide](https://docs.logbrew.co/guides/buildkite) for key setup and telemetry queries.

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
