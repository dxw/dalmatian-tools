#!/usr/bin/env bash
set -e
set -o pipefail

# Reduce a diagram graph (JSON on stdin) to what the given audience may see
#
# The client view keeps only client-audience nodes and edges, drops group
# nodes, and strips every field except id, kind, label and detail, so nothing
# that identifies AWS resources can leak. Node ids, which the graph builds
# from resource names, are replaced with <kind>_<n> and the edges remapped.
# As a backstop, the result is checked against
# data/diagram/client-forbidden.regex: on a match, or if the pattern file
# cannot be read, nothing is printed and the filter fails. The engineer view
# is the identity.
#
# @param $1  Audience: client or engineer
function diagram_filter_audience {
  local filtered matches status forbidden="$APP_ROOT/data/diagram/client-forbidden.regex"

  case "$1" in
    client)
      filtered="$(jq '
        [.nodes[]
          | select(.audience == "client"
            and (.kind | IN("vpc", "subnet_tier", "ecs_cluster") | not))] as $kept
        | (reduce $kept[] as $n ({ids: {}, count: {}};
            .count[$n.kind] += 1
            | .ids[$n.id] = "\($n.kind)_\(.count[$n.kind])") | .ids) as $ids
        | .nodes = [$kept[] | {id: $ids[.id], kind, label, detail, group: null}]
        | .edges |= map(select(.audience == "client" and $ids[.from] and $ids[.to])
            | .from = $ids[.from] | .to = $ids[.to])
      ')" || return 1

      status=0
      matches="$(grep -Eo -f "$forbidden" <<< "$filtered")" || status=$?
      case "$status" in
        0)
          err "The client view would contain an identifier, so it was not written: $(sort -u <<< "$matches" | paste -sd ' ' -)"
          return 1
          ;;
        1)
          printf '%s\n' "$filtered"
          ;;
        *)
          err "Could not check the client view against $forbidden, so it was not written"
          return 1
          ;;
      esac
      ;;
    engineer)
      cat
      ;;
    *)
      err "Unknown audience '$1': use client or engineer"
      return 1
      ;;
  esac
}
