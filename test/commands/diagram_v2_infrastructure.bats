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
