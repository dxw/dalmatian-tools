#!/usr/bin/env bash
set -e
set -o pipefail

# Build the diagram graph for a v2 infrastructure from a directory of raw AWS
# CLI responses (one <name>.json per call, as diagram_v2_fetch writes them)
#
# Every response is slurped into one object keyed by file basename and handed
# to data/diagram/v2_graph.jq. The Cognito task policy name is a hash the
# Terraform computes per service, so it is worked out here and passed in.
#
# @usage  diagram_v2_graph -i <infrastructure> -e <environment> -d <raw_dir>
function diagram_v2_graph {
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
    err "Usage: diagram_v2_graph -i <infrastructure> -e <environment> -d <raw_dir>"
    return 1
  fi
  if [ ! -d "$raw_dir" ]
  then
    err "Raw response directory '$raw_dir' does not exist"
    return 1
  fi

  local project prefix_hash prefix service services_files cognito_policies="{}"
  project="$(jq -r '((.terraform_project_name // "") | select(length > 0)) // .project_name' < "$CONFIG_SETUP_JSON_FILE")"
  prefix_hash="$(resource_prefix_hash -i "$infrastructure" -e "$environment")"
  prefix="$project-$infrastructure-$environment"

  services_files=("$raw_dir"/ecs-services-*.json)
  if [ -e "${services_files[0]}" ]
  then
    while IFS= read -r service
    do
      cognito_policies="$(jq -c --arg s "$service" \
        --arg p "$prefix-$(printf '%s' "ecs-cluster-service-task-$service-cognito" | sha512sum | head -c 6)" \
        '.[$s] = $p' <<< "$cognito_policies")"
    done < <(jq -r '.services[]?.serviceName' "${services_files[@]}")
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
      --arg project "$project" \
      --arg prefix_hash "$prefix_hash" \
      --argjson cognito_policies "$cognito_policies" \
      -L "$APP_ROOT/data/diagram" \
      -f "$APP_ROOT/data/diagram/v2_graph.jq"
}
