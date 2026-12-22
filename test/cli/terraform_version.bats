#!/usr/bin/env bats

load ../test_helper

# tfenv picks a Terraform version from the shell's working directory unless
# TFENV_TERRAFORM_VERSION is set, so the dispatcher has to set it for a command
# to behave the same wherever it is run from
setup() {
  setup_sandbox
  use_stubs
  use_test_app_root
  login_sandbox
  printf '{"version": "v2"}\n' > "$CONFIG_DIR/version.json"

  rm "$SANDBOX/app/.terraform-version"
  printf '9.8.7\n' > "$SANDBOX/app/.terraform-version"
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\necho "terraform=$TFENV_TERRAFORM_VERSION"\n' \
    > "$SANDBOX/app/bin/probe/v2/terraform-version"
  chmod +x "$SANDBOX/app/bin/probe/v2/terraform-version"
}

@test "dalmatian pins Terraform to its own version from a directory pinning another" {
  mkdir -p "$SANDBOX/elsewhere"
  printf '1.2.3\n' > "$SANDBOX/elsewhere/.terraform-version"
  cd "$SANDBOX/elsewhere"

  run "$TEST_DALMATIAN" probe terraform-version
  assert_success
  assert_output_contains "terraform=9.8.7"
}

# An inherited value is either the operator's own, for another project, or a
# parent dalmatian's from before `dalmatian update` pulled a new pin
@test "dalmatian replaces an inherited TFENV_TERRAFORM_VERSION" {
  TFENV_TERRAFORM_VERSION=1.2.3 run "$TEST_DALMATIAN" probe terraform-version
  assert_success
  assert_output_contains "terraform=9.8.7"
}
