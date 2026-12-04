#!/usr/bin/env bash
set -e
set -o pipefail

# Render a filtered diagram graph (JSON on stdin) in the requested format
#
# @usage  diagram_render -f <drawio|svg|png|pdf|dot|json> [-o <file>]
# @param  -f format
# @param  -o output file (stdout when omitted)
#
# The output file is written beside its destination and moved into place only
# once rendering succeeds, so a failed run leaves an existing file untouched.
# Empty input is a failure: it means a stage upstream in the pipeline failed.
function diagram_render {
  local format="" output="" opt
  local OPTIND=1

  while getopts "f:o:" opt
  do
    case $opt in
      f) format=$OPTARG ;;
      o) output=$OPTARG ;;
      *) return 1 ;;
    esac
  done

  case "$format" in
    svg|png|pdf) set -- dot -T"$format" ;;
    json) set -- jq . ;;
    dot) set -- diagram_to_dot ;;
    drawio) set -- diagram_to_drawio ;;
    *)
      err "Unknown diagram format '$format'"
      return 1
      ;;
  esac

  local graph
  graph="$(cat)"
  if [ -z "${graph//[[:space:]]/}" ]
  then
    err "Nothing to render: the diagram graph is empty"
    return 1
  fi

  # svg, png and pdf take DOT through a variable, not a pipe, so a failed
  # diagram_to_dot fails the render even where the caller has not set pipefail
  local dot_source
  if [ -z "$output" ]
  then
    case "$format" in
      svg|png|pdf) dot_source="$(diagram_to_dot <<< "$graph")" && "$@" <<< "$dot_source" ;;
      *) "$@" <<< "$graph" ;;
    esac
    return
  fi

  # mv would move the temporary file inside a directory and still succeed
  if [ -d "$output" ]
  then
    err "Cannot write diagram to '$output': it is a directory"
    return 1
  fi

  # mktemp creates the file 0600; give it the mode a plain redirect would:
  # an existing file's own (a symlink's target's, which -L follows), so a
  # private diagram stays private, else the umask's (GNU stat, then BSD
  # stat)
  local tmp mode
  tmp="$(mktemp "$output.XXXXXX")"
  if [ -e "$output" ]
  then
    mode="$(stat -L -c '%a' "$output" 2>/dev/null || stat -L -f '%Lp' "$output")"
  else
    mode="$(printf '%o' "$(( 0666 & ~0$(umask) ))")"
  fi
  chmod "$mode" "$tmp"
  if case "$format" in
      svg|png|pdf) dot_source="$(diagram_to_dot <<< "$graph")" && "$@" -o "$tmp" <<< "$dot_source" ;;
      *) "$@" > "$tmp" <<< "$graph" ;;
    esac
  then
    mv "$tmp" "$output"
  else
    rm -f "$tmp"
    return 1
  fi
}
