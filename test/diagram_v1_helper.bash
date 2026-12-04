# shellcheck shell=bash
#
# Helpers for the v1 infrastructure diagram tests, loaded after test_helper.
# The v1 diagram reads test/fixtures/diagram/v1/dalmatian.yml as its config
# and calls bare `aws`, which use_stubs answers.

DIAGRAM_V1_FIXTURES="diagram/v1"

# First 5 hex of sha1, as the v1 Terraform hashes ElastiCache and
# OpenSearch names
diagram_v1_hash() {
  printf '%s' "$1" | sha1sum | head -c 5
}

# Point the v1 config at the diagram fixture
use_diagram_v1_config() {
  DALMATIAN_CONFIG_PATH="$SANDBOX/dalmatian.yml"
  export DALMATIAN_CONFIG_PATH
  install_fixture "$DIAGRAM_V1_FIXTURES/dalmatian.yml" "$DALMATIAN_CONFIG_PATH"
}

# Answer every call diagram_v1_fetch makes for example-infra staging so that
# it writes test/fixtures/diagram/v1/raw. Describe calls are served straight
# from that directory. The account-wide list calls (CloudFront
# distributions, Web ACLs, EFS file systems) are served from v1/stub, whose
# responses add decoy-infra's resources, so a fetch that forgets to filter
# them no longer reproduces the raw fixture. Hosted zones and Cognito user
# pools are listed the same way, so their stubs carry decoys too. The
# regional Web ACLs come in two pages, the decoy's first.
stub_diagram_v1_estate() {
  local raw="$DIAGRAM_V1_FIXTURES/raw" stub="$DIAGRAM_V1_FIXTURES/stub"
  local cache sessions search
  cache="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)-$(diagram_v1_hash cache)"
  sessions="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)-$(diagram_v1_hash sessions)-valkey"
  search="id-$(diagram_v1_hash example-infra)-$(diagram_v1_hash staging)-$(diagram_v1_hash search)"

  stub_response_file aws-ecs-describe_clusters "$raw/ecs-clusters.json"
  stub_response_file aws-ecs-describe_services-cluster-example_infra_staging "$raw/ecs-services-main-1.json"
  stub_response_file aws-ecs-describe_services-cluster-example_infra_staging_workers "$raw/ecs-services-workers-1.json"
  stub_response_file aws-elbv2-describe_load_balancers-names-example_infra_staging_shared "$raw/elbv2-shared-shared.json"
  stub_response_file aws-elbv2-describe_load_balancers-names-example_infra_staging_api "$raw/elbv2-service-api.json"
  stub_response_file aws-cloudfront-list_distributions "$stub/cloudfront-list-distributions.json"
  stub_response_file aws-wafv2-list_web_acls-scope-REGIONAL "$stub/wafv2-list-web-acls-regional-page-1.json"
  stub_response_file aws-wafv2-list_web_acls-scope-REGIONAL-next_marker-M1 "$stub/wafv2-list-web-acls-regional-page-2.json"
  stub_response_file aws-wafv2-list_web_acls-scope-CLOUDFRONT "$stub/wafv2-list-web-acls-cloudfront.json"
  stub_response_file aws-codepipeline-get_pipeline-name-example_infra_web_staging_build_and_deploy "$raw/codepipeline-web.json"
  stub_response_file aws-codepipeline-get_pipeline-name-example_infra_api_staging_build_and_deploy "$raw/codepipeline-api.json"
  stub_response_file aws-rds-describe_db_instances-db_instance_identifier-exampleinframainstaging "$raw/rds-main.json"
  stub_response_file aws-rds-describe_db_clusters-db_cluster_identifier-exampleinfrareportingstaging "$raw/aurora-reporting.json"
  stub_response_file "aws-elasticache-describe_replication_groups-replication_group_id-${cache//-/_}" "$raw/elasticache-cache.json"
  stub_response_file "aws-elasticache-describe_replication_groups-replication_group_id-${sessions//-/_}" "$raw/elasticache-sessions.json"
  stub_response_file "aws-opensearch-describe_domain-domain_name-${search//-/_}" "$raw/opensearch-search.json"
  stub_response_file aws-s3api-get_bucket_location-bucket-example_infra_uploads "$raw/s3-example-infra-uploads.json"
  stub_response_file aws-efs-describe_file_systems "$stub/efs-describe-file-systems.json"
  local svc
  for svc in web api
  do
    stub_response_file "aws-codebuild-batch_get_projects-names-example_infra_${svc}_staging_codebuild" "$raw/codebuild-$svc.json"
    stub_response_file "aws-ecr-describe_repositories-repository_names-example_infra_${svc}_staging" "$raw/ecr-$svc.json"
  done
  # Lookups by filter answer for what the fixture holds and find nothing
  # otherwise, as AWS does, so a test can change clusters or stores
  stub_response aws-ec2-describe_vpcs '{"Vpcs": []}'
  stub_response aws-ec2-describe_security_groups '{"SecurityGroups": []}'
  stub_response_file aws-ec2-describe_vpcs-filters-Name_tag_Name_Values_example_infra_ecs_staging_ecs_vpc "$raw/vpc.json"
  stub_response_file aws-ec2-describe_subnets "$raw/subnets.json"
  stub_response_file aws-ec2-describe_nat_gateways "$raw/nat.json"
  stub_response_file \
    aws-ec2-describe_security_groups-filters-Name_group_name_Values_ecs_sg_example_infra_staging_ecs_sg_example_infra_staging_workers \
    "$raw/security-groups-clusters.json"
  stub_response_file \
    aws-ec2-describe_security_groups-filters-Name_group_id_Values_sg_0aaaaaaaaaaaaaaa1_sg_0abcdef1234567890 \
    "$raw/security-groups-stores.json"
  stub_response_file aws-route53-list_hosted_zones_by_name "$stub/route53-list-hosted-zones-by-name.json"
  stub_response_file aws-cognito_idp-list_user_pools "$stub/cognito-list-user-pools.json"
}

# Make a stubbed call fail as AWS fails a lookup of something that does not
# exist: no output, the named error code, exit 254
stub_diagram_v1_not_found() {
  stub_rds_not_found "$1" "$2"
}

# Make the RDS lookup for example-infra staging fail as AWS does for an
# instance that does not exist
stub_diagram_v1_rds_missing() {
  stub_diagram_v1_not_found aws-rds-describe_db_instances-db_instance_identifier-exampleinframainstaging DBInstanceNotFound
}

# Make the RDS lookup fail as it does without permission
stub_diagram_v1_rds_denied() {
  local key=aws-rds-describe_db_instances-db_instance_identifier-exampleinframainstaging
  unstub "$key"
  stub_exit "$key" 254
  stub_stderr "$key" "An error occurred (AccessDenied) when calling the DescribeDBInstances operation: User is not authorized to perform: rds:DescribeDBInstances"
}
