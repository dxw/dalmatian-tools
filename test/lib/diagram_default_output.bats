#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
}

@test "default output names infrastructure, environment, audience, date and format" {
  run diagram_default_output -i example-infra -e staging -a client -f drawio
  assert_success
  assert_output "example-infra-staging-client-$(date +%F).drawio"
}

@test "default output keeps client and engineer files apart" {
  [ "$(diagram_default_output -i example-infra -e prod -a client -f svg)" != \
    "$(diagram_default_output -i example-infra -e prod -a engineer -f svg)" ]
}

@test "default output never leaves the current directory" {
  run diagram_default_output -i ../../etc -e 'a/b' -a engineer -f svg
  assert_success
  assert_output "..-..-etc-a-b-engineer-$(date +%F).svg"
  [[ "$output" != */* ]]
}
