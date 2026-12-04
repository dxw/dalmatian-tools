#!/usr/bin/env bash
set -e
set -o pipefail

# Build the diagram graph for a v1 infrastructure from a directory of raw AWS
# CLI responses and the infrastructure's config (config.json), as
# diagram_v1_fetch writes them
#
# Every response is slurped into one object keyed by file basename and handed
# to data/diagram/v1_graph.jq, which draws only what the config declares.
#
# @usage  diagram_v1_graph -i <infrastructure> -e <environment> -d <raw_dir>
function diagram_v1_graph {
  local infrastructure="" environment="" raw_dir="" opt
  local OPTIND=1

  while getopts "i:e:d:" opt
  do
    case $opt in
      i) infrastructure=$OPTARG ;;
      e) environment=$OPTARG ;;
      d) raw_dir=$OPTARG ;;
      *) return 1 ;;
    esac
  done

  if [ -z "$infrastructure" ] || [ -z "$environment" ] || [ -z "$raw_dir" ]
  then
    err "Usage: diagram_v1_graph -i <infrastructure> -e <environment> -d <raw_dir>"
    return 1
  fi
  if [ ! -d "$raw_dir" ]
  then
    err "Raw response directory '$raw_dir' does not exist"
    return 1
  fi

  local raw_files=("$raw_dir"/*.json)
  {
    if [ -e "${raw_files[0]}" ]
    then
      jq -n '[inputs | {key: (input_filename | sub(".*/"; "") | sub("\\.json$"; "")), value: .}] | from_entries' \
        "${raw_files[@]}"
    else
      echo '{}'
    fi
  } | jq \
      --arg infrastructure "$infrastructure" \
      --arg environment "$environment" \
      -L "$APP_ROOT/data/diagram" \
      -f "$APP_ROOT/data/diagram/v1_graph.jq"
}
