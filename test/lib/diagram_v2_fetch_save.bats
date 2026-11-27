#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  use_stubs
  load_all_functions
  stub_dalmatian
  OUT="$SANDBOX/raw/out.json"
  mkdir -p "$SANDBOX/raw"
}

save() {
  diagram_v2_fetch_save -p example-account "$@"
}

@test "diagram_v2_fetch_save calls run-command and saves the response" {
  stub_response "$(diagram_v2_key ec2 describe-vpcs)" '{"Vpcs": [{"VpcId": "vpc-0abc"}]}'

  run save -o "$OUT" -- ec2 describe-vpcs --filters Name=tag:Environment,Values=staging
  assert_success
  assert_call_args dalmatian aws run-command -p example-account \
    ec2 describe-vpcs --filters Name=tag:Environment,Values=staging --output json
  [ "$(jq -c . "$OUT")" = '{"Vpcs":[{"VpcId":"vpc-0abc"}]}' ]
}

@test "diagram_v2_fetch_save -r adds the region before the output format" {
  stub_response "$(diagram_v2_key wafv2 get-web-acl)" '{"WebACL": {}}'

  run save -r us-east-1 -o "$OUT" -- wafv2 get-web-acl --name main --id abc --scope CLOUDFRONT
  assert_success
  assert_call_args dalmatian aws run-command -p example-account \
    wafv2 get-web-acl --name main --id abc --scope CLOUDFRONT --region us-east-1 --output json
}

# $arns is a jq variable
# shellcheck disable=SC2016
@test "diagram_v2_fetch_save -f filters the response with -a bound to \$arns" {
  stub_response "$(diagram_v2_key cognito-idp list-user-pools)" '{"UserPools": [{"Id": "keep"}, {"Id": "drop"}]}'

  run save -o "$OUT" -f '{UserPools: [.UserPools[] | select(.Id | IN($arns[]))]}' -a '["keep"]' \
    -- cognito-idp list-user-pools --max-results 60
  assert_success
  [ "$(jq -c . "$OUT")" = '{"UserPools":[{"Id":"keep"}]}' ]
}

@test "diagram_v2_fetch_save -m appends arrays to an existing file" {
  stub_response "$(diagram_v2_key ecs describe-services --cluster c --services a)" '{"services": [{"serviceName": "a"}], "failures": []}'
  stub_response "$(diagram_v2_key ecs describe-services --cluster c --services b)" '{"services": [{"serviceName": "b"}], "failures": [{"arn": "x"}]}'

  save -m -o "$OUT" -- ecs describe-services --cluster c --services a
  save -m -o "$OUT" -- ecs describe-services --cluster c --services b
  [ "$(jq -c . "$OUT")" = '{"services":[{"serviceName":"a"},{"serviceName":"b"}],"failures":[{"arn":"x"}]}' ]
}

@test "diagram_v2_fetch_save leaves no file when the call fails" {
  stub_response "$(diagram_v2_key ec2 describe-vpcs)" '{"Vpcs": []}'
  stub_exit "$(diagram_v2_key ec2 describe-vpcs)" 254

  run save -o "$OUT" -- ec2 describe-vpcs
  assert_failure
  [ -z "$(ls -A "$SANDBOX/raw")" ]
}

@test "diagram_v2_fetch_save leaves no file for empty, truncated or repeated JSON" {
  local body
  for body in '' '{"Vpcs": [' '{"Vpcs": []} {"Vpcs": []}' '[]'
  do
    printf '%s' "$body" > "$DALMATIAN_STUB_RESPONSES/$(diagram_v2_key ec2 describe-vpcs).out"
    run save -o "$OUT" -- ec2 describe-vpcs
    assert_failure
    [ -z "$(ls -A "$SANDBOX/raw")" ] || fail "file left for body: $body"
  done
}

@test "diagram_v2_fetch_save failing -m call keeps the existing file" {
  printf '{"ReplicationGroups": [{"ARN": "a"}]}\n' > "$OUT"
  stub_exit "$(diagram_v2_key elasticache describe-serverless-caches)" 254

  run save -m -o "$OUT" -- elasticache describe-serverless-caches
  assert_failure
  [ "$(jq -c . "$OUT")" = '{"ReplicationGroups":[{"ARN":"a"}]}' ]
  [ "$(ls -A "$SANDBOX/raw")" = "out.json" ]
}

@test "diagram_v2_fetch_save requires an output file and an operation" {
  run --separate-stderr save -- ec2 describe-vpcs
  assert_failure 1
  assert_stderr_contains "Usage: diagram_v2_fetch_save"
  run --separate-stderr save -o "$OUT" -- ec2
  assert_failure 1
  refute_stub_called_with "run-command"
}
