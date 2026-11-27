#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  use_stubs
  export QUIET_MODE=1
  stub_cli
}

@test "infrastructure prints usage with no arguments" {
  run --separate-stderr run_command bin/diagram/v2/infrastructure
  assert_failure 1
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure -h exits 0" {
  run --separate-stderr run_command bin/diagram/v2/infrastructure -h
  assert_success
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure requires an environment" {
  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra
  assert_failure 1
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure rejects -a other" {
  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -a other -f json
  assert_failure 1
  assert_stderr_contains "client"
  refute_stub_called_with "run-command"
}

@test "infrastructure rejects an unknown format" {
  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -f gif
  assert_failure 1
  assert_stderr_contains "drawio"
  refute_stub_called_with "run-command"
}


@test "infrastructure fails clearly when dot is missing" {
  local bindir="$SANDBOX/minimal-bin" tool
  mkdir -p "$bindir"
  for tool in bash jq env mktemp
  do
    ln -s "$(command -v "$tool")" "$bindir/$tool"
  done
  for tool in "$DALMATIAN_ROOT"/test/stubs/*
  do
    ln -s "$tool" "$bindir/$(basename "$tool")"
  done
  local format
  for format in svg drawio
  do
    PATH="$bindir" run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -f "$format" -o "$SANDBOX/out.$format"
    assert_failure 1
    assert_stderr_contains "Graphviz 'dot' is required"
    refute_stub_called_with "run-command"
  done
}

# End to end: the command fetches through a stubbed `dalmatian aws
# run-command`, whose responses rebuild test/fixtures/diagram/v2/full, and
# renders the result
diagram() {
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging "$@"
}

@test "infrastructure inventories by tag in both regions" {
  diagram -f json
  assert_success
  assert_stub_called_with "resourcegroupstaggingapi get-resources --tag-filters Key=Infrastructure,Values=example-infra Key=Environment,Values=staging"
  assert_call_args dalmatian aws run-command -p example-account \
    resourcegroupstaggingapi get-resources --tag-filters Key=Infrastructure,Values=example-infra Key=Environment,Values=staging \
    --output json
  assert_call_args dalmatian aws run-command -p example-account \
    resourcegroupstaggingapi get-resources --tag-filters Key=Infrastructure,Values=example-infra Key=Environment,Values=staging \
    --region us-east-1 --output json
}

@test "infrastructure makes no write calls" {
  diagram -f json
  assert_success
  if grep -E 'create-|update-|delete-|put-|modify-|tag-resource' "$DALMATIAN_STUB_LOG"
  then
    fail "write call made"
  fi
  # Every AWS call went through run-command with the one resolved profile,
  # so none bypassed the account wrapper
  if grep -v -e '^dalmatian aws run-command -p example-account ' \
    -e '^dalmatian deploy list-infrastructures$' -e '^aws configure list-profiles$' "$DALMATIAN_STUB_LOG"
  then
    fail "call outside run-command"
  fi
}

@test "infrastructure reads task role policies by name only" {
  diagram -f json
  assert_success
  assert_stub_called_with "iam list-attached-role-policies --role-name example-project-example-infra-staging-e7a3d9"
  assert_stub_called_with "iam list-attached-role-policies --role-name example-project-example-infra-staging-fe198e"
  refute_stub_called_with "get-policy-version"
  refute_stub_called_with "get-role-policy"
  refute_stub_called_with "get-policy "
}

@test "infrastructure -f json end to end" {
  diagram -f json
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$DALMATIAN_ROOT/test/fixtures/diagram/v2/full-graph.json")" ]
}

@test "infrastructure -a client -f dot end to end" {
  diagram -a client -f dot
  assert_success
  assert_output_contains "digraph"
  # Node ids are opaque in the client view, not built from resource names
  assert_output_contains "ecs_service_1"
  [[ "$output" != *ecs_service_web* ]]
  run grep -Eq -f "$DALMATIAN_ROOT/data/diagram/client-forbidden.regex" <<< "$output"
  assert_failure 1
}

@test "infrastructure without -o writes svg to stdout when it is not a terminal" {
  mkdir -p "$SANDBOX/work"
  cd "$SANDBOX/work"
  diagram
  assert_success
  assert_output_contains "<svg"
  [ -z "$(ls -A "$SANDBOX/work")" ]
}

@test "infrastructure without -o on a terminal writes the default file" {
  local format
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  mkdir -p "$SANDBOX/work"
  cd "$SANDBOX/work"
  for format in svg json
  do
    run_command_in_terminal bin/diagram/v2/infrastructure -i example-infra -e staging -a client -f "$format"
    assert_success
    [ -s "example-infra-staging-client-$(date +%F).$format" ] || fail "no default $format file: $(ls -A)"
  done
  grep -q "<svg" "example-infra-staging-client-$(date +%F).svg"
}

@test "infrastructure one failing describe warns and continues" {
  local key
  key="$(diagram_v2_key elasticache describe-replication-groups)"
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  unstub "$key"
  stub_exit "$key" 254

  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -f json
  assert_success
  assert_stderr_contains "Warning"
  assert_stderr_contains "describe-replication-groups"
  [ "$(jq '[.nodes[] | select(.kind == "elasticache")] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.nodes[] | select(.id == "rds_main")] | length' <<< "$output")" -eq 1 ]
}

@test "infrastructure inventory failure exits 1" {
  local key
  key="$(diagram_v2_key resourcegroupstaggingapi get-resources)"
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  unstub "$key"
  stub_exit "$key" 254

  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -f json
  assert_failure 1
  assert_stderr_contains "Error"
  assert_stderr_contains "tagged"
  [ -z "$output" ]
  refute_stub_called_with "describe-"
}

@test "infrastructure -a client renders drawio and svg with no identifiers" {
  local format
  for format in drawio svg
  do
    diagram -a client -f "$format" -o "$SANDBOX/client.$format"
    assert_success
    grep -q ecs_service_1 "$SANDBOX/client.$format"
    run grep -q ecs_service_web "$SANDBOX/client.$format"
    assert_failure 1
    run grep -Eq -f "$DALMATIAN_ROOT/data/diagram/client-forbidden.regex" "$SANDBOX/client.$format"
    assert_failure 1
  done
}

@test "infrastructure -f png writes a png" {
  diagram -a client -f png -o "$SANDBOX/client.png"
  assert_success
  [ "$(head -c 4 "$SANDBOX/client.png" | tail -c 3)" = "PNG" ]
}

@test "infrastructure progress stays off stdout" {
  QUIET_MODE=0 diagram -f json
  assert_success
  jq -e . <<< "$output" > /dev/null
  assert_stderr_contains "Fetching"
}

@test "infrastructure resolves the AWS profile once" {
  diagram -f json
  assert_success
  [ "$(grep -c '^dalmatian deploy list-infrastructures$' "$DALMATIAN_STUB_LOG")" -eq 1 ]
  refute_stub_called_with "run-command -i"
}

@test "infrastructure fails when the AWS profile cannot be resolved" {
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  stub_response aws-configure-list_profiles other-account

  run --separate-stderr run_command bin/diagram/v2/infrastructure -i example-infra -e staging -f json
  assert_failure 1
  assert_stderr_contains "Could not resolve the AWS profile for example-infra staging"
  [ -z "$output" ]
  refute_stub_called_with "run-command"
}
