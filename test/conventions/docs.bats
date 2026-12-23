#!/usr/bin/env bats

load ../test_helper

setup() {
  root="$BATS_TEST_TMPDIR/repo"
  mkdir -p "$root/bin/aws/v1" "$root/bin/ec2/v2" \
    "$root/bin/configure-commands/v2" "$root/docs/usage"
  touch "$root/bin/aws/v1/login" "$root/bin/ec2/v2/shell" \
    "$root/bin/configure-commands/v2/setup"
  ln -s shell "$root/bin/ec2/v2/access"
  cat > "$root/docs/usage.md" <<'EOF'
- **[Top-level configure commands](./usage/configure.md)** — `setup`
- **[`dalmatian ec2`](./usage/ec2.md)** — `shell`, `access`
EOF
  cat > "$root/docs/usage-v1-legacy.md" <<'EOF'
- **`aws`:** `login`
EOF
  cat > "$root/docs/usage/configure.md" <<'EOF'
## `dalmatian setup`

**Safety:** Potentially disruptive
EOF
  cat > "$root/docs/usage/ec2.md" <<'EOF'
## `dalmatian ec2 shell` (alias: `dalmatian ec2 access`)

**Safety:** Potentially disruptive
EOF
}

check_docs() {
  python3 "$DALMATIAN_ROOT/test/check_docs.py" "$root"
}

@test "docs contracts accept top-level commands and documented aliases" {
  mkdir -p "$root/bin/custom/v2" "$root/bin/tmp/v2"
  touch "$root/bin/custom/v2/local-command" "$root/bin/tmp/v2/scratch"
  run check_docs
  assert_success
}

@test "v2 commands must appear in their own family index" {
  cat > "$root/docs/usage.md" <<'EOF'
- **[`dalmatian ec2`](./usage/ec2.md)** — `shell`
- **[`dalmatian other`](./usage/other.md)** — `access`
EOF
  run check_docs
  assert_failure
  assert_output_contains "missing ec2 access in family index"
}

@test "v2 commands require a matching section or explicit alias" {
  cat > "$root/docs/usage/ec2.md" <<'EOF'
## `dalmatian ec2 shell`
**Safety:** Read-only
EOF
  run check_docs
  assert_failure
  assert_output_contains "missing section for dalmatian ec2 access"
}

@test "v1 commands must appear in their own family list" {
  cat > "$root/docs/usage-v1-legacy.md" <<'EOF'
- **`other`:** `login`
EOF
  run check_docs
  assert_failure
  assert_output_contains "missing aws login in family list"
}

@test "safety must be valid and inside the command section" {
  cat > "$root/docs/usage/ec2.md" <<'EOF'
## `dalmatian ec2 shell` (alias: `dalmatian ec2 access`)

**Safety:** Unknown

## Other information

**Safety:** Read-only
EOF
  run check_docs
  assert_failure
  assert_output_contains "dalmatian ec2 shell has no valid safety classification"
}

@test "headings and safety lines in code fences do not satisfy contracts" {
  cat > "$root/docs/usage/ec2.md" <<'EOF'
````markdown
## `dalmatian ec2 shell` (alias: `dalmatian ec2 access`)
**Safety:** Read-only
````
EOF
  run check_docs
  assert_failure
  assert_output_contains "missing section for dalmatian ec2 shell"
}
