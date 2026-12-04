#!/usr/bin/env bats

load ../test_helper
load ../diagram_v1_helper

setup() {
  setup_sandbox
  use_stubs
  export QUIET_MODE=1
  use_diagram_v1_config
}

@test "infrastructure prints usage with no arguments" {
  run --separate-stderr run_command bin/diagram/v1/infrastructure
  assert_failure 1
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure -h exits 0" {
  run --separate-stderr run_command bin/diagram/v1/infrastructure -h
  assert_success
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure requires an environment" {
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra
  assert_failure 1
  assert_stderr_contains "Usage: infrastructure"
}

@test "infrastructure rejects -a other and -f gif before any AWS call" {
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -a other -f json
  assert_failure 1
  assert_stderr_contains "client"
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -f gif
  assert_failure 1
  assert_stderr_contains "drawio"
  [ ! -s "$DALMATIAN_STUB_LOG" ]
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
  PATH="$bindir" run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -f drawio -o "$SANDBOX/out.drawio"
  assert_failure 1
  assert_stderr_contains "Graphviz 'dot' is required"
  [ ! -s "$DALMATIAN_STUB_LOG" ]
}

diagram() {
  stub_diagram_v1_estate
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging "$@"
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
  stub_diagram_v1_estate
  mkdir -p "$SANDBOX/work"
  cd "$SANDBOX/work"
  run_command_in_terminal bin/diagram/v1/infrastructure -i example-infra -e staging -a client -f drawio
  assert_success
  grep -q "<mxfile" "example-infra-staging-client-$(date +%F).drawio"
}

@test "infrastructure computes rds identifier without dashes" {
  diagram -f json
  assert_success
  assert_stub_called_with "rds describe-db-instances --db-instance-identifier exampleinframainstaging"
}

@test "infrastructure computes elasticache hashed id" {
  diagram -f json
  assert_success
  local id
  id="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)-$(diagram_v1_hash cache)"
  assert_stub_called_with "elasticache describe-replication-groups --replication-group-id $id "
  refute_stub_called_with "--replication-group-id $id-valkey"
  # Pinned from the Terraform rule: sha1("example-infra")[0:5] = 5672d,
  # sha1("staging")[0:5] = d9390, sha1("cache")[0:5] = b0359
  assert_call_args aws elasticache describe-replication-groups --replication-group-id id-5672d-d9390-b0359 --output json
  id="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)-$(diagram_v1_hash sessions)-valkey"
  assert_stub_called_with "elasticache describe-replication-groups --replication-group-id $id "
}

@test "infrastructure declared but missing resource warns and exits 0" {
  stub_diagram_v1_estate
  stub_diagram_v1_rds_missing
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -f json
  assert_success
  assert_stderr_contains "Warning"
  assert_stderr_contains "rds 'main'"
  # The other warning is the daemon service's
  [ "$(grep -c "Warning" <<< "$stderr")" -eq 2 ]
  [ "$(jq '[.nodes[] | select(.id == "rds_main")] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.nodes[] | select(.id == "aurora_reporting")] | length' <<< "$output")" -eq 1 ]
}

@test "infrastructure warns for a missing worker, service load balancer and pipeline" {
  stub_diagram_v1_estate
  jq '.services |= map(select(.serviceName != "web-sidekiq-worker"))' \
    "$DALMATIAN_ROOT/test/fixtures/diagram/v1/raw/ecs-services-main-1.json" > "$SANDBOX/services.json"
  stub_response aws-ecs-describe_services-cluster-example_infra_staging < "$SANDBOX/services.json"
  stub_diagram_v1_not_found aws-elbv2-describe_load_balancers-names-example_infra_staging_api LoadBalancerNotFound
  stub_diagram_v1_not_found aws-codepipeline-get_pipeline-name-example_infra_web_staging_build_and_deploy PipelineNotFoundException
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -f json
  assert_success
  assert_stderr_contains "ecs_service 'web-sidekiq-worker'"
  assert_stderr_contains "service_loadbalancer 'api'"
  assert_stderr_contains "codepipeline 'web'"
  # The fourth warning is the daemon service's
  [ "$(grep -c "Warning" <<< "$stderr")" -eq 4 ]
  [ "$(jq '[.nodes[] | select(.id == "ecs_service_web_sidekiq_worker" or .id == "alb_api" or .id == "pipeline_web")] | length' <<< "$output")" -eq 0 ]
}

@test "infrastructure warns that a daemon service is not drawn" {
  diagram -f json
  assert_success
  assert_stderr_contains "ECS daemon service 'logspout' is in the dalmatian config but is not drawn"
  [ "$(grep -c "Warning" <<< "$stderr")" -eq 1 ]
  [ "$(jq '[.nodes[] | select(.label | test("logspout"))] | length' <<< "$output")" -eq 0 ]
}

@test "infrastructure fails on an AWS error that is not a not-found" {
  stub_diagram_v1_estate
  stub_diagram_v1_rds_denied
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i example-infra -e staging -f json
  assert_failure 1
  assert_stderr_contains "AccessDenied"
  [ -z "$output" ]
}

@test "infrastructure makes no write calls" {
  diagram -f json
  assert_success
  if grep -E 'create-|update-|delete-|put-|modify-|tag-resource' "$DALMATIAN_STUB_LOG"
  then
    fail "write call made"
  fi
  if grep -v '^aws ' "$DALMATIAN_STUB_LOG"
  then
    fail "call other than aws"
  fi
}

@test "infrastructure never asks about the decoy infrastructure" {
  diagram -f json
  assert_success
  refute_stub_called_with "decoy"
  run grep -q decoy <<< "$output"
  assert_failure 1
}

@test "infrastructure -f json end to end" {
  diagram -f json
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$DALMATIAN_ROOT/test/fixtures/diagram/v1/full-graph.json")" ]
  # Only the daemon service's warning
  [ "$(grep -c . <<< "$stderr")" -eq 1 ]
  assert_stderr_contains "logspout"
}

@test "infrastructure -a client -f dot end to end" {
  diagram -a client -f dot
  assert_success
  assert_output_contains "digraph"
  # Node ids are opaque in the client view, not built from resource names
  assert_output_contains "ecs_service_1"
  [[ "$output" != *ecs_service_web* ]]
  assert_output_contains "Shared load balancer"
  run grep -Eq -f "$DALMATIAN_ROOT/data/diagram/client-forbidden.regex" <<< "$output"
  assert_failure 1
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

@test "infrastructure fails for an infrastructure missing from the config" {
  run --separate-stderr run_command bin/diagram/v1/infrastructure -i no-such-infra -e staging -f json
  assert_failure 1
  assert_stderr_contains "no-such-infra"
  [ -z "$output" ]
}
