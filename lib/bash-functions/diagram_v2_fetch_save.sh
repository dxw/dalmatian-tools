#!/usr/bin/env bash
set -e
set -o pipefail

# Make one read-only AWS call with a resolved AWS profile through
# `dalmatian aws run-command -p` and save its JSON response to a file
#
# diagram_v2_graph aborts on a file that is not valid JSON, so the response
# goes to a temporary file beside the destination and is moved into place
# only once it has parsed as exactly one JSON object. A failed, empty or
# truncated call leaves nothing behind and returns non-zero.
#
# -f runs a jq filter over the response before it is saved, with the -a JSON
# bound to $arns, for list calls that have no server-side ARN filter. -m
# appends the response's arrays to the destination instead of replacing it,
# for a file built from several calls.
#
# @usage  diagram_v2_fetch_save -p <aws_profile> -o <file> [-r <region>] [-f <jq filter> [-a <json>]] [-m] -- <service> <operation> [args...]
function diagram_v2_fetch_save {
  local profile="" out="" region="" filter="." arns="null" merge=0 opt
  local OPTIND=1

  while getopts "p:o:r:f:a:m" opt
  do
    case $opt in
      p) profile=$OPTARG ;;
      o) out=$OPTARG ;;
      r) region=$OPTARG ;;
      f) filter=$OPTARG ;;
      a) arns=$OPTARG ;;
      m) merge=1 ;;
      *) return 1 ;;
    esac
  done
  shift $((OPTIND - 1))

  if [ -z "$profile" ] || [ -z "$out" ] || [ $# -lt 2 ]
  then
    err "Usage: diagram_v2_fetch_save -p <aws_profile> -o <file> [-r <region>] [-f <jq filter> [-a <json>]] [-m] -- <service> <operation> [args...]"
    return 1
  fi

  local region_args=()
  if [ -n "$region" ]
  then
    region_args=(--region "$region")
  fi

  local response saved status=0
  response="$(mktemp "$out.XXXXXX")" || return 1
  saved="$(mktemp "$out.XXXXXX")" || { rm -f "$response"; return 1; }

  # This runs as an `if` condition in most callers, where errexit is off, so
  # every step is chained by hand
  "$APP_ROOT/bin/dalmatian" aws run-command \
    -p "$profile" \
    "$@" "${region_args[@]}" --output json < /dev/null > "$response" \
  && jq -e -s --argjson arns "$arns" \
    "if length == 1 and (.[0] | type) == \"object\" then .[0] | $filter else error(\"expected one JSON object\") end" \
    "$response" > "$saved" 2> /dev/null \
  || status=1

  if [ "$status" -eq 0 ] && [ "$merge" -eq 1 ] && [ -f "$out" ]
  then
    jq -e -s 'reduce .[] as $o ({};
        reduce ($o | to_entries[]) as $e (.;
          .[$e.key] = (if ($e.value | type) == "array" then (.[$e.key] // []) + $e.value else $e.value end)))' \
      "$out" "$saved" > "$response" 2> /dev/null \
    && mv "$response" "$saved" \
    || status=1
  fi

  if [ "$status" -eq 0 ]
  then
    mv "$saved" "$out" || status=1
  fi

  rm -f "$response" "$saved"
  return "$status"
}
