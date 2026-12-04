#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
  GRAPH="$DALMATIAN_ROOT/test/fixtures/diagram/graph-full.json"
  FORBIDDEN="$DALMATIAN_ROOT/data/diagram/client-forbidden.regex"
}

@test "client view drops engineer nodes and dangling edges" {
  run diagram_filter_audience client < "$GRAPH"
  assert_success
  [ "$(jq '[.nodes[] | select(.kind == "vpc" or .kind == "pipeline")] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.nodes[].id] as $ids | [.edges[] | select(([.from, .to] - $ids | length) > 0)] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '.edges | length' <<< "$output")" -gt 0 ]
}

# The client edge ecs_service_web -> bastion_main deliberately points at an
# engineer-only node: it exercises the dangling-edge check. Do not "fix" it.
@test "client view drops client-audience group nodes and edges touching dropped nodes" {
  local kind
  for kind in vpc subnet_tier ecs_cluster
  do
    [ "$(jq --arg k "$kind" '[.nodes[] | select(.audience == "client" and .kind == $k)] | length' "$GRAPH")" -gt 0 ]
  done
  [ "$(jq '[.edges[] | select(.audience == "client" and (.to == "ecs_cluster_client" or .to == "bastion_main"))] | length' "$GRAPH")" -eq 2 ]
  run diagram_filter_audience client < "$GRAPH"
  assert_success
  [ "$(jq '[.nodes[] | select(.kind | IN("vpc", "subnet_tier", "ecs_cluster"))] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.edges[] | select(.label == "runs in" or .label == "admin")] | length' <<< "$output")" -eq 0 ]
}

@test "client view replaces resource-named ids with <kind>_<n> and remaps the edges" {
  run diagram_filter_audience client < "$GRAPH"
  assert_success
  [ "$(jq '[.nodes[] | .kind as $k | .id | test("^\($k)_[0-9]+$")] | all' <<< "$output")" = "true" ]
  [ "$(jq -r '.nodes[] | select(.label == "File storage") | .id' <<< "$output")" = "s3_1" ]
  [ "$(jq -r '[.nodes[] | select(.kind == "ecs_service") | .id] | join(" ")' <<< "$output")" = "ecs_service_1 ecs_service_2" ]
  # No id from the graph survives, as a node or as either end of an edge
  [ "$(jq --slurpfile g "$GRAPH" '[.nodes[].id, .edges[].from, .edges[].to] | . - [$g[0].nodes[].id] | length' <<< "$output")" -eq "$(jq '[.nodes[].id, .edges[].from, .edges[].to] | length' <<< "$output")" ]
  # Every client edge between kept nodes still joins the same two nodes
  [ "$(jq '.edges | length' <<< "$output")" -eq 15 ]
  [ "$(jq -c '(.nodes | map({(.id): .label}) | add) as $l | [.edges[] | select(.label == "stores files" or .label == "HTTPS") | [$l[.from], $l[.to], .label]] | sort' <<< "$output")" = '[["CDN","Load balancer","HTTPS"],["web","File storage","stores files"]]' ]
}

@test "client view strips attrs and groups" {
  run diagram_filter_audience client < "$GRAPH"
  assert_success
  [ "$(jq '[.nodes[] | has("attrs")] | any' <<< "$output")" = "false" ]
  [ "$(jq '[.nodes[] | .group == null] | all' <<< "$output")" = "true" ]
}

@test "client view contains no identifiers" {
  run diagram_filter_audience client < "$GRAPH"
  assert_success
  run grep -Ef "$FORBIDDEN" <<< "$output"
  assert_failure 1
}

@test "engineer view is unchanged" {
  run diagram_filter_audience engineer < "$GRAPH"
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$GRAPH")" ]
}

@test "rejects unknown audience" {
  run diagram_filter_audience auditor < "$GRAPH"
  assert_failure 1
}

@test "forbidden regex matches the engineer view" {
  run diagram_filter_audience engineer < "$GRAPH"
  assert_success
  run grep -Ef "$FORBIDDEN" <<< "$output"
  assert_success
}

@test "forbidden regex matches known-bad strings" {
  local s
  for s in sg-0abc i-0abc subnet-12345 vpc-0abc123 arn:aws:s3:::b x.cloudfront.net \
    foo.elb.amazonaws.com db.rds.amazonaws.com c.cache.amazonaws.com 123456789012 10.0.1.25
  do
    printf '%s\n' "$s" | grep -Eqf "$FORBIDDEN" || fail "expected match: $s"
  done
}

@test "forbidden regex ignores known-good strings" {
  local s
  for s in multi-az Wi-Fi "PostgreSQL 16" web.example-infra.example.com
  do
    if printf '%s\n' "$s" | grep -Eqf "$FORBIDDEN"
    then
      fail "unexpected match: $s"
    fi
  done
}

@test "client view fails closed when a client node would leak an identifier" {
  jq '.nodes += [{id: "s3_leak", kind: "s3", label: "arn:aws:s3:::example-bucket",
    detail: "", audience: "client", group: null, attrs: {}}]' "$GRAPH" > "$SANDBOX/leak.json"
  run --separate-stderr diagram_filter_audience client < "$SANDBOX/leak.json"
  assert_failure 1
  assert_stderr_contains "client view would contain an identifier"
  assert_stderr_contains "arn:"
  [ -z "$output" ]
}

@test "client view fails closed when the forbidden pattern file cannot be read" {
  APP_ROOT="$SANDBOX/no-such-root" run --separate-stderr diagram_filter_audience client < "$GRAPH"
  assert_failure 1
  assert_stderr_contains "client-forbidden.regex"
  [ -z "$output" ]
}
