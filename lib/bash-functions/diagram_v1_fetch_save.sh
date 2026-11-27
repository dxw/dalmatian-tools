#!/usr/bin/env bash
set -e
set -o pipefail

# Make one read-only v1 AWS call and save its JSON response to a file
#
# v1 commands call bare `aws`, under the infrastructure role the dispatcher
# has already assumed. diagram_v1_graph aborts on a file that is not valid
# JSON, so the response goes to a temporary file beside the destination and
# is moved into place only once it has parsed as exactly one JSON object.
# Nothing is left behind unless the call succeeds.
#
# With -m, a call AWS fails with a not-found error returns 2, after
# appending the -m "<kind><TAB><name>" line to missing.tsv beside the
# destination, which diagram_v1_fetch turns into missing.json. Without -m,
# not-found is not expected and counts as an error. Any other failure (access
# denied, expired credentials, throttling, a response that is not one JSON
# object) is reported with AWS's own message and returns 1, so a diagram is
# never drawn short without saying why.
#
# -f runs a jq filter over the response before it is saved, with the -a JSON
# bound to $names, for account-wide list calls that have no server-side
# filter, so nothing outside the infrastructure ever reaches the raw dir.
# -P follows NextMarker (as --next-marker) and joins the pages' arrays
# before filtering, for the list calls the CLI does not paginate itself.
#
# @usage  diagram_v1_fetch_save -o <file> [-m <kind><TAB><name>] [-f <jq filter> [-a <json>]] [-P] -- <service> <operation> [args...]
function diagram_v1_fetch_save {
  local out="" missing="" filter="." names="null" paginate=0 opt
  local OPTIND=1

  while getopts "o:m:f:a:P" opt
  do
    case $opt in
      o) out=$OPTARG ;;
      m) missing=$OPTARG ;;
      f) filter=$OPTARG ;;
      a) names=$OPTARG ;;
      P) paginate=1 ;;
      *) return 1 ;;
    esac
  done
  shift $((OPTIND - 1))

  if [ -z "$out" ] || [ $# -lt 2 ]
  then
    err "Usage: diagram_v1_fetch_save -o <file> [-m <kind><TAB><name>] [-f <jq filter> [-a <json>]] [-P] -- <service> <operation> [args...]"
    return 1
  fi

  local page errors merged saved marker="" pages=0 status=0
  page="$(mktemp "$out.XXXXXX")" || return 1
  errors="$(mktemp "$out.XXXXXX")" || { rm -f "$page"; return 1; }
  merged="$(mktemp "$out.XXXXXX")" || { rm -f "$page" "$errors"; return 1; }
  saved="$(mktemp "$out.XXXXXX")" || { rm -f "$page" "$errors" "$merged"; return 1; }
  echo '{}' > "$merged"

  local marker_args=()
  while true
  do
    marker_args=()
    if [ -n "$marker" ]
    then
      marker_args=(--next-marker "$marker")
    fi

    if ! aws "$@" "${marker_args[@]}" --output json < /dev/null > "$page" 2> "$errors"
    then
      if [ -n "$missing" ] && grep -Eq '\((DBInstanceNotFound(Fault)?|DBClusterNotFoundFault|ReplicationGroupNotFoundFault|CacheClusterNotFound(Fault)?|ResourceNotFoundException|LoadBalancerNotFound|ClusterNotFoundException|NoSuchBucket|404|PipelineNotFoundException|WAFNonexistentItemException|RepositoryNotFoundException)\)' "$errors"
      then
        status=2
      else
        err "aws $1 $2 failed: $(tr '\n' ' ' < "$errors")"
        status=1
      fi
      break
    fi

    # Join the pages: arrays concatenate, anything else takes the last page's
    if ! jq -e -s 'if length == 2 and (.[1] | type) == "object" then
          reduce (.[1] | to_entries[]) as $e (.[0];
            .[$e.key] = (if ($e.value | type) == "array" then (.[$e.key] // []) + $e.value else $e.value end))
        else error("expected one JSON object") end' \
      "$merged" "$page" > "$saved" 2> /dev/null
    then
      err "aws $1 $2 did not return one JSON object"
      status=1
      break
    fi
    mv "$saved" "$merged"

    pages=$((pages + 1))
    marker=""
    if [ "$paginate" -eq 1 ]
    then
      marker="$(jq -r '.NextMarker // empty' "$page")"
    fi
    if [ -z "$marker" ]
    then
      break
    fi
    if [ "$pages" -ge 100 ]
    then
      err "aws $1 $2 returned more than 100 pages, so its list would be incomplete"
      status=1
      break
    fi
  done

  if [ "$status" -eq 0 ]
  then
    if jq -e --argjson names "$names" "del(.NextMarker) | $filter" "$merged" > "$saved" 2> /dev/null
    then
      mv "$saved" "$out" || status=1
    else
      err "Could not read the response to aws $1 $2"
      status=1
    fi
  elif [ "$status" -eq 2 ] && [ -n "$missing" ]
  then
    printf '%s\n' "$missing" >> "$(dirname "$out")/missing.tsv"
  fi

  rm -f "$page" "$errors" "$merged" "$saved"
  return "$status"
}
