# `dalmatian cognito`

Commands for inspecting Cognito user pools and clients, adding individual users, and exporting/importing Cognito users.

---

## `dalmatian cognito list-pools`

**Safety:** Read-only

Lists Cognito user pools for an infrastructure environment as JSON (ID, ARN, deletion protection, tier, estimated user count).

### Syntax

```bash
dalmatian cognito list-pools -i <infrastructure> -e <environment> [-h]
```

### Exit states

- `0` — JSON printed.
- Non-zero — Missing `-i`/`-e`, `-h`, or Cognito API failure.

---

## `dalmatian cognito show-client`

**Safety:** Read-only (redacted by default) / Sensitive (when `-s` is passed)

Displays details for a Cognito user pool app client.

### Syntax

```bash
dalmatian cognito show-client -i <infrastructure> -e <environment> -p <pool> -c <client> [-s] [-h]
```

### Required options

- `-i <infrastructure>` — Infrastructure name.
- `-e <environment>` — Environment name.
- `-p <pool>` — Pool name (as defined in `infrastructure_cognito_user_pools`).
- `-c <client>` — Client name (as defined under the pool's clients).

### Optional options

- `-s` — Show the client secret (redacted by default).

### Exit states

- `0` — Client details printed.
- Non-zero — Missing `-i`/`-e`/`-p`/`-c`, `-h`, pool or client not found, or Cognito API failure.

---

## `dalmatian cognito add-user`

**Safety:** Potentially disruptive / Sensitive (handles a password; `-G` prints one)

Creates a single user with a verified email and no invitation email, and optionally adds it to groups. By default the password is temporary: the user is left in `FORCE_CHANGE_PASSWORD` and must set their own password at first sign-in, before the pool's temporary password validity (7 days on Dalmatian pools) runs out. Use it for operator-provisioned pools such as staff pools, where nothing sends invitations. Pass `-P` only for an application that cannot handle Cognito's `NEW_PASSWORD_REQUIRED` challenge.

### Syntax

```bash
dalmatian cognito add-user -i <infrastructure> -e <environment> -p <pool> -u <email> [-g <group>]... [-G] [-P] [-h]
```

### Required options

- `-i <infrastructure>`, `-e <environment>`, `-p <pool>`
- `-u <email>` — Email address of the new user. Pools use email as the username.

### Optional options

- `-g <group>` — Add the user to this group. Repeat for more than one. Every group is checked to exist before the user is created.
- `-G` — Generate a password (three hyphen-joined groups of eight letters and digits) and print it once on stdout.
- `-P` — Make the password permanent instead of temporary. The operator then knows the user's ongoing password, so prefer the default wherever the application supports first-sign-in password changes.

Without `-G`, the password is prompted for twice on a terminal, or read from the first line of stdin otherwise.

### Safety notes

- **The password never appears in process arguments.** It is passed to the AWS CLI in a `--cli-input-json` file created with mode `0600` in a private temporary directory and removed on exit.
- **The pool's password policy is enforced on create.** The password goes to `admin-create-user` as the temporary password, so one that breaks the policy fails before any user exists, including with `-P`.
- **A failure after create leaves a user behind.** With `-P`, if `admin-set-user-password` fails, the user exists in `FORCE_CHANGE_PASSWORD` and the command says so. If a group addition fails, the user exists without that group (or any after it) and the command names the group. Fix the user by hand or delete it before re-running, since a re-run fails on the existing username.
- **With `-G`, the password is printed to your terminal** as soon as the user is created, so it is still shown if a later step fails. Pass it on through a secure channel and clear your scrollback.

### Exit states

- `0` — User created (with a temporary password, or a permanent one with `-P`) and added to every requested group.
- Non-zero — Missing required flags, `-h`, empty password, mismatched confirmation, pool or group not found, username already exists, password rejected by the pool policy, or Cognito API failure.

---

## `dalmatian cognito export-users`

**Safety:** Sensitive (writes user PII to local CSV)

Exports users from a Cognito user pool into a CSV in Cognito's user-import format. The export is lossy: `cognito:username` is written as the email address, `cognito:mfa_enabled` is forced to `FALSE`, `email_verified` to `TRUE`, and no passwords or enabled/disabled state are carried, so re-imported users land in `RESET_REQUIRED` and must reset their passwords.

### Syntax

```bash
dalmatian cognito export-users -i <infrastructure> -e <environment> -p <pool> -o <csv_file> [-h]
```

### Required options

- `-i <infrastructure>`, `-e <environment>`, `-p <pool>`
- `-o <csv_file>` — Output CSV path (must not already exist; refuses to overwrite).

### Exit states

- `0` — Users exported atomically to `<csv_file>`.
- Non-zero — Missing required flags, `-h`, `<csv_file>` already exists, pool not found, or Cognito API failure.

---

## `dalmatian cognito import-users`

**Safety:** Potentially disruptive / Sensitive

Validates a CSV header against the target Cognito pool's `get-csv-header` schema and imports users into the pool.

### Syntax

```bash
dalmatian cognito import-users -i <infrastructure> -e <environment> -p <pool> -f <csv_file> [-F] [-h]
```

### Required options

- `-i <infrastructure>`, `-e <environment>`, `-p <pool>`
- `-f <csv_file>` — Readable CSV file matching the pool's import format.

### Optional options

- `-F` — Force import even if the pool already contains users.

### Safety notes

- **Partial imports and still-running jobs:** A non-zero exit does **not** mean no changes were made. Cognito may have already imported a subset of rows (`ImportedUsers > 0`) before failing, or the import job may still be running in AWS if status polling timed out (~1 hour / 720 polls) or `describe-user-import-job` failed 3 consecutive times. Always inspect the job status (`aws cognito-idp describe-user-import-job`) and CloudWatch logs (`/aws/cognito/userpools/<pool_id>/<job_id>`) before retrying (and pass `-F` only after checking, since the pool is now non-empty).

### Exit states

- `0` — CSV validated and Cognito import job succeeded (existing usernames are skipped via `SkippedUsers` without failing).
- Non-zero — Missing required flags, `-h`, unreadable CSV, CSV header mismatch, pool already has users without `-F`, polling timeout/failure, or import job failure (`Status != Succeeded` or `FailedUsers != 0`).
