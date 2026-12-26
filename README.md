# CircuitTwin tests (GitHub Action)

Runs your firmware test suites and fault matrices on CircuitTwin boards on every push or pull request, and fails the job when a case does not pass. The action downloads the `ct` command line tool and checks it before use, runs the tests on the CircuitTwin server or on the runner itself, writes a job summary, annotates the cases that did not pass, uploads the reports, and can post one review on the pull request.

It runs on these runners:

| Runner | Notes |
|---|---|
| Linux, x86-64 and arm64 | glibc 2.17 or newer. Alpine and other musl systems are not supported. |
| macOS 13 or newer, Apple silicon and Intel | |
| Windows, x86-64 | The steps run in Git Bash, which GitHub-hosted runners include. `ct.exe` is not code-signed yet; the action checks its SHA-256. |

## Example

```yaml
name: CircuitTwin tests
on:
  push:
    branches: [main] # gives pull requests something to compare with
  pull_request:

permissions:
  contents: read
  pull-requests: write # only for comment-on-pr

jobs:
  circuittwin:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@v7

      - name: Build firmware
        run: make firmware # writes build/firmware.elf

      - uses: CircuitTwin/action@v1
        with:
          suite: ct/suite.yaml
          token: ${{ secrets.CIRCUITTWIN_TOKEN }}
          comment-on-pr: 'true'
```

A workflow to copy is in [`examples/github-workflow.yml`](https://github.com/CircuitTwin/action/blob/v1/examples/github-workflow.yml), and a sample suite in [`examples/ct/suite.yaml`](https://github.com/CircuitTwin/action/blob/v1/examples/ct/suite.yaml).

## The access token

Create a CircuitTwin access token (`ctk_...`) with the scopes `runs` and `suites` in the CircuitTwin organization whose boards the suite uses. For `run-mode: local`, add the scope `twins`. Store it as the repository secret `CIRCUITTWIN_TOKEN` (Settings, Secrets and variables, Actions). The action masks it and passes it to `ct` in the environment, never on a command line.

Pull requests from forks get no secrets, so the action skips them with a notice (see `skip-forks`).

## Where the tests run

- **On the server** (`run-mode: cloud`, and the default when there is a token): the firmware is uploaded and every case runs on the CircuitTwin server. Suites and matrices name boards of the token's organization by their id. These runs use the organization's weekly credits.
- **On the runner** (`run-mode: local`): `ct` simulates on the runner itself and uses no credits. Suites and matrices name a built-in board (`ct board list` shows them) or a board file in the repository; `ct cloud board get BOARD --out BOARD.board.json` writes one of your boards to a file. This mode needs either the token, with which `ct` also fetches the chip models it is missing, or an offline licence.

Team and Enterprise organizations can work without reaching the server, with a signed offline licence and a bundle of the chip models their boards need (`ct catalog bundle` writes it):

```yaml
      - uses: CircuitTwin/action@v1
        with:
          suite: ct/suite.yaml
          run-mode: local
          offline-licence: ${{ secrets.CT_OFFLINE_LICENCE }}
          catalog-bundle: ct/offline.ctbundle
```

## Inputs

| Input | Default | Meaning |
|---|---|---|
| `suite` | | Suite file to run, or several, one per line. Firmware paths in a suite are relative to the suite file. Give `suite`, `matrix` or both. |
| `matrix` | | Test matrix or fault matrix file (`ct.test-matrix/1`), or several, one per line. |
| `token` | | CircuitTwin access token. Pass a secret. |
| `run-mode` | `auto` | `auto`: on the server when `token` is set, else on the runner when there is an offline licence. `cloud` or `local` choose one. |
| `offline-licence` | | Path of a `licence.json`, or its content from a secret. |
| `catalog-bundle` | | Path of a `.ctbundle` file with chip models, installed before a local run. |
| `catalog-bundle-sha256` | | The digest `ct catalog bundle` printed for that bundle. Any other bundle is refused. |
| `server` | `https://app.circuittwin.ai` | Server address. HTTP is accepted only for a loopback address. |
| `ct-release` | newest | Release of `ct` to install, for example `0.1.0-8dd594106316`. Empty installs the newest one. |
| `ct-version` | | Version `ct --version` must report. |
| `ct-url` | | Address of a pinned `ct` archive (`.tar.gz`, `.zip`) or binary, instead of an official release. |
| `ct-sha256` | | SHA-256 of the download. Required with `ct-url`; checked before anything is unpacked. |
| `ct-path` | | Use this `ct` that is already on the runner. |
| `cosign-public-key` | | Release public key (PEM text). When set, the download must also verify against its signature. See [Pinning `ct`](#pinning-ct). |
| `ct-signature-url` | `ct-url` + `.sigstore.json` | Address of the signature bundle. |
| `allow-insecure-http` | `false` | Allow an `http` address in `ct-url` (a private mirror). The SHA-256 is still checked. |
| `cache` | `true` | Keep chip models and local matrix results between workflow runs. |
| `timeout-seconds` | `1800` | How long to wait for each suite or matrix on the server. After that its queued cases are cancelled and the job fails. |
| `comment-on-pr` | `false` | Post one review on the pull request with the report. Needs `pull-requests: write`. |
| `github-token` | `github.token` | Used only for that review. |
| `baseline` | `auto` | What to compare a suite with. `auto`: on a pull request, the newest completed suite on its base branch. `none`: nothing. Or a suite id or `latest-on-ref:REF`. With `run-mode: local`, the path of a `report.json` from an earlier run, also for a matrix. |
| `ref` | | Git ref recorded on each suite. Empty uses the ref of the workflow run. |
| `skip-forks` | `true` | Skip pull requests from forks instead of failing on the missing token. |
| `results-dir` | `circuittwin-results` | Where the results are written. |
| `vcd-dir` | | Directory of `*.vcd` waveforms to upload with the results. |
| `upload-artifacts` | `true` | Upload the results as a workflow artifact. |
| `artifact-name` | `circuittwin-test-results` | Name of that artifact. |
| `upload-sarif` | `false` | Send the failures of a matrix to GitHub code scanning. Needs `security-events: write`. |
| `unmodelled-policy` | | `allow` or `behavioural` list the register accesses the chip model does not cover (top 10). `strict` also fails the job when there are any. |
| `coverage-format` | | `lcov` or `cobertura`: export the coverage of each matrix and show the line percentage. The matrix file needs `coverage: true`, and the firmware must be built with `-g`. |

## Outputs

| Output | Meaning |
|---|---|
| `result` | `passed`, `failed`, `error` (the tests could not run) or `skipped` (a pull request from a fork). |
| `exit-code` | `0` every case passed, `1` a case did not pass or regressed, `2` invalid suite, input or token, `3` service error or timeout. |
| `results-dir` | The results directory. |
| `suite-url` | Link to the last suite in the CircuitTwin app. |
| `sarif-file` | Path of the `report.sarif` of a matrix, if one ran. |
| `vcd-count` | Number of waveform files collected. |
| `coverage-percent` | Line coverage, when `coverage-format` is set. |
| `unmodelled-accesses` | Number of different register accesses the chip model does not cover. |
| `regressions` | Cases that passed in the baseline and do not pass now. |

## What it writes

Each suite or matrix gets its own folder, `circuittwin-results/N-NAME/`:

- `junit.xml`, `report.json` and `summary.md`;
- for a suite, `result.json`, which holds the link to the app;
- for a matrix, also `report.sarif` and `evidence.json`.

`circuittwin-results/summary.md` joins all summaries, and the same text is the job summary. Each suite case that did not pass becomes an annotation on its line in the suite file, at most 10 per job.

## Pull request review

With `comment-on-pr: 'true'`, every run posts one review with the report and replaces the one from the run before. The review only comments: it never approves and never blocks the pull request.

`baseline: auto` compares a pull request with the newest completed suite on its base branch, so run the workflow on pushes to that branch too. The report then lists regressions with a link that compares the two runs, and the job fails on a regression. When the base branch has no completed suite yet, the suite runs without a comparison and the report says so.

## Test matrices

A matrix runs every combination of firmware versions, boards, fault sets and seeds, and groups the failures by cause. `examples/ct` has a [sample](https://github.com/CircuitTwin/action/blob/v1/examples/ct/power-monitor.matrix.yaml).

```yaml
      - uses: CircuitTwin/action@v1
        with:
          matrix: ct/power-monitor.matrix.yaml
          token: ${{ secrets.CIRCUITTWIN_TOKEN }}
          upload-sarif: 'true' # needs security-events: write
```

## Pinning `ct`

By default the action reads the newest release from `https://circuittwindownloads.blob.core.windows.net/cli/latest/manifest.json`, downloads the package for the runner, and checks its SHA-256 before unpacking it. To keep every run on the same version, set `ct-release`.

To check the release signature as well, set `cosign-public-key` to the CircuitTwin release key, which is in [`self-test.yml`](https://github.com/CircuitTwin/action/blob/v1/.github/workflows/self-test.yml). On Linux x86-64 the action downloads cosign 3.1.3 for this and checks its digest; on other runners, install cosign first.
