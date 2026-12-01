#!/usr/bin/env bats

load ../test_helper

# The password reaches the AWS CLI in a --cli-input-json file that the command
# deletes on exit. The CLI stub is wrapped so each such file is copied, with its
# mode, into $SANDBOX/captured/ before the call is logged and answered.
capture_cli_input_files() {
  mkdir -p "$SANDBOX/cli/dispatch" "$SANDBOX/captured"
  ln -sfn "$DALMATIAN_ROOT/test/stubs/_dispatch" "$SANDBOX/cli/dispatch/dalmatian"
  # bin/dalmatian is a symlink to _dispatch: writing through it would
  # overwrite _dispatch itself
  rm -f "$SANDBOX/cli/bin/dalmatian"
  cat > "$SANDBOX/cli/bin/dalmatian" <<WRAPPER
#!/usr/bin/env bash
for arg in "\$@"
do
  case "\$arg" in
    file://*)
      path="\${arg#file://}"
      cp "\$path" $(printf '%q' "$SANDBOX/captured")/"\$(basename "\$path")"
      stat -c '%a' "\$path" 2>/dev/null || stat -f '%Lp' "\$path"
      ;;
  esac
done >> $(printf '%q' "$SANDBOX/captured/modes")
exec $(printf '%q' "$SANDBOX/cli/dispatch/dalmatian") "\$@"
WRAPPER
  chmod +x "$SANDBOX/cli/bin/dalmatian"
}

setup() {
  setup_sandbox
  use_stubs
  export QUIET_MODE=1
  stub_cli
  capture_cli_input_files
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_response_file dalmatian-deploy-list_infrastructures list-infrastructures.json
  stub_response aws-configure-list_profiles "example-account"
  stub_response_file dalmatian-aws-run_command-p-example_account-cognito_idp-list_user_pools v2-cognito-list-user-pools.json
  stub_response_file dalmatian-aws-run_command-p-example_account-cognito_idp-list_groups v2-cognito-list-groups.json
}

@test "add-user prints usage with no arguments" {
  run --separate-stderr run_command bin/cognito/v2/add-user
  assert_failure 1
  assert_stderr_contains "Usage: add-user"
  assert_output_contains "-u <email>"
  refute_stub_called_with "cognito-idp"
}

@test "add-user requires infrastructure, environment, pool and email" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "Usage: add-user"
  refute_stub_called_with "cognito-idp"
}

@test "add-user -h shows usage" {
  run --separate-stderr run_command bin/cognito/v2/add-user -h
  assert_failure 1
  assert_stderr_contains "Usage: add-user"
}

@test "add-user fails and creates nothing when the password is empty" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" < /dev/null
  assert_failure 1
  assert_stderr_contains "Password cannot be empty"
  refute_stub_called_with "admin-create-user"
}

@test "add-user creates the user with a temporary password by default and adds the groups" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -g "reporting" <<< "Example-Passw0rd-long"
  assert_success
  assert_call_args dalmatian aws run-command -p example-account cognito-idp list-groups --user-pool-id eu-west-2_AdmPool02 --limit 60
  assert_call_args dalmatian aws run-command -p example-account cognito-idp admin-add-user-to-group --user-pool-id eu-west-2_AdmPool02 --username user@example.invalid --group-name admin-portal-access
  assert_call_args dalmatian aws run-command -p example-account cognito-idp admin-add-user-to-group --user-pool-id eu-west-2_AdmPool02 --username user@example.invalid --group-name reporting
  refute_stub_called_with "admin-set-user-password"
  [ -z "$output" ]

  run jq -c . "$SANDBOX/captured/create-user.json"
  assert_output '{"UserPoolId":"eu-west-2_AdmPool02","Username":"user@example.invalid","TemporaryPassword":"Example-Passw0rd-long","MessageAction":"SUPPRESS","UserAttributes":[{"Name":"email","Value":"user@example.invalid"},{"Name":"email_verified","Value":"true"}]}'
}

@test "add-user says the password is temporary unless -P is given" {
  export QUIET_MODE=0
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" <<< "Example-Passw0rd-long"
  assert_success
  assert_output_contains "with a temporary password"
}

@test "add-user -P makes the password permanent" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -P <<< "Example-Passw0rd-long"
  assert_success

  run jq -c . "$SANDBOX/captured/set-password.json"
  assert_output '{"UserPoolId":"eu-west-2_AdmPool02","Username":"user@example.invalid","Password":"Example-Passw0rd-long","Permanent":true}'
}

@test "add-user -P runs create, then set-password, then the group additions" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -P <<< "Example-Passw0rd-long"
  assert_success
  run grep -o 'admin-create-user\|admin-set-user-password\|admin-add-user-to-group' "$DALMATIAN_STUB_LOG"
  assert_output "$(printf 'admin-create-user\nadmin-set-user-password\nadmin-add-user-to-group')"
}

@test "add-user never puts the password in any process arguments" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -P <<< "Example-Passw0rd-long"
  assert_success
  if grep -qF "Example-Passw0rd-long" "$DALMATIAN_STUB_LOG"
  then
    fail "password appeared in a recorded command line"
  fi
  assert_stub_called_with "cognito-idp admin-create-user --cli-input-json file://"
  assert_stub_called_with "cognito-idp admin-set-user-password --cli-input-json file://"
}

@test "add-user writes the input files readable by the owner only and removes them" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -P <<< "Example-Passw0rd-long"
  assert_success
  run cat "$SANDBOX/captured/modes"
  assert_output "$(printf '600\n600')"
  path="$(grep -o 'file://[^ ]*' "$DALMATIAN_STUB_LOG" | head -1)"
  [ ! -e "$(dirname "${path#file://}")" ]
}

@test "add-user does not ask for groups when none are given" {
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" <<< "Example-Passw0rd-long"
  assert_success
  refute_stub_called_with "list-groups"
  refute_stub_called_with "admin-add-user-to-group"
}

@test "add-user fails before creating anything when a group does not exist" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -g "admin-portal" <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "Group 'admin-portal' not found in pool 'admin'"
  refute_stub_called_with "admin-create-user"
}

@test "add-user stops when create fails, as it does for a weak password" {
  stub_exit dalmatian-aws-run_command-p-example_account-cognito_idp-admin_create_user 254
  stub_stderr dalmatian-aws-run_command-p-example_account-cognito_idp-admin_create_user "An error occurred (InvalidPasswordException) when calling the AdminCreateUser operation"

  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -P <<< "short"
  assert_failure 254
  assert_stderr_contains "InvalidPasswordException"
  refute_stub_called_with "admin-set-user-password"
  refute_stub_called_with "admin-add-user-to-group"
}

@test "add-user -P reports a user left in FORCE_CHANGE_PASSWORD when set-password fails" {
  stub_exit dalmatian-aws-run_command-p-example_account-cognito_idp-admin_set_user_password 254

  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -P <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "FORCE_CHANGE_PASSWORD"
  refute_stub_called_with "admin-add-user-to-group"
}

@test "add-user fails when the pool does not exist" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "missing" -u "user@example.invalid" <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "Cognito User Pool 'example-project-example-infra-staging-missing' not found"
  refute_stub_called_with "admin-create-user"
}

@test "add-user -G generates a policy-compliant password and prints it once" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -G < /dev/null
  assert_success
  assert_stderr_contains "clear your terminal scrollback"
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" =~ ^[A-Za-z0-9]{8}-[A-Za-z0-9]{8}-[A-Za-z0-9]{8}$ ]]
  [[ "$output" =~ [A-Z] && "$output" =~ [a-z] && "$output" =~ [0-9] ]]
  generated="$output"

  run jq -r .TemporaryPassword "$SANDBOX/captured/create-user.json"
  assert_output "$generated"
}

@test "add-user targets resources using the terraform project name override" {
  jq '.terraform_project_name = .project_name | .project_name = "installation-project"' "$CONFIG_SETUP_JSON_FILE" > "$SANDBOX/override.json"
  mv "$SANDBOX/override.json" "$CONFIG_SETUP_JSON_FILE"
  run run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" <<< "Example-Passw0rd-long"
  assert_success
  run jq -r .UserPoolId "$SANDBOX/captured/create-user.json"
  assert_output "eu-west-2_AdmPool02"
}

@test "add-user rejects a group name with an embedded newline before creating anything" {
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "$(printf 'admin-portal-access\nreporting')" <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "not found in pool 'admin'"
  refute_stub_called_with "admin-create-user"
}

@test "add-user -G still prints the password when a step after create fails" {
  stub_exit dalmatian-aws-run_command-p-example_account-cognito_idp-admin_add_user_to_group 254

  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" -u "user@example.invalid" -g "admin-portal-access" -G < /dev/null
  assert_failure 1
  assert_stderr_contains "could not be added to group 'admin-portal-access'"
  assert_stub_called_with "admin-create-user"
  [ "${#lines[@]}" -eq 1 ]
  [[ "$output" =~ ^[A-Za-z0-9]{8}-[A-Za-z0-9]{8}-[A-Za-z0-9]{8}$ ]]
  generated="$output"

  run jq -r .TemporaryPassword "$SANDBOX/captured/create-user.json"
  assert_output "$generated"
}

@test "add-user ignores required values inherited from the environment" {
  export EMAIL="inherited@example.invalid"
  run --separate-stderr run_command bin/cognito/v2/add-user -i "example-infra" -e "staging" -p "admin" <<< "Example-Passw0rd-long"
  assert_failure 1
  assert_stderr_contains "Usage: add-user"
  refute_stub_called_with "admin-create-user"
}
