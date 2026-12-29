#!/usr/bin/env bats

load ../test_helper

ACCOUNT="000000000001-eu-west-2-example-account"
WORKSPACE_LIST_KEY="dalmatian-terraform_dependencies-run_terraform_command-c-workspace_list-a-q"

setup() {
  setup_sandbox
  use_stubs
  export QUIET_MODE=1
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_cli
  stub_response "$WORKSPACE_LIST_KEY" <<WS
* default
  $ACCOUNT
  000000000002-eu-west-2-other-account
WS
}

@test "account-bootstrap -a plans only the named account" {
  run run_command bin/deploy/v2/account-bootstrap -a "$ACCOUNT" -p
  assert_success
  assert_call_args dalmatian terraform-dependencies run-terraform-command -c "workspace select $ACCOUNT" -a -q
  assert_call_args dalmatian terraform-dependencies run-terraform-command -c "plan" -a -q
  refute_stub_called_with "other-account"
}

@test "account-bootstrap with no account runs only the picked one" {
  run run_command_tty $'2\n' bin/deploy/v2/account-bootstrap -p
  assert_success
  assert_stub_called_with "workspace select 000000000002-eu-west-2-other-account"
  refute_stub_called_with "$ACCOUNT"
}

@test "account-bootstrap asks before running on all when all is picked" {
  run run_command_tty $'3\nn\n' bin/deploy/v2/account-bootstrap -p
  assert_success
  assert_output_contains "all initialised accounts?"
  refute_stub_called_with "workspace select"
}

@test "account-bootstrap -N confirms a picked account" {
  run run_command_tty $'1\nn\n' bin/deploy/v2/account-bootstrap -N
  assert_success
  assert_output_contains "Apply to $ACCOUNT without reviewing the plan?"
  refute_stub_called_with "apply"
}

@test "account-bootstrap keeps the all prompt without a terminal" {
  run run_command bin/deploy/v2/account-bootstrap -p <<< "y"
  assert_success
  assert_stub_called_with "workspace select $ACCOUNT"
  assert_stub_called_with "other-account"
}

@test "account-bootstrap stops on a failed workspace listing" {
  unstub "$WORKSPACE_LIST_KEY"
  stub_exit "$WORKSPACE_LIST_KEY" 3
  run run_command bin/deploy/v2/account-bootstrap -a "$ACCOUNT" -p
  assert_failure 3
}
