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

@test "delete-default-resources confirms the picked account, defaulting to no" {
  run run_command_tty $'1\n\n' bin/deploy/v2/delete-default-resources
  assert_success
  assert_output_contains "Delete the default resources in $ACCOUNT?"
  refute_stub_called_with "lambda invoke"
}

@test "delete-default-resources invokes the Lambda only for the picked account" {
  run run_command_tty $'1\ny\n' bin/deploy/v2/delete-default-resources
  assert_success
  assert_stub_called_with "/tmp/$ACCOUNT-delete-default-resources-output"
  refute_stub_called_with "other-account"
}

@test "delete-default-resources asks before deleting from all when all is picked" {
  run run_command_tty $'3\nn\n' bin/deploy/v2/delete-default-resources
  assert_success
  assert_output_contains "across all initialised accounts?"
  refute_stub_called_with "lambda invoke"
}

@test "delete-default-resources -a does not prompt" {
  run run_command bin/deploy/v2/delete-default-resources -a "$ACCOUNT" < /dev/null
  assert_success
  assert_stub_called_with "lambda invoke"
}

@test "delete-default-resources stops on a failed workspace listing" {
  unstub "$WORKSPACE_LIST_KEY"
  stub_exit "$WORKSPACE_LIST_KEY" 3
  run run_command bin/deploy/v2/delete-default-resources -a "$ACCOUNT"
  assert_failure 3
  refute_stub_called_with "lambda invoke"
}
