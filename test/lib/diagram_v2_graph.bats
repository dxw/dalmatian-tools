#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  V2="$DALMATIAN_ROOT/test/fixtures/diagram/v2"
  FORBIDDEN="$DALMATIAN_ROOT/data/diagram/client-forbidden.regex"
  HASH="$(resource_prefix_hash -i example-infra -e staging)"
  PREFIX="$(jq -r '((.terraform_project_name // "") | select(length > 0)) // .project_name' "$CONFIG_SETUP_JSON_FILE")-example-infra-staging"
}

graph() {
  diagram_v2_graph -i example-infra -e staging -d "$1"
}

# Copy the full fixture so a test can alter one response
raw_copy() {
  cp -R "$V2/full" "$SANDBOX/raw"
}

services_file() {
  printf '%s/raw/ecs-services-%s-infrastructure.json' "$SANDBOX" "$PREFIX"
}

# Append a copy of the web service, renamed and altered by a jq filter
add_service() {
  local file
  file="$(services_file)"
  jq --arg name "$1" "(.services[] | select(.serviceName == \"web\")) as \$web | .services += [\$web | .serviceName = \$name | .serviceArn |= sub(\"/web\$\"; \"/\" + \$name) | $2]" "$file" > "$file.new"
  mv "$file.new" "$file"
}

# Add tagged S3 buckets to the regional inventory
add_buckets() {
  local file="$SANDBOX/raw/tagged-regional.json" bucket
  for bucket in "$@"
  do
    jq --arg b "$bucket" '.ResourceTagMappingList += [.ResourceTagMappingList[] | select(.ResourceARN == "arn:aws:s3:::example-project-uploads") | .ResourceARN = "arn:aws:s3:::\($b)"]' "$file" > "$file.new"
    mv "$file.new" "$file"
  done
}

edge_count() {
  jq --arg f "$1" --arg t "$2" '[.edges[] | select(.from == $f and .to == $t)] | length' <<< "$output"
}

# Edges between nodes showing these labels or details: the client view's ids
# are opaque, so its nodes are found by what they show
shown_edge_count() {
  jq --arg f "$1" --arg t "$2" '(.nodes | map({(.id): [.label, .detail]}) | add) as $n
    | [.edges[] | select(any($n[.from][]; . == $f) and any($n[.to][]; . == $t))] | length' <<< "$output"
}

cognito_policy() {
  printf '%s-%s' "$PREFIX" "$(printf '%s' "ecs-cluster-service-task-$1-cognito" | sha512sum | head -c 6)"
}

@test "builds the expected graph" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$V2/full-graph.json")" ]
}

@test "node ids are local identifiers and edges join existing nodes" {
  run graph "$V2/full"
  assert_success
  [ "$(jq '[.nodes[].id | test("^[a-z0-9_]+$")] | all' <<< "$output")" = "true" ]
  [ "$(jq '[.nodes[].id] | length == (unique | length)' <<< "$output")" = "true" ]
  [ "$(jq '[.nodes[].id] as $ids | [.edges[] | select(([.from, .to] - $ids | length) > 0)] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.nodes[].id] as $ids | [.nodes[] | select(.group != null and (.group | IN($ids[]) | not))] | length' <<< "$output")" -eq 0 ]
}

@test "request path" {
  run graph "$V2/full"
  assert_success
  [ "$(edge_count users_internet waf_main)" -eq 1 ]
  [ "$(edge_count waf_main cloudfront_web)" -eq 1 ]
  [ "$(edge_count cloudfront_web alb_main)" -eq 1 ]
  [ "$(edge_count alb_main ecs_service_web)" -eq 1 ]
  [ "$(edge_count users_internet cloudfront_web)" -eq 0 ]
  [ "$(edge_count dns_zone_1 cloudfront_web)" -eq 1 ]
}

@test "worker_service_has_no_alb_edge" {
  run graph "$V2/full"
  assert_success
  [ "$(jq '[.nodes[] | select(.id == "ecs_service_worker")] | length' <<< "$output")" -eq 1 ]
  [ "$(jq '[.edges[] | select(.to == "ecs_service_worker" and (.from | startswith("alb")))] | length' <<< "$output")" -eq 0 ]
  [ "$(edge_count ecs_service_worker rds_main)" -eq 1 ]
}

@test "data store edges from security groups" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -r '.edges[] | select(.from == "ecs_service_web" and .to == "rds_main") | .label' <<< "$output")" = "5432" ]
  [ "$(jq -r '.edges[] | select(.from == "ecs_service_web" and .to == "elasticache_main") | .label' <<< "$output")" = "6379" ]
  [ "$(jq -r '.edges[] | select(.from == "ecs_service_web" and .to == "efs_main") | .label' <<< "$output")" = "2049" ]
  [ "$(jq -r '.edges[] | select(.from == "ecs_cluster_main" and .to == "rds_main") | .audience' <<< "$output")" = "engineer" ]
  [ "$(jq -r '.edges[] | select(.from == "ecs_service_web" and .to == "rds_main") | .audience' <<< "$output")" = "client" ]
}

@test "data store details come from engine and version" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "rds_main") | .detail' <<< "$output")" = "PostgreSQL 16" ]
  [ "$(jq -r '.nodes[] | select(.id == "elasticache_main") | .detail' <<< "$output")" = "Redis" ]
}

@test "cognito attached by policy name" {
  grep -q "\"$(cognito_policy web)\"" "$V2/full/iam-attached-$PREFIX-$(printf '%s' ecs-cluster-service-task-web | sha512sum | head -c 6).json"
  if grep -q "\"$(cognito_policy worker)\"" "$V2/full"/iam-attached-*.json
  then
    fail "worker should not have the cognito policy attached"
  fi
  run graph "$V2/full"
  assert_success
  [ "$(edge_count ecs_service_web cognito_main)" -eq 1 ]
  [ "$(jq '[.edges[] | select(.from == "ecs_service_worker" and (.to | startswith("cognito")))] | length' <<< "$output")" -eq 0 ]
}

@test "custom vs platform buckets" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "s3_example_project_uploads") | .audience' <<< "$output")" = "client" ]
  [ "$(jq -r --arg id "s3_${HASH}_logs" '.nodes[] | select(.id == $id) | .audience' <<< "$output")" = "engineer" ]
  [ "$(edge_count cloudfront_web s3_example_project_uploads)" -eq 1 ]
}

@test "cloudfront label shows platform-domain alias" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "cloudfront_web") | .label' <<< "$output")" = "web.example-infra.example.com" ]
}

@test "cloudfront reaches the ALB by its DNS name" {
  raw_copy
  local dns
  dns="$(jq -r '.LoadBalancers[0].DNSName' "$SANDBOX/raw/elbv2-load-balancers.json")"
  jq --arg d "$dns" '.DistributionConfig.Origins.Items[0].DomainName = $d' "$V2/full/cloudfront-E1A2B3C4D5E6F7.json" > "$SANDBOX/raw/cloudfront-E1A2B3C4D5E6F7.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(edge_count cloudfront_web alb_main)" -eq 1 ]
}

@test "users reach cloudfront directly without a WAF" {
  raw_copy
  rm "$SANDBOX/raw"/wafv2-*.json
  jq '.DistributionConfig.WebACLId = ""' "$V2/full/cloudfront-E1A2B3C4D5E6F7.json" > "$SANDBOX/raw/cloudfront-E1A2B3C4D5E6F7.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(edge_count users_internet cloudfront_web)" -eq 1 ]
  [ "$(jq '[.nodes[] | select(.kind == "waf")] | length' <<< "$output")" -eq 0 ]
}

@test "internal load balancer is engineer only" {
  raw_copy
  jq '.LoadBalancers[0].Scheme = "internal"' "$V2/full/elbv2-load-balancers.json" > "$SANDBOX/raw/elbv2-load-balancers.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -r '.nodes[] | select(.kind == "alb_internal") | .audience' <<< "$output")" = "engineer" ]
  [ "$(jq -r '.edges[] | select(.to == "ecs_service_web" and (.from | startswith("alb_internal"))) | .audience' <<< "$output")" = "engineer" ]
}

@test "scheduled task attaches to its service by task definition family" {
  run graph "$V2/full"
  assert_success
  [ "$(edge_count scheduled_task_worker_nightly ecs_service_worker)" -eq 1 ]
  [ "$(jq -r '.nodes[] | select(.id == "scheduled_task_worker_nightly") | .detail' <<< "$output")" = "cron(0 2 * * ? *)" ]
}

@test "build chain is related to its service by name" {
  run graph "$V2/full"
  assert_success
  [ "$(edge_count pipeline_web codebuild_web)" -eq 1 ]
  [ "$(edge_count codebuild_web ecr_web)" -eq 1 ]
  [ "$(edge_count ecr_web ecs_service_web)" -eq 1 ]
  [ "$(edge_count pipeline_web ecs_service_web)" -eq 1 ]
}

@test "the pipeline and its repository are drawn for clients" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -c '.nodes[] | select(.id == "pipeline_web") | [.label, .detail, .audience]' <<< "$output")" = '["web pipeline","CodePipeline","client"]' ]
  [ "$(jq -c '.nodes[] | select(.id == "repository_example_org_example_app") | [.label, .detail, .audience]' <<< "$output")" = '["example-org/example-app","Git repository","client"]' ]
  [ "$(jq -r '.edges[] | select(.from == "repository_example_org_example_app" and .to == "pipeline_web") | .label' <<< "$output")" = "main" ]
  run grep -q 'codestar-connections' <<< "$output"
  assert_failure 1
  run graph "$V2/full"
  run diagram_filter_audience client <<< "$output"
  assert_success
  [ "$(shown_edge_count example-org/example-app "web pipeline")" -eq 1 ]
  [ "$(shown_edge_count "web pipeline" web)" -eq 1 ]
  [ "$(jq '[.nodes[] | select(.kind | IN("codebuild", "ecr"))] | length' <<< "$output")" -eq 0 ]
}

@test "a pipeline whose description is missing is drawn without a repository" {
  raw_copy
  rm "$SANDBOX/raw/codepipeline-$PREFIX-ecs-service-web.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.nodes[] | select(.id == "pipeline_web")] | length' <<< "$output")" -eq 1 ]
  [ "$(jq '[.nodes[] | select(.kind == "repository")] | length' <<< "$output")" -eq 0 ]
}

@test "network groups and engineer-only inventory nodes" {
  run graph "$V2/full"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "subnet_tier_public") | .detail' <<< "$output")" = "2 AZs" ]
  [ "$(jq -r '.nodes[] | select(.id == "subnet_tier_private") | .group' <<< "$output")" = "vpc_main" ]
  [ "$(jq -r '.nodes[] | select(.id == "bastion_main") | .group' <<< "$output")" = "subnet_tier_public" ]
  [ "$(jq -r '.nodes[] | select(.id == "nat_main") | .group' <<< "$output")" = "subnet_tier_public" ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_service_web") | .group' <<< "$output")" = "ecs_cluster_main" ]
  [ "$(jq '[.nodes[] | select(.kind | IN("lambda", "bastion", "utilities_cluster", "nat", "vpc", "subnet_tier")) | .audience == "engineer"] | all' <<< "$output")" = "true" ]
  [ "$(jq '[.nodes[] | select(.kind == "utilities_cluster")] | length' <<< "$output")" -eq 1 ]
}

@test "client view has no identifiers" {
  run graph "$V2/full"
  assert_success
  run diagram_filter_audience client <<< "$output"
  assert_success
  [ "$(jq '.nodes | length' <<< "$output")" -gt 5 ]
  run grep -Ef "$FORBIDDEN" <<< "$output"
  assert_failure 1
}

@test "minimal fixture builds" {
  run graph "$V2/minimal"
  assert_success
  [ "$(jq -c '[.nodes[].id] | sort' <<< "$output")" = '["ecs_cluster_main","ecs_service_worker"]' ]
  [ "$(jq -c '.edges' <<< "$output")" = "[]" ]
}

@test "daemon services are not drawn" {
  raw_copy
  add_service datadog-agent '.schedulingStrategy = "DAEMON" | .loadBalancers = []'
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.nodes[] | select(.id | test("datadog"))] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.edges[] | select((.from + .to) | test("datadog"))] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.nodes[] | select(.kind == "ecs_service")] | length' <<< "$output")" -eq 2 ]
}

@test "draining and inactive services are not drawn" {
  raw_copy
  add_service old-web '.status = "DRAINING"'
  add_service older-web '.status = "INACTIVE"'
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.nodes[] | select(.id | test("old"))] | length' <<< "$output")" -eq 0 ]
  [ "$(jq '[.edges[] | select((.from + .to) | test("old"))] | length' <<< "$output")" -eq 0 ]
}

@test "ids drop long digit runs so client ids carry no account number" {
  raw_copy
  add_buckets foo-uploads-123456789012
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.nodes[] | select(.id == "s3_foo_uploads")] | length' <<< "$output")" -eq 1 ]
  run diagram_filter_audience client <<< "$output"
  assert_success
  run grep -Ef "$FORBIDDEN" <<< "$output"
  assert_failure 1
}

@test "colliding ids are suffixed and edges follow them" {
  raw_copy
  add_buckets a-b a.b
  jq '.DistributionConfig.Origins.Items += [.DistributionConfig.Origins.Items[1] | .Id = "a.b-custom-bucket" | .DomainName = "a.b.s3.eu-west-2.amazonaws.com"]' \
    "$V2/full/cloudfront-E1A2B3C4D5E6F7.json" > "$SANDBOX/raw/cloudfront-E1A2B3C4D5E6F7.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "s3_a_b") | .attrs.bucket' <<< "$output")" = "a-b" ]
  [ "$(jq -r '.nodes[] | select(.id == "s3_a_b_2") | .attrs.bucket' <<< "$output")" = "a.b" ]
  [ "$(edge_count cloudfront_web s3_a_b_2)" -eq 1 ]
  [ "$(edge_count cloudfront_web s3_a_b)" -eq 0 ]
}

@test "minimal client view has no identifiers" {
  run graph "$V2/minimal"
  assert_success
  run diagram_filter_audience client <<< "$output"
  assert_success
  [ "$(jq '.nodes | length' <<< "$output")" -gt 0 ]
  run grep -Ef "$FORBIDDEN" <<< "$output"
  assert_failure 1
}

@test "rejects a missing raw directory" {
  run --separate-stderr diagram_v2_graph -i example-infra -e staging -d "$SANDBOX/nope"
  assert_failure 1
  assert_stderr_contains "nope"
}
