#!/usr/bin/env bats

load ../test_helper

# diagram_v2_fetch runs `"$APP_ROOT/bin/dalmatian" aws run-command`, so
# stub_dalmatian points APP_ROOT at a stub CLI, and stub_diagram_v2_estate
# answers each call with the responses behind test/fixtures/diagram/v2/full.
setup() {
  setup_sandbox
  use_stubs
  load_all_functions
  stub_dalmatian
  export QUIET_MODE=1
  install_fixture setup.json "$CONFIG_SETUP_JSON_FILE"
  stub_diagram_v2_estate
  V2="$DALMATIAN_ROOT/test/fixtures/diagram/v2"
  RAW="$SANDBOX/raw"
  mkdir -p "$RAW"
}

fetch() {
  diagram_v2_fetch -i example-infra -e staging -d "$RAW"
}

@test "diagram_v2_fetch writes the raw directory the graph builder reads" {
  local file
  run fetch
  assert_success
  # rds-clusters.json is the one fixture file with no tagged resource behind
  # it, so the fetch has nothing to describe
  [ "$(cd "$RAW" && find . -mindepth 1 | sort)" = "$(cd "$V2/full" && find . -mindepth 1 ! -name rds-clusters.json | sort)" ]
  for file in "$RAW"/*.json
  do
    [ "$(jq -S . "$file")" = "$(jq -S . "$V2/full/$(basename "$file")")" ] || fail "differs: $(basename "$file")"
  done
}

@test "diagram_v2_fetch skips describes with nothing tagged" {
  run fetch
  assert_success
  refute_stub_called_with "describe-db-clusters"
}

@test "diagram_v2_fetch filters RDS to the tagged ARNs on the server" {
  run fetch
  assert_success
  assert_stub_called_with "rds describe-db-instances --filters Name=db-instance-id,Values=arn:aws:rds:eu-west-2:123456789012:db:ccb69c87-main --output json"
}

@test "diagram_v2_fetch inventories before any describe" {
  run fetch
  assert_success
  grep "run-command" "$DALMATIAN_STUB_LOG" | head -n 2 | grep -c "resourcegroupstaggingapi get-resources" | grep -qx 2
}

@test "diagram_v2_fetch warns about a failed describe, leaves no file and carries on" {
  stub_exit "$(diagram_v2_key ec2 describe-vpcs)" 254

  run --separate-stderr fetch
  assert_success
  assert_stderr_contains "describe-vpcs"
  [ ! -e "$RAW/vpc.json" ]
  [ -e "$RAW/subnets.json" ]
  [ -z "$(find "$RAW" -mindepth 1 ! -name '*.json')" ]
}

@test "diagram_v2_fetch reads each tagged pipeline by name" {
  run fetch
  assert_success
  assert_call_args dalmatian aws run-command -p example-account \
    codepipeline get-pipeline --name example-project-example-infra-staging-ecs-service-web --output json
  [ "$(grep -c 'codepipeline get-pipeline' "$DALMATIAN_STUB_LOG")" -eq 1 ]
}

@test "diagram_v2_fetch warns about a pipeline it cannot read and carries on" {
  stub_exit "$(diagram_v2_key codepipeline get-pipeline --name example-project-example-infra-staging-ecs-service-web)" 254

  run --separate-stderr fetch
  assert_success
  assert_stderr_contains "codepipeline get-pipeline failed for example-project-example-infra-staging-ecs-service-web"
  [ ! -e "$RAW/codepipeline-example-project-example-infra-staging-ecs-service-web.json" ]
}

@test "diagram_v2_fetch treats a truncated response as failed" {
  printf '{"Subnets": [' > "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key ec2 describe-subnets).out"

  run --separate-stderr fetch
  assert_success
  assert_stderr_contains "describe-subnets"
  [ ! -e "$RAW/subnets.json" ]
}

@test "diagram_v2_fetch fails when the regional inventory fails" {
  stub_exit "$(diagram_v2_key resourcegroupstaggingapi get-resources)" 254

  run --separate-stderr fetch
  assert_failure 1
  assert_stderr_contains "Error"
  refute_stub_called_with "describe-"
}

@test "diagram_v2_fetch fails when the us-east-1 inventory fails" {
  stub_exit "$(diagram_v2_key resourcegroupstaggingapi get-resources --tag-filters \
    Key=Infrastructure,Values=example-infra Key=Environment,Values=staging --region us-east-1)" 254

  run --separate-stderr fetch
  assert_failure 1
  assert_stderr_contains "us-east-1"
  refute_stub_called_with "describe-"
}

@test "diagram_v2_fetch describes services ten at a time" {
  local cluster="example-project-example-infra-staging-infrastructure" names
  jq --arg c "$cluster" '.ResourceTagMappingList |= map(select(.ResourceARN | contains(":service/") | not))
    + [range(1; 12) | {ResourceARN: "arn:aws:ecs:eu-west-2:123456789012:service/\($c)/s\(. | tostring | if length == 1 then "0" + . else . end)", Tags: []}]' \
    "$V2/full/tagged-regional.json" > "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key resourcegroupstaggingapi get-resources).out"
  names=(s01 s02 s03 s04 s05 s06 s07 s08 s09 s10)
  stub_response "$(diagram_v2_key ecs describe-services --cluster "$cluster" --services s01)" \
    '{"services": [{"serviceName": "s01"}], "failures": []}'
  stub_response "$(diagram_v2_key ecs describe-services --cluster "$cluster" --services s11)" \
    '{"services": [{"serviceName": "s11"}], "failures": []}'

  run fetch
  assert_success
  assert_stub_called_with "ecs describe-services --cluster $cluster --services ${names[*]} --output json"
  assert_stub_called_with "ecs describe-services --cluster $cluster --services s11 --output json"
  [ "$(jq -c '[.services[].serviceName]' "$RAW/ecs-services-$cluster.json")" = '["s01","s11"]' ]
}

@test "diagram_v2_fetch requires a raw directory that exists" {
  run --separate-stderr diagram_v2_fetch -i example-infra -e staging
  assert_failure 1
  assert_stderr_contains "Usage: diagram_v2_fetch"
  run --separate-stderr diagram_v2_fetch -i example-infra -e staging -d "$SANDBOX/missing"
  assert_failure 1
  refute_stub_called_with "run-command"
}

@test "diagram_v2_fetch resolves the AWS profile once and fails without one" {
  run fetch
  assert_success
  [ "$(grep -c '^dalmatian deploy list-infrastructures$' "$DALMATIAN_STUB_LOG")" -eq 1 ]
  refute_stub_called_with "run-command -i"

  : > "$DALMATIAN_STUB_LOG"
  stub_response aws-configure-list_profiles other-account
  run --separate-stderr fetch
  assert_failure 1
  assert_stderr_contains "Could not resolve the AWS profile"
  refute_stub_called_with "run-command"
}

# Add a stale ARN to the inventory, and make any call naming both it and the
# live one fail as AWS does, while each on its own is answered. The batch
# call's stub key would be longer than a file name may be, so a wrapper in
# front of the CLI stub fails it instead.
stale_batch() {
  local op=$1 flag=$2 live=$3 stale=$4 fixture=$5
  local tagged
  tagged="$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key resourcegroupstaggingapi get-resources).out"
  jq --arg a "$stale" '.ResourceTagMappingList += [{ResourceARN: $a, Tags: []}]' "$tagged" > "$SANDBOX/tagged.json"
  mv "$SANDBOX/tagged.json" "$tagged"
  stub_response_file "$(diagram_v2_key elbv2 "$op" "$flag" "$live")" "$fixture"
  stub_exit "$(diagram_v2_key elbv2 "$op" "$flag" "$stale")" 254

  mkdir -p "$SANDBOX/app/dispatch"
  ln -sfn "$DALMATIAN_ROOT/test/stubs/_dispatch" "$SANDBOX/app/dispatch/dalmatian"
  rm -f "$SANDBOX/app/bin/dalmatian"
  cat > "$SANDBOX/app/bin/dalmatian" <<WRAPPER
#!/usr/bin/env bash
case " \$* " in
  *" $live $stale "*) printf '%s\\n' "dalmatian \$*" >> "\$DALMATIAN_STUB_LOG"; exit 254 ;;
esac
exec "$SANDBOX/app/dispatch/dalmatian" "\$@"
WRAPPER
  chmod +x "$SANDBOX/app/bin/dalmatian"
}

@test "diagram_v2_fetch keeps the live load balancers when a stale ARN fails the batch" {
  local live="arn:aws:elasticloadbalancing:eu-west-2:123456789012:loadbalancer/app/ccb69c87-07d471/50dc6c495c0c9188"
  local stale="arn:aws:elasticloadbalancing:eu-west-2:123456789012:loadbalancer/app/ccb69c87-zzgone/0000000000000000"
  stale_batch describe-load-balancers --load-balancer-arns "$live" "$stale" diagram/v2/full/elbv2-load-balancers.json

  run --separate-stderr fetch
  assert_success
  assert_stub_called_with "describe-load-balancers --load-balancer-arns $live $stale"
  assert_stderr_contains "describe-load-balancers failed for $stale"
  [ "$(jq -S . "$RAW/elbv2-load-balancers.json")" = "$(jq -S . "$V2/full/elbv2-load-balancers.json")" ]
  [ -e "$RAW/elbv2-listeners-ccb69c87-07d471.json" ]
}

@test "diagram_v2_fetch keeps the live target groups when a stale ARN fails the batch" {
  local live="arn:aws:elasticloadbalancing:eu-west-2:123456789012:targetgroup/ccb69c87-web/0123456789abcdef"
  local stale="arn:aws:elasticloadbalancing:eu-west-2:123456789012:targetgroup/ccb69c87-zzgone/0000000000000000"
  stale_batch describe-target-groups --target-group-arns "$live" "$stale" diagram/v2/full/elbv2-target-groups.json

  run --separate-stderr fetch
  assert_success
  assert_stderr_contains "describe-target-groups failed for $stale"
  [ "$(jq -S . "$RAW/elbv2-target-groups.json")" = "$(jq -S . "$V2/full/elbv2-target-groups.json")" ]
}

@test "diagram_v2_fetch looks security groups up by filter so a stale id cannot fail the call" {
  jq '.ResourceTagMappingList += [{ResourceARN: "arn:aws:ec2:eu-west-2:123456789012:security-group/sg-0deadbeefdeadbeef", Tags: []}]' \
    "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key resourcegroupstaggingapi get-resources).out" > "$SANDBOX/tagged.json"
  mv "$SANDBOX/tagged.json" "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key resourcegroupstaggingapi get-resources).out"

  run fetch
  assert_success
  assert_call_args dalmatian aws run-command -p example-account ec2 describe-security-groups --filters \
    "Name=group-id,Values=sg-0123456789abcdef1,sg-0a1b2c3d4e5f60718,sg-0abcdef1234567890,sg-0deadbeefdeadbeef,sg-0e0f5e0f5e0f5e0f5,sg-0fedcba9876543210" \
    --output json
  refute_stub_called_with "--group-ids"
  [ "$(jq -S . "$RAW/security-groups.json")" = "$(jq -S . "$V2/full/security-groups.json")" ]
}

@test "diagram_v2_fetch skips IAM for a task definition with no task role" {
  local task="arn:aws:ecs:eu-west-2:123456789012:task-definition/example-project-example-infra-staging-worker:7"
  jq 'del(.taskDefinition.taskRoleArn)' "$V2/full/ecs-taskdef-example-project-example-infra-staging-worker.json" \
    > "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key ecs describe-task-definition --task-definition "$task").out"

  run fetch
  assert_success
  assert_stub_called_with "--role-name example-project-example-infra-staging-e7a3d9"
  [ "$(grep -c 'list-attached-role-policies' "$DALMATIAN_STUB_LOG")" -eq 1 ]
  refute_stub_called_with "--role-name null"
  [ ! -e "$RAW/iam-attached-null.json" ]
}

@test "diagram_v2_fetch warns when nothing carries the environment's tags" {
  local key
  for key in "$(diagram_v2_key resourcegroupstaggingapi get-resources)" \
    "$(diagram_v2_key resourcegroupstaggingapi get-resources --tag-filters \
      Key=Infrastructure,Values=example-infra Key=Environment,Values=staging --region us-east-1)"
  do
    stub_response "$key" '{"ResourceTagMappingList": []}'
  done

  run --separate-stderr fetch
  assert_success
  assert_stderr_contains "No resources carry the tags Infrastructure=example-infra and Environment=staging"
  assert_stub_called_with "ec2 describe-vpcs"
}
