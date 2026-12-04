#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
  FIXTURES="$DALMATIAN_ROOT/test/fixtures/diagram"
}

@test "svg without -o writes svg to stdout" {
  run --separate-stderr diagram_render -f svg < "$FIXTURES/graph-minimal.json"
  assert_success
  assert_output_contains "<svg"
}

@test "pdf without -o writes pdf to stdout" {
  diagram_render -f pdf < "$FIXTURES/graph-minimal.json" > "$SANDBOX/stdout.pdf"
  [ "$(head -c 4 "$SANDBOX/stdout.pdf")" = "%PDF" ]
}

@test "png without -o writes png to stdout, rendered by Graphviz" {
  diagram_render -f png < "$FIXTURES/graph-minimal.json" > "$SANDBOX/stdout.png"
  [ "$(head -c 4 "$SANDBOX/stdout.png" | tail -c 3)" = "PNG" ]
}

@test "png with -o writes a png file" {
  run diagram_render -f png -o "$SANDBOX/out.png" < "$FIXTURES/graph-full.json"
  assert_success
  [ "$(head -c 4 "$SANDBOX/out.png" | tail -c 3)" = "PNG" ]
  [ -z "$(find "$SANDBOX" -name 'out.png.*')" ]
}

@test "svg without -o fails when the DOT writer fails" {
  run --separate-stderr diagram_render -f svg <<< '{"nodes": "not a list"}'
  assert_failure
  assert_output ""
}

@test "json passes graph through" {
  run diagram_render -f json < "$FIXTURES/graph-minimal.json"
  assert_success
  [ "$(jq -c . <<< "$output")" = "$(jq -c . "$FIXTURES/graph-minimal.json")" ]
}

@test "dot writes DOT to stdout" {
  run diagram_render -f dot < "$FIXTURES/graph-minimal.json"
  assert_success
  [[ "$output" == *"digraph"* ]]
}

@test "drawio writes to -o file" {
  run diagram_render -f drawio -o "$SANDBOX/out.drawio" < "$FIXTURES/graph-minimal.json"
  assert_success
  assert_output ""
  grep -q "<mxfile" "$SANDBOX/out.drawio"
}

@test "svg writes an svg file" {
  run diagram_render -f svg -o "$SANDBOX/out.svg" < "$FIXTURES/graph-minimal.json"
  assert_success
  grep -q "<svg" "$SANDBOX/out.svg"
}

@test "pdf writes a file starting %PDF" {
  run diagram_render -f pdf -o "$SANDBOX/out.pdf" < "$FIXTURES/graph-minimal.json"
  assert_success
  [ "$(head -c 4 "$SANDBOX/out.pdf")" = "%PDF" ]
}

@test "unknown format fails" {
  run diagram_render -f gif < "$FIXTURES/graph-minimal.json"
  assert_failure 1
}

# A failed run must leave an existing -o file as it was, and no temporary
# file beside it
@test "failed render leaves an existing output file untouched" {
  local format
  for format in drawio dot json svg pdf
  do
    mkdir -p "$SANDBOX/$format"
    printf 'previous\n' > "$SANDBOX/$format/out"
    run --separate-stderr diagram_render -f "$format" -o "$SANDBOX/$format/out" <<< 'not json'
    assert_failure
    [ "$(cat "$SANDBOX/$format/out")" = "previous" ] || fail "$format clobbered the output file"
    [ "$(ls -A "$SANDBOX/$format")" = "out" ] || fail "$format left a temporary file: $(ls -A "$SANDBOX/$format")"
  done
}

# An upstream stage that fails (graph build, or the client view's fail-closed
# check) hands the renderer nothing; that must not replace the output file
@test "empty input fails and leaves an existing output file untouched" {
  local format
  for format in drawio dot json svg pdf
  do
    mkdir -p "$SANDBOX/$format"
    printf 'previous\n' > "$SANDBOX/$format/out"
    run --separate-stderr diagram_render -f "$format" -o "$SANDBOX/$format/out" < /dev/null
    assert_failure 1
    assert_stderr_contains "empty"
    [ "$(cat "$SANDBOX/$format/out")" = "previous" ] || fail "$format clobbered the output file"
    [ "$(ls -A "$SANDBOX/$format")" = "out" ] || fail "$format left a temporary file: $(ls -A "$SANDBOX/$format")"
  done
}

# A failing client filter still prints a bare newline when jq read nothing
@test "whitespace-only input fails and leaves an existing output file untouched" {
  printf 'previous\n' > "$SANDBOX/out"
  run --separate-stderr diagram_render -f json -o "$SANDBOX/out" <<< $'\n  \t'
  assert_failure 1
  assert_stderr_contains "empty"
  [ "$(cat "$SANDBOX/out")" = "previous" ]
}

leaky_pipeline() {
  jq '.nodes += [{id: "s3_leak", kind: "s3", label: "arn:aws:s3:::example-bucket",
    detail: "", audience: "client", group: null, attrs: {}}]' "$FIXTURES/graph-minimal.json" \
    | diagram_filter_audience client \
    | diagram_render -f "$1" -o "$2"
}

@test "client view refused by the filter leaves an existing output file untouched" {
  local format
  for format in drawio dot json svg pdf
  do
    printf 'previous\n' > "$SANDBOX/out.$format"
    run --separate-stderr leaky_pipeline "$format" "$SANDBOX/out.$format"
    assert_failure
    assert_stderr_contains "client view would contain an identifier"
    [ "$(cat "$SANDBOX/out.$format")" = "previous" ] || fail "$format clobbered the output file"
  done
}

@test "empty input to stdout fails and prints nothing" {
  run --separate-stderr diagram_render -f json < /dev/null
  assert_failure 1
  assert_output ""
}

@test "successful render leaves only the output file" {
  local format
  for format in drawio svg
  do
    mkdir -p "$SANDBOX/$format"
    run diagram_render -f "$format" -o "$SANDBOX/$format/out" < "$FIXTURES/graph-minimal.json"
    assert_success
    [ "$(ls -A "$SANDBOX/$format")" = "out" ]
  done
}

# The file's permission bits, GNU stat then BSD stat
file_mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

@test "-o keeps an existing file's mode, so a private diagram stays private" {
  local format
  for format in json svg drawio
  do
    printf 'old\n' > "$SANDBOX/out.$format"
    chmod 600 "$SANDBOX/out.$format"
    (umask 022 && diagram_render -f "$format" -o "$SANDBOX/out.$format" < "$FIXTURES/graph-minimal.json")
    [ "$(file_mode "$SANDBOX/out.$format")" = "600" ] || fail "$format: mode $(file_mode "$SANDBOX/out.$format")"
    ! grep -qx old "$SANDBOX/out.$format"
  done
}

@test "-o through a symlink takes the target's mode, not the link's" {
  printf 'old\n' > "$SANDBOX/private.json"
  chmod 600 "$SANDBOX/private.json"
  ln -s "$SANDBOX/private.json" "$SANDBOX/link.json"
  (umask 022 && diagram_render -f json -o "$SANDBOX/link.json" < "$FIXTURES/graph-minimal.json")
  [ "$(file_mode "$SANDBOX/link.json")" = "600" ]
}

@test "-o creates a new file with the mode the umask gives" {
  (umask 027 && diagram_render -f json -o "$SANDBOX/new.json" < "$FIXTURES/graph-minimal.json")
  [ "$(file_mode "$SANDBOX/new.json")" = "640" ]
}

@test "-o naming a directory fails and writes nothing" {
  mkdir -p "$SANDBOX/dir/out"
  run diagram_render -f json -o "$SANDBOX/dir/out" < "$FIXTURES/graph-minimal.json"
  assert_failure
  assert_output_contains "is a directory"
  [ -z "$(ls -A "$SANDBOX/dir/out")" ]
  [ "$(ls -A "$SANDBOX/dir")" = "out" ] || fail "left behind: $(ls -A "$SANDBOX/dir")"
}
