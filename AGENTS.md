# Dalmatian Tools Context for AI Agents

## Project Overview

Dalmatian Tools is a Command Line Interface (CLI) toolkit designed to facilitate operations with the "Dalmatian" infrastructure platform. It is primarily a collection of Bash scripts that wrap AWS CLI, Terraform, and other utilities to manage cloud resources. The tools are organized by service (e.g., `aws`, `rds`, `s3`) and version (e.g., `v1`, `v2`).

## Key Technologies & Dependencies

- **Language:** primarily Bash, with some Python and Ruby.
- **Core Dependencies:** `awscli`, `jq`, `oath-toolkit`, `terraform` (via `tfenv`), `gnupg`.
- **Package Manager:** Homebrew (`Brewfile` present).
- **Testing:** `shellcheck` for static analysis and a `bats` suite under `test/`.

## Project Structure

- `bin/dalmatian`: The main entry point script. It handles argument parsing, authentication (MFA, Role Assumption), and dispatching to subcommands.
- `bin/<service>/<version>/<command>`: The actual executable scripts for specific tasks.
  - Example: `bin/rds/v1/list-instances`
- `lib/bash-functions/`: Reusable Bash functions sourced by the main script and subcommands.
- `bin/configure-commands/`: Scripts for configuration tasks (setup, update, login).
- `data/`: Data files, including templates and word lists.
- `support/`: Shell completion scripts (Bash/Zsh).
- `test.sh`: The test runner. `./test.sh` runs `shellcheck`, the `bats` suite, and docs checks; `./test.sh lint`, `./test.sh bats`, or `./test.sh docs` runs one of them; a path runs a single file.
- `test/`: `bats` tests (`commands/` per script, `lib/` per bash function, `cli/` for dispatch), fixtures in `test/fixtures/`, and PATH stubs in `test/stubs/` that fake `aws`, `terraform`, `fzf` and the CLI itself. `test/test_helper.bash` documents the stub and assertion helpers.

## Usage & Workflow

- **Invocation:** `dalmatian <subcommand> <command> [args]`
- **Versions:** Commands are versioned (`v1`, `v2`).
  - **Switching Versions:**
    - Check current version: `dalmatian version`
    - Switch to v2: `dalmatian version -v 2`
    - Switch to v1: `dalmatian version -v 1`
  - **v1 (Legacy):** Uses IAM User credentials + MFA.
  - **v2 (Modern):** Uses AWS IAM Identity Center (SSO).
- **Authentication (v1):**
  - `dalmatian login`: Sets up AWS credentials and MFA.
  - Credentials stored in `~/.config/dalmatian/credentials.json.enc`.
  - Handles AWS MFA automatically using `oathtool`.
- **Authentication & Setup (v2):**
  - `dalmatian setup -f setup.json`: Initial setup using a project configuration file.
  - `dalmatian aws login`: Authenticates via AWS SSO.
  - Per-installation config (`setup.json`, `dalmatian-sso.config`, Terraform backend vars, `.cache/`) lives in `~/.config/dalmatian/installations/<name>/`; Terraform working copies in `tmp/<name>/` under the checkout. `installations.json` at the config dir root records the default; `DALMATIAN_INSTALLATION` overrides it. `version.json` and `update-check.json` stay at the root.
  - `dalmatian installation list|use|remove` manages installations; `dalmatian setup -n <name>` creates or updates one.
  - `dalmatian terraform-dependencies initialise` checks the Terraform state bucket exists before `terraform init` and offers to create it (`-y` to skip the prompt).
- **Account Management (v2):**
  - `dalmatian aws account-init`: Onboard new AWS accounts (requires ID, region, name).
  - `dalmatian deploy account-bootstrap`: Apply baseline Terraform to accounts.

## Development & Contribution

- **Testing:** Run `./test.sh` before every commit; it must pass `shellcheck`, the full `bats` suite, and docs checks. Add or update a test under `test/commands/` for any script you change, stubbing AWS responses with fixtures rather than calling AWS.
- **Service containers are found by name, never by position.** A v2 service's application container is always named after the service, and its task may also carry sidecar containers. The AWS provider registers container definitions sorted by name, and `describe-tasks` gives no order guarantee, so a sidecar may be listed first. In commands that act on a service, select with `jq '.containers[]? | select(.name == $service_name)'` rather than `containers[0]` or `containerDefinitions[0]`; the `[]?` keeps jq from aborting under `set -e` when the array is missing, so the script can report the problem itself. Scheduled task definitions are the exception: the infrastructure Terraform builds them with exactly one container and no sidecars, so `run-scheduled-task` reading index 0 is correct.
- **Command scripts never build config or tmp paths.** `bin/dalmatian` runs `resolve_installation` and exports `CONFIG_SETUP_JSON_FILE`, `CONFIG_AWS_SSO_FILE`, `CONFIG_CACHE_DIR`, `CONFIG_TFVARS_DIR`, `TMP_DIR` and the rest already pointed at the selected installation. A script that hard-codes `$HOME/.config/dalmatian/...` or `$APP_ROOT/tmp/...` breaks installation isolation; read the exported variable instead. The one script that is also run by path, `bin/aws/v1/export-credentials`, calls `export_installation_config` itself when the dispatcher has not, so both routes resolve the same installation.
- **Adding Commands:** Create a new script in `bin/<service>/<version>/<command>` and ensure it is executable. New commands should generally be implemented for both `v1` and `v2` unless specific constraints apply.
- **Documentation Maintenance Contract:**
  - `docs/usage.md` is the v2-primary usage index, safety taxonomy, and quick-reference guide.
  - `docs/usage/<subcommand>.md` holds the detailed v2 command reference per subcommand (`configure.md` covers top-level configure commands).
  - `docs/usage-v1-legacy.md` is the v1 legacy appendix.
  - `./test.sh docs` runs Markdown lint, offline link and fragment checks, and `test/check_docs.py`. The CI `docs` job runs the same command.
  - The contract check verifies v2 command index entries, reference sections and safety classifications, plus v1 family-list entries. Symlink aliases may share a section if named in its heading; local custom commands are excluded. Its fixture tests are in `test/conventions/docs.bats`.
  - `-h` (`usage()`) in each command script is canonical for flags and syntax; read the command script itself for under-the-hood behavior, side effects, and safety notes.
  - Every documented command must include a safety classification (`Read-only`, `Sensitive`, `Potentially disruptive`, or `Destructive`). Document exit codes only where a script deliberately returns something other than `0`/`1` or deliberately returns `0` on a cancelled prompt; otherwise failures return the failing tool's exit code.
  - Whenever a command is added, removed, or has its flags/behavior changed, update the corresponding `docs/usage/<subcommand>.md` (or `docs/usage-v1-legacy.md` for v1) and update `docs/usage.md` index links if a new subcommand family is added.
- **Code Style:** Follow existing Bash patterns. Use `shellcheck` to ensure compliance.
  - Use `log_info -l "Message" -q "$QUIET_MODE"` for informational output, `log_msg -l "Message" -q "$QUIET_MODE"` for normal output, `warning "Message"` for warnings, and `err "Message"` for error messages (all from `lib/bash-functions/`). Avoid using direct `echo` for these purposes to maintain consistency and correctly support quiet mode.
- **Dependencies:** Manage via `Brewfile`.

## Key Commands

- `dalmatian -l`: List all available commands.
- **v1:**
  - `dalmatian login`: Authenticate (IAM User).
  - `dalmatian aws mfa`: Refresh MFA session.
- **v2:**
  - `dalmatian setup`: Join a project/setup config.
  - `dalmatian aws login`: Authenticate (SSO).
  - `dalmatian deploy list-accounts`: List managed accounts.
  - `dalmatian deploy account-bootstrap`: Reboot/Provision account infrastructure.

