#!/usr/bin/env bats

load ../test_helper

WORKSPACE_LIST="* default
  000000000001-eu-west-2-example-account
  000000000002-eu-west-2-other-account"

setup() {
  setup_sandbox
  use_stubs
  load_all_functions
}

@test "pick_workspace offers each workspace but default, then all" {
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account" <<< "2"
  assert_success
  assert_output "000000000002-eu-west-2-other-account"
  assert_stderr_contains "1) 000000000001-eu-west-2-example-account"
  assert_stderr_contains "3) all"
  assert_stderr_contains "Select an account (1-3)"
  if [[ "$stderr" == *"default"* ]]
  then
    fail "expected default not to be offered, got: $stderr"
  fi
}

@test "pick_workspace returns all when it is chosen" {
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account" <<< "3"
  assert_success
  assert_output "all"
}

@test "pick_workspace strips the marker from the selected workspace" {
  run --separate-stderr pick_workspace "* 000000000001-eu-west-2-example-account" "Select an account" <<< "1"
  assert_success
  assert_output "000000000001-eu-west-2-example-account"
}

@test "pick_workspace asks again after an invalid selection" {
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account" <<< $'9\n1'
  assert_success
  assert_output "000000000001-eu-west-2-example-account"
  assert_stderr_contains "Invalid selection"
}

@test "pick_workspace fails when nothing is chosen" {
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account" < /dev/null
  assert_failure 1
  assert_output ""
  assert_stderr_contains "No workspace selected"
}

@test "pick_workspace fails when there is nothing to choose from" {
  run --separate-stderr pick_workspace "* default" "Select an account" <<< "1"
  assert_failure 1
  assert_stderr_contains "No workspaces to choose from"
}

@test "pick_workspace uses fzf when enabled" {
  export DALMATIAN_FZF_ENABLED=1
  stub_response fzf "000000000001-eu-west-2-example-account"
  stub_capture_stdin fzf
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account"
  assert_success
  assert_output "000000000001-eu-west-2-example-account"
  [ "$(stub_stdin fzf | tail -n 1)" == "all" ]
}

@test "pick_workspace fails when fzf is cancelled" {
  export DALMATIAN_FZF_ENABLED=1
  stub_exit fzf 130
  run --separate-stderr pick_workspace "$WORKSPACE_LIST" "Select an account"
  assert_failure 1
  assert_stderr_contains "No workspace selected"
}
