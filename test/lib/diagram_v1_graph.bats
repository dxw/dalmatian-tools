#!/usr/bin/env bats

load ../test_helper
load ../diagram_v1_helper

setup() {
  setup_sandbox
  load_all_functions
  V1="$DALMATIAN_ROOT/test/fixtures/diagram/v1"
  FORBIDDEN="$DALMATIAN_ROOT/data/diagram/client-forbidden.regex"
}

graph() {
  diagram_v1_graph -i example-infra -e staging -d "$1"
}

# Copy the raw fixture so a test can alter one response
raw_copy() {
  cp -R "$V1/raw" "$SANDBOX/raw"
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

node_count() {
  jq --arg id "$1" '[.nodes[] | select(.id == $id)] | length' <<< "$output"
}

@test "builds the expected graph" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$V1/full-graph.json")" ]
}

@test "node ids are local identifiers and edges join existing nodes" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq '[.nodes[].id | test("^[a-z0-9_]+$")] | all' <<< "$output")" = "true" ]
  [ "$(jq '[.nodes[].id] | length == (unique | length)' <<< "$output")" = "true" ]
  [ "$(jq '[.nodes[].id] as $ids | [.edges[] | select(([.from, .to] - $ids | length) > 0)] | length' <<< "$output")" -eq 0 ]
}

@test "in_use_by edges only between live nodes" {
  # ghost is in the cache's and the shared load balancer's in_use_by but is
  # not a service; api's opensearch edge goes once the domain is gone
  raw_copy
  rm "$SANDBOX/raw/opensearch-search.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(edge_count ecs_service_web elasticache_cache)" -eq 1 ]
  [ "$(edge_count ecs_service_api elasticache_sessions)" -eq 1 ]
  [ "$(edge_count alb_shared_shared ecs_service_web)" -eq 1 ]
  [ "$(jq '[.edges[] | select(.to == "opensearch_search" or (.from + .to | test("ghost")))] | length' <<< "$output")" -eq 0 ]
  [ "$(node_count opensearch_search)" -eq 0 ]
}

@test "a store whose service is not live keeps no edge" {
  raw_copy
  jq '.services |= map(select(.serviceName != "api"))' "$V1/raw/ecs-services-main-1.json" > "$SANDBOX/raw/ecs-services-main-1.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count ecs_service_api)" -eq 0 ]
  [ "$(node_count elasticache_sessions)" -eq 1 ]
  [ "$(jq '[.edges[] | select(.to == "elasticache_sessions" or .from == "alb_api")] | length' <<< "$output")" -eq 0 ]
}

@test "missing rds is not drawn" {
  run graph "$V1/raw-missing-rds"
  assert_success
  [ "$(node_count rds_main)" -eq 0 ]
  [ "$(jq '[.edges[] | select(.to == "rds_main")] | length' <<< "$output")" -eq 0 ]
  [ "$(node_count aurora_reporting)" -eq 1 ]
}

@test "extra ecs cluster appears as a group" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "ecs_cluster_workers") | .kind' <<< "$output")" = "ecs_cluster" ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_service_worker") | .group' <<< "$output")" = "ecs_cluster_workers" ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_service_web") | .group' <<< "$output")" = "ecs_cluster_main" ]
}

@test "clusters follow the infrastructure's cluster name" {
  raw_copy
  jq '.cluster.name = "example-cluster"' "$V1/raw/config.json" > "$SANDBOX/raw/config.json"
  sed 's/example-infra-staging/example-cluster-staging/g' "$V1/raw/ecs-clusters.json" > "$SANDBOX/raw/ecs-clusters.json"
  local file
  for file in ecs-services-main-1 ecs-services-workers-1
  do
    sed 's/example-infra-staging/example-cluster-staging/g' "$V1/raw/$file.json" > "$SANDBOX/raw/$file.json"
  done
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "ecs_cluster_workers") | .detail' <<< "$output")" = "example-cluster-staging-workers" ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_service_worker") | .group' <<< "$output")" = "ecs_cluster_workers" ]
  [ "$(node_count ecs_service_web)" -eq 1 ]
}

@test "a service on a cluster that is not live is not drawn" {
  raw_copy
  jq '.clusters |= map(select(.clusterName != "example-infra-staging-workers"))' "$V1/raw/ecs-clusters.json" > "$SANDBOX/raw/ecs-clusters.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count ecs_cluster_workers)" -eq 0 ]
  [ "$(node_count ecs_service_worker)" -eq 0 ]
}

@test "draws only ACTIVE, non-DAEMON services the config declares" {
  raw_copy
  jq '.services += [
      (.services[0] | .serviceName = "admin"),
      (.services[0] | .serviceName = "logspout" | .schedulingStrategy = "DAEMON"),
      (.services[0] | .serviceName = "stray")]
    | .services |= map(if .serviceName == "web" then .status = "DRAINING" else . end)' \
    "$V1/raw/ecs-services-main-1.json" > "$SANDBOX/raw/ecs-services-main-1.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -c '[.nodes[] | select(.kind == "ecs_service") | .id]' <<< "$output")" = '["ecs_service_api","ecs_service_web_sidekiq_worker","ecs_service_worker"]' ]
}

@test "decoy infrastructure is absent" {
  # Responses that slipped past the fetch's filters still draw nothing
  raw_copy
  jq --slurpfile all "$V1/stub/cloudfront-list-distributions.json" '.Items = $all[0].DistributionList.Items' \
    "$V1/raw/cloudfront.json" > "$SANDBOX/raw/cloudfront.json"
  jq -s '{WebACLs: (map(.WebACLs[]))}' "$V1"/stub/wafv2-list-web-acls-regional-page-*.json > "$SANDBOX/raw/wafv2-regional.json"
  jq --slurpfile all "$V1/stub/efs-describe-file-systems.json" '.FileSystems = $all[0].FileSystems' \
    "$V1/raw/efs.json" > "$SANDBOX/raw/efs.json"
  cp "$V1/stub/wafv2-list-web-acls-cloudfront.json" "$SANDBOX/raw/wafv2-cloudfront.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -S . <<< "$output")" = "$(jq -S . "$V1/full-graph.json")" ]
  run grep -q decoy <<< "$output"
  assert_failure 1
}

@test "the shared load balancer is one of the infrastructure's own, drawn for clients" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '.nodes[] | select(.id == "alb_shared_shared") | [.kind, .audience, .label, .detail, has("client")]' <<< "$output")" = '["alb","client","Load balancer","Shared load balancer",false]' ]
  run diagram_filter_audience client <<< "$output"
  assert_success
  [ "$(jq -r '.nodes[] | select(.detail == "Shared load balancer") | .kind' <<< "$output")" = "alb" ]
  [ "$(shown_edge_count www.example.com "Shared load balancer")" -eq 1 ]
}

@test "workers are drawn in their cluster with no load balancer and their service's stores" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '.nodes[] | select(.id == "ecs_service_web_sidekiq_worker") | [.kind, .label, .group]' <<< "$output")" = '["ecs_service","web-sidekiq-worker","ecs_cluster_main"]' ]
  [ "$(jq '[.edges[] | select(.to == "ecs_service_web_sidekiq_worker")] | length' <<< "$output")" -eq 0 ]
  [ "$(edge_count ecs_service_web_sidekiq_worker rds_main)" -eq 1 ]
  [ "$(edge_count ecs_service_web_sidekiq_worker elasticache_cache)" -eq 1 ]
  [ "$(edge_count ecs_service_web_sidekiq_worker s3_example_infra_uploads)" -eq 1 ]
  [ "$(edge_count ecs_service_web_sidekiq_worker aurora_reporting)" -eq 0 ]
}

@test "a missing worker is not drawn" {
  raw_copy
  jq '.services |= map(select(.serviceName != "web-sidekiq-worker"))' "$V1/raw/ecs-services-main-1.json" > "$SANDBOX/raw/ecs-services-main-1.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count ecs_service_web_sidekiq_worker)" -eq 0 ]
  [ "$(node_count ecs_service_web)" -eq 1 ]
}

@test "EFS is shared file storage for the services on the main cluster" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '.nodes[] | select(.id == "efs_main") | [.kind, .audience, .label]' <<< "$output")" = '["efs","client","Shared file storage"]' ]
  [ "$(jq -c '[.edges[] | select(.to == "efs_main") | .from]' <<< "$output")" = '["ecs_service_api","ecs_service_web","ecs_service_web_sidekiq_worker"]' ]
}

@test "EFS is not drawn when the environment does not enable it" {
  raw_copy
  jq '.environments.staging.enable_efs = "false"' "$V1/raw/config.json" > "$SANDBOX/raw/config.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count efs_main)" -eq 0 ]
}

@test "pipelines are drawn for clients, deploy their service and build from their repository" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '[.nodes[] | select(.kind == "pipeline") | [.id, .label, .audience]]' <<< "$output")" = '[["pipeline_api","api pipeline","client"],["pipeline_web","web pipeline","client"]]' ]
  [ "$(edge_count pipeline_web ecs_service_web)" -eq 1 ]
  [ "$(edge_count pipeline_api ecs_service_api)" -eq 1 ]
  # Both pipelines build from one repository, on different branches
  [ "$(jq -c '[.nodes[] | select(.kind == "repository") | [.id, .label, .detail, .audience]]' <<< "$output")" = '[["repository_example_org_example_app","example-org/example-app","Git repository","client"]]' ]
  [ "$(jq -r '.edges[] | select(.from == "repository_example_org_example_app" and .to == "pipeline_web") | .label' <<< "$output")" = "main" ]
  [ "$(jq -r '.edges[] | select(.from == "repository_example_org_example_app" and .to == "pipeline_api") | .label' <<< "$output")" = "develop" ]
  # The connection ARN and the masked GitHub token never reach the graph
  run grep -Eq 'codestar-connections|OAuthToken|\*\*\*\*' <<< "$output"
  assert_failure 1
  run graph "$V1/raw"
  run diagram_filter_audience client <<< "$output"
  assert_success
  [ "$(jq '[.nodes[] | select(.kind == "pipeline" or .kind == "repository")] | length' <<< "$output")" -eq 3 ]
  [ "$(shown_edge_count "web pipeline" web)" -eq 1 ]
  [ "$(shown_edge_count example-org/example-app "web pipeline")" -eq 1 ]
}

@test "a pipeline with no git source has no repository" {
  raw_copy
  jq '.pipeline.stages[0].actions = []' "$V1/raw/codepipeline-api.json" > "$SANDBOX/raw/codepipeline-api.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count pipeline_api)" -eq 1 ]
  [ "$(jq '[.edges[] | select(.to == "pipeline_api")] | length' <<< "$output")" -eq 0 ]
  [ "$(node_count repository_example_org_example_app)" -eq 1 ]
}

@test "the build chain runs from each pipeline through CodeBuild and ECR to its service" {
  run graph "$V1/raw"
  assert_success
  [ "$(edge_count pipeline_web codebuild_web)" -eq 1 ]
  [ "$(edge_count codebuild_web ecr_web)" -eq 1 ]
  [ "$(edge_count ecr_web ecs_service_web)" -eq 1 ]
  [ "$(edge_count ecr_api ecs_service_api)" -eq 1 ]
  [ "$(jq -c '[.nodes[] | select(.kind == "codebuild" or .kind == "ecr") | [.id, .audience]]' <<< "$output")" = '[["codebuild_api","engineer"],["codebuild_web","engineer"],["ecr_api","engineer"],["ecr_web","engineer"]]' ]
}

@test "a missing CodeBuild project or ECR repository is not drawn" {
  raw_copy
  rm "$SANDBOX/raw/ecr-api.json"
  jq '.projects = [] | .projectsNotFound = ["example-infra-web-staging-codebuild"]' "$V1/raw/codebuild-web.json" > "$SANDBOX/raw/codebuild-web.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(node_count codebuild_web)" -eq 0 ]
  [ "$(node_count ecr_api)" -eq 0 ]
  [ "$(edge_count pipeline_web codebuild_web)" -eq 0 ]
  [ "$(edge_count pipeline_web ecs_service_web)" -eq 1 ]
}

@test "the VPC holds subnet tiers, with clusters, stores and load balancers inside them" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '.nodes[] | select(.id == "vpc_main") | [.detail, .audience]' <<< "$output")" = '["10.0.0.0/16","engineer"]' ]
  # The private tier spans the ecs and extra subnets; a subnet not named for
  # the workspace is ignored
  [ "$(jq -c '.nodes[] | select(.id == "subnet_tier_private") | [.label, .detail, .group, (.attrs.subnet_ids | length)]' <<< "$output")" = '["Private subnets","3 AZs","vpc_main",3]' ]
  [ "$(jq -r '.nodes[] | select(.id == "subnet_tier_public") | .detail' <<< "$output")" = "2 AZs" ]
  [ "$(jq -r '.nodes[] | select(.kind == "nat") | [.id, .group] | join(" ")' <<< "$output")" = "nat_main subnet_tier_public" ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_cluster_main") | .group' <<< "$output")" = "subnet_tier_private" ]
  [ "$(jq -r '.nodes[] | select(.id == "alb_shared_shared") | .group' <<< "$output")" = "subnet_tier_public" ]
  [ "$(jq -r '.nodes[] | select(.id == "rds_main") | .group' <<< "$output")" = "subnet_tier_private" ]
  [ "$(jq -r '.nodes[] | select(.kind == "s3") | .group' <<< "$output")" = "null" ]
  [ "$(jq '[.nodes[] | select(.kind | IN("vpc", "subnet_tier", "nat")) | .audience == "engineer"] | all' <<< "$output")" = "true" ]
}

@test "without the VPC nothing is grouped by subnet" {
  raw_copy
  rm "$SANDBOX/raw/vpc.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.nodes[] | select(.kind | IN("vpc", "subnet_tier", "nat"))] | length' <<< "$output")" -eq 0 ]
  [ "$(jq -r '.nodes[] | select(.id == "ecs_cluster_main") | .group' <<< "$output")" = "null" ]
}

@test "the hosted zone resolves the distributions and the Cognito user pool is drawn" {
  run graph "$V1/raw"
  assert_success
  [ "$(jq -c '.nodes[] | select(.kind == "dns") | [.id, .audience]' <<< "$output")" = '["dns_zone_1","client"]' ]
  [ "$(edge_count dns_zone_1 cloudfront_web)" -eq 1 ]
  [ "$(jq -c '.nodes[] | select(.kind == "cognito") | [.id, .label, .audience]' <<< "$output")" = '["cognito_main","User sign-in","client"]' ]
}

# Strip in_use_by from every data store in the raw config
without_in_use_by() {
  raw_copy
  jq '(.rds, .aurora, .elasticache_cluster, .opensearch_cluster) |= map(del(.in_use_by))' \
    "$V1/raw/config.json" > "$SANDBOX/raw/config.json"
}

@test "stores with in_use_by draw no inferred edges" {
  run graph "$V1/raw"
  assert_success
  [ "$(edge_count ecs_cluster_main rds_main)" -eq 0 ]
  [ "$(edge_count ecs_service_api rds_main)" -eq 0 ]
}

@test "RDS and Aurora without in_use_by are linked by the cluster security groups they allow in" {
  without_in_use_by
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -r '.edges[] | select(.from == "ecs_cluster_main" and .to == "rds_main") | [.label, .audience] | join(" ")' <<< "$output")" = "5432 engineer" ]
  [ "$(edge_count ecs_cluster_workers rds_main)" -eq 1 ]
  [ "$(jq -r '.edges[] | select(.from == "ecs_service_api" and .to == "rds_main") | [.label, .audience] | join(" ")' <<< "$output")" = "5432 client" ]
  [ "$(edge_count ecs_service_web_sidekiq_worker rds_main)" -eq 1 ]
  [ "$(edge_count ecs_service_worker rds_main)" -eq 1 ]
  # Aurora allows only the workers cluster in
  [ "$(edge_count ecs_cluster_workers aurora_reporting)" -eq 1 ]
  [ "$(edge_count ecs_cluster_main aurora_reporting)" -eq 0 ]
  [ "$(edge_count ecs_service_worker aurora_reporting)" -eq 1 ]
  [ "$(edge_count ecs_service_web aurora_reporting)" -eq 0 ]
}

@test "ElastiCache and OpenSearch without in_use_by are linked to every service, as their subnet rules allow" {
  without_in_use_by
  run graph "$SANDBOX/raw"
  assert_success
  local service
  for service in api web web_sidekiq_worker worker
  do
    [ "$(jq -r --arg s "ecs_service_$service" '.edges[] | select(.from == $s and .to == "elasticache_cache") | .label' <<< "$output")" = "6379" ]
    [ "$(jq -r --arg s "ecs_service_$service" '.edges[] | select(.from == $s and .to == "opensearch_search") | .label' <<< "$output")" = "443" ]
  done
  [ "$(edge_count ecs_cluster_workers elasticache_sessions)" -eq 1 ]
}

@test "without the security groups RDS and Aurora stay unlinked" {
  without_in_use_by
  rm "$SANDBOX/raw/security-groups-stores.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq '[.edges[] | select(.to == "rds_main" or .to == "aurora_reporting")] | length' <<< "$output")" -eq 0 ]
}

@test "database details keep the version series each engine numbers by" {
  raw_copy
  jq '.DBInstances[0] |= (.Engine = "mariadb" | .EngineVersion = "10.11.6")' "$V1/raw/rds-main.json" > "$SANDBOX/raw/rds-main.json"
  jq '.DBClusters[0] |= (.Engine = "aurora-mysql" | .EngineVersion = "8.0.mysql_aurora.3.04.0")' "$V1/raw/aurora-reporting.json" > "$SANDBOX/raw/aurora-reporting.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -r '.nodes[] | select(.id == "rds_main") | .detail' <<< "$output")" = "MariaDB 10.11" ]
  [ "$(jq -r '.nodes[] | select(.id == "aurora_reporting") | .detail' <<< "$output")" = "Aurora MySQL 8.0" ]
  run graph "$V1/raw"
  [ "$(jq -r '.nodes[] | select(.id == "rds_main") | .detail' <<< "$output")" = "PostgreSQL 16" ]
  [ "$(jq -r '.nodes[] | select(.id == "aurora_reporting") | .detail' <<< "$output")" = "Aurora PostgreSQL 15" ]
}

@test "repositories whose names slug alike keep their own nodes and edges" {
  raw_copy
  jq '.pipeline.stages[0].actions[0].configuration.Repo = "example_app"' "$V1/raw/codepipeline-api.json" > "$SANDBOX/raw/codepipeline-api.json"
  run graph "$SANDBOX/raw"
  assert_success
  [ "$(jq -c '[.nodes[] | select(.kind == "repository") | [.id, .label]]' <<< "$output")" = '[["repository_example_org_example_app","example-org/example-app"],["repository_example_org_example_app_2","example-org/example_app"]]' ]
  [ "$(edge_count repository_example_org_example_app pipeline_web)" -eq 1 ]
  [ "$(edge_count repository_example_org_example_app_2 pipeline_api)" -eq 1 ]
  [ "$(edge_count repository_example_org_example_app pipeline_api)" -eq 0 ]
}

@test "request path" {
  run graph "$V1/raw"
  assert_success
  [ "$(edge_count users_internet waf_cloudfront)" -eq 1 ]
  [ "$(edge_count waf_cloudfront cloudfront_web)" -eq 1 ]
  [ "$(edge_count cloudfront_web alb_shared_shared)" -eq 1 ]
  [ "$(edge_count users_internet cloudfront_web)" -eq 0 ]
  [ "$(edge_count users_internet waf_main)" -eq 1 ]
  [ "$(edge_count waf_main alb_api)" -eq 1 ]
  [ "$(edge_count alb_api ecs_service_api)" -eq 1 ]
}

@test "service_cloudfront WAF associations draw no edge the Terraform never makes" {
  run graph "$V1/raw"
  assert_success
  [ "$(edge_count waf_main cloudfront_web)" -eq 0 ]
}

@test "client view has no identifiers" {
  local dir
  for dir in "$V1/raw" "$V1/raw-missing-rds"
  do
    run graph "$dir"
    assert_success
    run diagram_filter_audience client <<< "$output"
    assert_success
    [ "$(jq '.nodes | length' <<< "$output")" -gt 0 ]
    run grep -Eq -f "$FORBIDDEN" <<< "$output"
    assert_failure 1
  done
}

@test "an empty raw directory gives an empty graph" {
  mkdir -p "$SANDBOX/empty"
  run graph "$SANDBOX/empty"
  assert_success
  [ "$(jq -c '[.nodes, .edges]' <<< "$output")" = '[[],[]]' ]
}

@test "rejects a missing raw directory" {
  run --separate-stderr graph "$SANDBOX/does-not-exist"
  assert_failure
  assert_stderr_contains "does not exist"
}
