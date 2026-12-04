#!/usr/bin/env bats

load ../test_helper
load ../diagram_v1_helper

setup() {
  setup_sandbox
  use_stubs
  load_all_functions
  export QUIET_MODE=1
  use_diagram_v1_config
  V1="$DALMATIAN_ROOT/test/fixtures/diagram/v1"
  RAW="$SANDBOX/raw"
  mkdir -p "$RAW"
}

fetch() {
  diagram_v1_fetch -i example-infra -e staging -d "$RAW"
}

@test "diagram_v1_fetch writes the raw fixture" {
  stub_diagram_v1_estate
  run fetch
  assert_success
  [ "$(cd "$RAW" && find . -type f | sort)" = "$(cd "$V1/raw" && find . -type f | sort)" ]
  local file
  for file in "$V1"/raw/*.json
  do
    [ "$(jq -S . "$RAW/$(basename "$file")")" = "$(jq -S . "$file")" ] || fail "$(basename "$file") differs"
  done
}

@test "diagram_v1_fetch computes identifiers from the v1 Terraform rules" {
  stub_diagram_v1_estate
  run fetch
  assert_success
  local h
  h="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)"
  assert_call_args aws ecs describe-clusters --clusters example-infra-staging example-infra-staging-workers --output json
  assert_call_args aws ecs describe-services --cluster example-infra-staging --services api web web-sidekiq-worker --output json
  assert_call_args aws ecs describe-services --cluster example-infra-staging-workers --services worker --output json
  assert_call_args aws elbv2 describe-load-balancers --names example-infra-staging-shared --output json
  assert_call_args aws elbv2 describe-load-balancers --names example-infra-staging-api --output json
  assert_call_args aws rds describe-db-instances --db-instance-identifier exampleinframainstaging --output json
  assert_call_args aws rds describe-db-clusters --db-cluster-identifier exampleinfrareportingstaging --output json
  assert_call_args aws elasticache describe-replication-groups --replication-group-id "$h-$(diagram_v1_hash cache)" --output json
  assert_call_args aws elasticache describe-replication-groups --replication-group-id "$h-$(diagram_v1_hash sessions)-valkey" --output json
  assert_call_args aws opensearch describe-domain --domain-name "$h-$(diagram_v1_hash search)" --output json
  assert_call_args aws s3api get-bucket-location --bucket example-infra-uploads --output json
  assert_call_args aws cloudfront list-distributions --output json
  assert_call_args aws wafv2 list-web-acls --scope REGIONAL --output json
  assert_call_args aws wafv2 list-web-acls --scope REGIONAL --next-marker M1 --output json
  assert_call_args aws codepipeline get-pipeline --name example-infra-web-staging-build-and-deploy --output json
  assert_call_args aws codepipeline get-pipeline --name example-infra-api-staging-build-and-deploy --output json
  assert_call_args aws efs describe-file-systems --output json
  assert_call_args aws wafv2 list-web-acls --scope CLOUDFRONT --region us-east-1 --output json
}

@test "diagram_v1_fetch never looks up what the environment does not run" {
  stub_diagram_v1_estate
  run fetch
  assert_success
  refute_stub_called_with "admin"
  refute_stub_called_with "logspout"
  refute_stub_called_with "decoy"
  # web is behind the shared load balancer and worker has no port, so
  # neither has one of its own; worker is not built by a pipeline
  refute_stub_called_with "--names example-infra-staging-web"
  refute_stub_called_with "--names example-infra-staging-worker"
  refute_stub_called_with "example-infra-worker-staging-build-and-deploy"
}

@test "diagram_v1_fetch records each declared resource it cannot find" {
  stub_diagram_v1_estate
  stub_diagram_v1_rds_missing
  stub_diagram_v1_not_found aws-s3api-get_bucket_location-bucket-example_infra_uploads NoSuchBucket
  run fetch
  assert_success
  [ "$(jq -c . "$RAW/missing.json")" = '[{"kind":"rds","name":"main"},{"kind":"s3","name":"example-infra-uploads"}]' ]
  [ ! -e "$RAW/rds-main.json" ]
  [ ! -e "$RAW/s3-example-infra-uploads.json" ]
}

@test "diagram_v1_fetch records missing clusters, services, distributions and Web ACLs" {
  stub_diagram_v1_estate
  stub_response aws-ecs-describe_clusters <<'JSON'
{"clusters": [{"clusterName": "example-infra-staging", "status": "ACTIVE"}],
 "failures": [{"arn": "arn:aws:ecs:eu-west-2:123456789012:cluster/example-infra-staging-workers", "reason": "MISSING"}]}
JSON
  stub_response aws-ecs-describe_services-cluster-example_infra_staging <<'JSON'
{"services": [{"serviceName": "web", "status": "ACTIVE", "schedulingStrategy": "REPLICA"},
              {"serviceName": "api", "status": "INACTIVE", "schedulingStrategy": "REPLICA"}], "failures": []}
JSON
  stub_response aws-cloudfront-list_distributions '{"DistributionList": {"Items": []}}'
  stub_response aws-wafv2-list_web_acls-scope-REGIONAL '{"WebACLs": []}'
  run fetch
  assert_success
  [ "$(jq -c . "$RAW/missing.json")" = "$(jq -c . <<'JSON'
[{"kind":"cloudfront","name":"web"},{"kind":"ecs_cluster","name":"example-infra-staging-workers"},
 {"kind":"ecs_service","name":"api"},{"kind":"ecs_service","name":"web-sidekiq-worker"},{"kind":"waf","name":"main"}]
JSON
)" ]
  refute_stub_called_with "--cluster example-infra-staging-workers"
  refute_stub_called_with "--scope CLOUDFRONT"
}

@test "diagram_v1_fetch looks up the build chain, network, security groups, DNS and Cognito by their Terraform names" {
  stub_diagram_v1_estate
  run fetch
  assert_success
  assert_call_args aws codebuild batch-get-projects --names example-infra-web-staging-codebuild --output json
  assert_call_args aws ecr describe-repositories --repository-names example-infra-api-staging --output json
  refute_stub_called_with "example-infra-worker-staging"
  assert_call_args aws ec2 describe-vpcs --filters Name=tag:Name,Values=example-infra-ecs-staging-ecs-vpc --output json
  assert_call_args aws ec2 describe-subnets --filters Name=vpc-id,Values=vpc-0a1b2c3d4e5f60718 --output json
  assert_call_args aws ec2 describe-nat-gateways --filter Name=vpc-id,Values=vpc-0a1b2c3d4e5f60718 Name=state,Values=available --output json
  assert_call_args aws ec2 describe-security-groups \
    --filters Name=group-name,Values=ecs-sg-example-infra-staging,ecs-sg-example-infra-staging-workers --output json
  assert_call_args aws ec2 describe-security-groups \
    --filters Name=group-id,Values=sg-0aaaaaaaaaaaaaaa1,sg-0abcdef1234567890 --output json
  assert_call_args aws route53 list-hosted-zones-by-name --dns-name staging.example-infra.dalmatian.example.com --max-items 1 --output json
  assert_call_args aws cognito-idp list-user-pools --max-results 60 --output json
}

@test "diagram_v1_fetch takes an environment's own root domain zone" {
  yq -i '.infrastructures["example-infra"].environments.staging.root_domain_zone = "other.example.com"' "$DALMATIAN_CONFIG_PATH"
  stub_diagram_v1_estate
  run fetch
  assert_success
  assert_stub_called_with "route53 list-hosted-zones-by-name --dns-name staging.example-infra.other.example.com"
  [ "$(jq -c . "$RAW/missing.json")" = '[{"kind":"hosted_zone","name":"staging.example-infra.other.example.com"}]' ]
}

@test "diagram_v1_fetch skips Cognito unless the environment enables it" {
  yq -i 'del(.infrastructures["example-infra"].environments.staging.enable_cognito_auth)' "$DALMATIAN_CONFIG_PATH"
  stub_diagram_v1_estate
  run fetch
  assert_success
  refute_stub_called_with "cognito-idp"
  [ ! -e "$RAW/cognito.json" ]
}

@test "diagram_v1_fetch records a missing build chain, VPC, hosted zone and user pool" {
  stub_diagram_v1_estate
  stub_response aws-codebuild-batch_get_projects-names-example_infra_web_staging_codebuild \
    '{"projects": [], "projectsNotFound": ["example-infra-web-staging-codebuild"]}'
  stub_diagram_v1_not_found aws-ecr-describe_repositories-repository_names-example_infra_api_staging RepositoryNotFoundException
  stub_response aws-ec2-describe_vpcs-filters-Name_tag_Name_Values_example_infra_ecs_staging_ecs_vpc '{"Vpcs": []}'
  stub_response aws-route53-list_hosted_zones_by_name '{"HostedZones": []}'
  stub_response aws-cognito_idp-list_user_pools '{"UserPools": []}'
  run fetch
  assert_success
  [ "$(jq -c . "$RAW/missing.json")" = "$(jq -c . <<'JSON'
[{"kind":"codebuild","name":"web"},{"kind":"cognito","name":"example-infra-ecs-staging-ecs-auth"},
 {"kind":"ecr","name":"api"},{"kind":"hosted_zone","name":"staging.example-infra.dalmatian.example.com"},
 {"kind":"vpc","name":"example-infra-ecs-staging-ecs-vpc"}]
JSON
)" ]
  refute_stub_called_with "describe-subnets"
  refute_stub_called_with "describe-nat-gateways"
  [ ! -e "$RAW/ecr-api.json" ]
}

@test "diagram_v1_fetch asks for services ten at a time" {
  local yml="$DALMATIAN_CONFIG_PATH" i
  for i in $(seq -w 1 11)
  do
    yq -i ".infrastructures[\"example-infra\"].services += [{\"name\": \"svc$i\"}]" "$yml"
  done
  stub_diagram_v1_estate
  run fetch
  assert_success
  assert_call_args aws ecs describe-services --cluster example-infra-staging --services api svc01 svc02 svc03 svc04 svc05 svc06 svc07 svc08 svc09 --output json
  assert_call_args aws ecs describe-services --cluster example-infra-staging --services svc10 svc11 web web-sidekiq-worker --output json
  [ -e "$RAW/ecs-services-main-1.json" ]
  [ -e "$RAW/ecs-services-main-2.json" ]
}

@test "diagram_v1_fetch records declared workers, load balancers, pipelines and EFS it cannot find" {
  stub_diagram_v1_estate
  jq '.services |= map(select(.serviceName != "web-sidekiq-worker"))' \
    "$V1/raw/ecs-services-main-1.json" > "$SANDBOX/services.json"
  stub_response aws-ecs-describe_services-cluster-example_infra_staging < "$SANDBOX/services.json"
  stub_diagram_v1_not_found aws-elbv2-describe_load_balancers-names-example_infra_staging_api LoadBalancerNotFound
  stub_diagram_v1_not_found aws-codepipeline-get_pipeline-name-example_infra_web_staging_build_and_deploy PipelineNotFoundException
  stub_response aws-efs-describe_file_systems '{"FileSystems": []}'
  run fetch
  assert_success
  [ "$(jq -c . "$RAW/missing.json")" = "$(jq -c . <<'JSON'
[{"kind":"codepipeline","name":"web"},{"kind":"ecs_service","name":"web-sidekiq-worker"},
 {"kind":"efs","name":"example-infra-staging-shared-storage-efs"},{"kind":"service_loadbalancer","name":"api"}]
JSON
)" ]
  [ ! -e "$RAW/missing.tsv" ]
}

@test "diagram_v1_fetch names clusters after the infrastructure's cluster name" {
  yq -i '.infrastructures["example-infra"].cluster.name = "example-cluster"' "$DALMATIAN_CONFIG_PATH"
  stub_diagram_v1_estate
  run fetch
  assert_success
  assert_call_args aws ecs describe-clusters --clusters example-cluster-staging example-cluster-staging-workers --output json
  # Everything else is still named after the infrastructure
  assert_call_args aws rds describe-db-instances --db-instance-identifier exampleinframainstaging --output json
  assert_call_args aws elbv2 describe-load-balancers --names example-infra-staging-shared --output json
}

@test "diagram_v1_fetch keeps each cluster's services apart when cluster names slug alike" {
  local yml="$DALMATIAN_CONFIG_PATH" cluster service
  # "main" is also the default cluster's key, and a-b and a_b slug the same
  set -- main svc-one a-b svc-two a_b svc-three
  while [ "$#" -gt 0 ]
  do
    cluster="$1" service="$2"
    shift 2
    yq -i ".infrastructures[\"example-infra\"].environments.staging.extra_ecs_clusters += [{\"name\": \"$cluster\"}]" "$yml"
    yq -i ".infrastructures[\"example-infra\"].services += [{\"name\": \"$service\", \"launch_on_cluster\": \"$cluster\"}]" "$yml"
    # Stub keys fold - and _ together, so the service name tells them apart
    stub_response "aws-ecs-describe_services-cluster-example_infra_staging_${cluster//-/_}-services-${service//-/_}" \
      "{\"services\": [{\"serviceName\": \"$service\", \"status\": \"ACTIVE\"}]}"
  done
  stub_diagram_v1_estate
  stub_response aws-ecs-describe_clusters "$(jq -n '{clusters: [
    "", "-workers", "-main", "-a-b", "-a_b"
    | {clusterName: "example-infra-staging\(.)", status: "ACTIVE"}]}')"
  run fetch
  assert_success
  [ "$(jq -r '.services[].serviceName' "$RAW/ecs-services-main-1.json" | sort | paste -sd ' ' -)" = "api web web-sidekiq-worker" ]
  [ "$(jq -r '.services[].serviceName' "$RAW/ecs-services-main_2-1.json")" = "svc-one" ]
  [ "$(jq -r '.services[].serviceName' "$RAW/ecs-services-a_b-1.json")" = "svc-two" ]
  [ "$(jq -r '.services[].serviceName' "$RAW/ecs-services-a_b_2-1.json")" = "svc-three" ]
}

@test "diagram_v1_fetch ignores a top-level name for clusters" {
  yq -i '.infrastructures["example-infra"].name = "example-cluster"' "$DALMATIAN_CONFIG_PATH"
  stub_diagram_v1_estate
  run fetch
  assert_success
  assert_call_args aws ecs describe-clusters --clusters example-infra-staging example-infra-staging-workers --output json
}

@test "diagram_v1_fetch reports a not-found it did not expect" {
  stub_diagram_v1_estate
  stub_diagram_v1_not_found aws-ecs-describe_services-cluster-example_infra_staging_workers ClusterNotFoundException
  run --separate-stderr fetch
  assert_failure
  assert_stderr_contains "aws ecs describe-services failed"
  assert_stderr_contains "ClusterNotFoundException"
}

@test "diagram_v1_fetch records a load balancer name too long to exist without looking it up" {
  # example-infra-staging- is 22 characters, so a name over 10 is too long
  yq -i '.infrastructures["example-infra"].shared_loadbalancer[0].name = "much-too-long" |
    .infrastructures["example-infra"].services += [{"name": "longer-service", "container_port": 80}]' "$DALMATIAN_CONFIG_PATH"
  stub_diagram_v1_estate
  run fetch
  assert_success
  refute_stub_called_with "much-too-long"
  refute_stub_called_with "--names example-infra-staging-longer-service"
  [ "$(jq -c '[.[] | select(.kind | endswith("loadbalancer"))]' "$RAW/missing.json")" = '[{"kind":"service_loadbalancer","name":"longer-service"},{"kind":"shared_loadbalancer","name":"much-too-long"}]' ]
}

@test "diagram_v1_fetch fails on an AWS error that is not a not-found" {
  stub_diagram_v1_estate
  stub_diagram_v1_rds_denied
  run --separate-stderr fetch
  assert_failure
  assert_stderr_contains "AccessDenied"
  assert_stderr_contains "rds:DescribeDBInstances"
  [ ! -e "$RAW/missing.json" ]
}

@test "diagram_v1_fetch makes no write calls and uses bare aws" {
  stub_diagram_v1_estate
  run fetch
  assert_success
  if grep -E 'create-|update-|delete-|put-|modify-|tag-resource' "$DALMATIAN_STUB_LOG"
  then
    fail "write call made"
  fi
  if grep -v '^aws ' "$DALMATIAN_STUB_LOG"
  then
    fail "call other than aws"
  fi
  refute_stub_called_with "--profile"
}

@test "diagram_v1_fetch fails for an infrastructure missing from the config" {
  run --separate-stderr diagram_v1_fetch -i no-such-infra -e staging -d "$RAW"
  assert_failure
  assert_stderr_contains "no-such-infra"
  [ ! -s "$DALMATIAN_STUB_LOG" ]
}

@test "diagram_v1_fetch fails for an environment the infrastructure does not have" {
  run --separate-stderr diagram_v1_fetch -i example-infra -e qa -d "$RAW"
  assert_failure
  assert_stderr_contains "qa"
  [ ! -s "$DALMATIAN_STUB_LOG" ]
}

@test "diagram_v1_fetch usage" {
  run --separate-stderr diagram_v1_fetch -i example-infra
  assert_failure
  assert_stderr_contains "Usage: diagram_v1_fetch"
}

@test "diagram_v1_fetch_save saves one object and nothing on failure" {
  stub_response aws-rds-describe_db_instances '{"DBInstances": [{"DBInstanceIdentifier": "a"}]}'
  run diagram_v1_fetch_save -o "$RAW/ok.json" -- rds describe-db-instances
  assert_success
  assert_call_args aws rds describe-db-instances --output json
  [ "$(jq -c . "$RAW/ok.json")" = '{"DBInstances":[{"DBInstanceIdentifier":"a"}]}' ]

  local body
  for body in "" '{"a": ' '{} {}' '[]'
  do
    stub_response aws-rds-describe_db_clusters "$body"
    run diagram_v1_fetch_save -o "$RAW/bad.json" -- rds describe-db-clusters
    assert_failure
  done
  stub_response aws-rds-describe_db_clusters '{}'
  stub_exit aws-rds-describe_db_clusters 254
  run diagram_v1_fetch_save -o "$RAW/bad.json" -- rds describe-db-clusters
  assert_failure
  [ "$(cd "$RAW" && find . -type f | sort)" = "./ok.json" ]
}

@test "diagram_v1_fetch_save returns 2 and records a not-found" {
  stub_diagram_v1_not_found aws-rds-describe_db_instances DBInstanceNotFound
  run --separate-stderr diagram_v1_fetch_save -o "$RAW/rds.json" -m "rds"$'\t'"main" -- rds describe-db-instances
  assert_failure 2
  [ -z "$stderr" ]
  [ ! -e "$RAW/rds.json" ]
  [ "$(cat "$RAW/missing.tsv")" = "rds"$'\t'"main" ]
}

@test "diagram_v1_fetch_save without -m reports a not-found as an error" {
  stub_diagram_v1_not_found aws-ecs-describe_services ClusterNotFoundException
  run --separate-stderr diagram_v1_fetch_save -o "$RAW/ecs.json" -- ecs describe-services
  assert_failure 1
  assert_stderr_contains "ClusterNotFoundException"
  [ -z "$(find "$RAW" -type f)" ]
}

@test "diagram_v1_fetch_save reports any other AWS error and returns 1" {
  local key=aws-rds-describe_db_instances
  stub_exit "$key" 254
  stub_stderr "$key" "An error occurred (AccessDenied) when calling the DescribeDBInstances operation: denied"
  run --separate-stderr diagram_v1_fetch_save -o "$RAW/rds.json" -m "rds"$'\t'"main" -- rds describe-db-instances
  assert_failure 1
  assert_stderr_contains "aws rds describe-db-instances failed"
  assert_stderr_contains "AccessDenied"
  [ ! -e "$RAW/missing.tsv" ]
  [ -z "$(find "$RAW" -type f)" ]
}

@test "diagram_v1_fetch_save -P follows NextMarker and joins the pages" {
  stub_response aws-wafv2-list_web_acls '{"WebACLs": [{"Name": "a"}], "NextMarker": "M1"}'
  stub_response aws-wafv2-list_web_acls-next_marker-M1 '{"WebACLs": [{"Name": "b"}], "NextMarker": "M2"}'
  stub_response aws-wafv2-list_web_acls-next_marker-M2 '{"WebACLs": [{"Name": "c"}]}'
  run diagram_v1_fetch_save -o "$RAW/p.json" -P -- wafv2 list-web-acls
  assert_success
  [ "$(jq -c . "$RAW/p.json")" = '{"WebACLs":[{"Name":"a"},{"Name":"b"},{"Name":"c"}]}' ]
  assert_call_args aws wafv2 list-web-acls --next-marker M2 --output json
}

@test "diagram_v1_fetch_save -P fails rather than save a truncated list after 100 pages" {
  # every page, including those fetched with a marker, says there is another
  stub_response aws-wafv2-list_web_acls '{"WebACLs": [{"Name": "a"}], "NextMarker": "M1"}'
  run --separate-stderr diagram_v1_fetch_save -o "$RAW/p.json" -P -- wafv2 list-web-acls
  assert_failure 1
  assert_stderr_contains "aws wafv2 list-web-acls returned more than 100 pages"
  [ ! -e "$RAW/p.json" ]
  [ ! -e "$RAW/missing.tsv" ]
}

@test "diagram_v1_fetch_save filters with -f and -a before saving" {
  stub_response aws-wafv2-list_web_acls '{"WebACLs": [{"Name": "keep"}, {"Name": "drop"}]}'
  # $names is a jq variable
  # shellcheck disable=SC2016
  run diagram_v1_fetch_save -o "$RAW/f.json" -f '{WebACLs: [.WebACLs[]? | select(.Name | IN($names[]))]}' -a '["keep"]' -- wafv2 list-web-acls
  assert_success
  [ "$(jq -c . "$RAW/f.json")" = '{"WebACLs":[{"Name":"keep"}]}' ]
}

@test "diagram_v1_fetch_save usage" {
  run --separate-stderr diagram_v1_fetch_save -- rds describe-db-instances
  assert_failure
  assert_stderr_contains "Usage: diagram_v1_fetch_save"
}
