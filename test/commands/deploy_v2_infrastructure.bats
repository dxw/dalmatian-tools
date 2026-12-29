#!/usr/bin/env bats

load ../test_helper

WORKSPACE="000000000001-eu-west-2-example-account-example-staging"
WORKSPACE_LIST_KEY="dalmatian-terraform_dependencies-run_terraform_command-c-workspace_list-i-q"

setup() {
  setup_sandbox
  use_stubs
  export QUIET_MODE=1
  stub_cli
  stub_response "$WORKSPACE_LIST_KEY" <<WS
* default
  $WORKSPACE
  000000000001-eu-west-2-example-account-example-prod
WS
}

fail_workspace_list() {
  unstub "$WORKSPACE_LIST_KEY"
  stub_exit "$WORKSPACE_LIST_KEY" 3
  stub_stderr "$WORKSPACE_LIST_KEY" "Error: Backend initialization required"
}

@test "deploy infrastructure -w plans only the named workspace" {
  run run_command bin/deploy/v2/infrastructure -w "$WORKSPACE" -p
  assert_success
  assert_call_args dalmatian terraform-dependencies run-terraform-command -c "workspace select $WORKSPACE" -i -q
  assert_call_args dalmatian terraform-dependencies run-terraform-command -c "plan" -i -q
  refute_stub_called_with "example-prod"
}

@test "deploy infrastructure -w reports a workspace that is not listed" {
  run --separate-stderr run_command bin/deploy/v2/infrastructure -w "$WORKSPACE-missing" -p
  assert_failure 1
  assert_stderr_contains "$WORKSPACE-missing does not exist"
}

@test "deploy infrastructure -w stops on a failed workspace listing" {
  fail_workspace_list

  run --separate-stderr run_command bin/deploy/v2/infrastructure -w "$WORKSPACE" -p
  assert_failure 3
  assert_stderr_contains "Backend initialization required"
  if [[ "$stderr" == *"does not exist"* ]]
  then
    fail "expected no claim that the workspace is missing, got: $stderr"
  fi
}

@test "deploy infrastructure does not offer to create a workspace after a failed listing" {
  fail_workspace_list

  run --separate-stderr run_command bin/deploy/v2/infrastructure \
    -a 000000000001-eu-west-2-example-account -i example -e staging -p <<< "y"
  assert_failure 3
  refute_stub_called_with "workspace new"
}

# The workspaces are listed again before deploying, to pick up a new one
@test "deploy infrastructure fails when the second workspace listing fails" {
  rm "$SANDBOX/cli/bin/dalmatian"
  cat > "$SANDBOX/cli/bin/dalmatian" <<WRAPPER
#!/usr/bin/env bash
if [ -f "$SANDBOX/listed" ]
then
  exit 3
fi
touch "$SANDBOX/listed"
echo "  $WORKSPACE"
WRAPPER
  chmod +x "$SANDBOX/cli/bin/dalmatian"

  run run_command bin/deploy/v2/infrastructure -w "$WORKSPACE" -p
  assert_failure 3
}
