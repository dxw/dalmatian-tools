#!/usr/bin/env bash
set -e
set -o pipefail

# shellcheck disable=SC2016
# The jq programs are single-quoted on purpose: their $names and $env are jq
# variables, not shell ones.

# Fetch the AWS responses a v1 infrastructure diagram is drawn from
#
# v1 resources carry no inventory tags and accounts can hold more than one
# infrastructure, so the infrastructure's dalmatian.yml entry is the index.
# Each resource it declares for the environment is looked up by the name the
# v1 Terraform gives it, with bare `aws` under the infrastructure role the
# dispatcher has assumed. Nothing is ever inventoried account-wide: the
# account-wide list calls (CloudFront distributions, Web ACLs) are filtered
# to the expected names before anything is saved.
#
# Writes to <raw_dir>:
#   config.json   the infrastructure's config entry
#   missing.json  [{"kind": ..., "name": ...}] for each declared resource
#                 AWS says does not exist
#   one <kind>-<config name>.json per response (see diagram_v1_graph)
#
# Any other AWS failure (access denied, expired credentials, throttling) is
# reported by diagram_v1_fetch_save and fails the fetch.
#
# @usage  diagram_v1_fetch -i <infrastructure> -e <environment> -d <raw_dir>
function diagram_v1_fetch {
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
    err "Usage: diagram_v1_fetch -i <infrastructure> -e <environment> -d <raw_dir>"
    return 1
  fi

  local config_file="${DALMATIAN_CONFIG_PATH:-$APP_ROOT/bin/tmp/dalmatian-config/dalmatian.yml}"
  local config tmp
  if ! config="$(INFRA="$infrastructure" yq -o=json '.infrastructures[strenv(INFRA)]' "$config_file")" \
    || [ "$config" == "null" ] || [ -z "$config" ]
  then
    err "Infrastructure '$infrastructure' is not in the dalmatian config ($config_file)"
    return 1
  fi
  if [ "$(jq -L "$APP_ROOT/data/diagram" --arg env "$environment" \
    'include "v1_config"; v1_env_config($env) != null' <<< "$config")" != "true" ]
  then
    err "Environment '$environment' is not defined for infrastructure '$infrastructure'"
    return 1
  fi

  # The hosted zone is under the root domain zone, which an environment can
  # override and infrastructure-defaults otherwise sets
  local root_domain
  root_domain="$(jq -r -L "$APP_ROOT/data/diagram" --arg env "$environment" \
    'include "v1_config"; (v1_env_config($env) // {}).root_domain_zone // empty' <<< "$config")"
  if [ -z "$root_domain" ]
  then
    root_domain="$(yq -r '.["infrastructure-defaults"].variables.root_domain_zone // ""' "$config_file")"
  fi

  tmp="$(mktemp "$raw_dir/config.json.XXXXXX")"
  printf '%s\n' "$config" > "$tmp"
  mv "$tmp" "$raw_dir/config.json"

  # Every list below is worked out from the config by one jq call, so the
  # rules live in data/diagram/v1_config.jq alongside the graph's
  local plan
  plan="$(jq -L "$APP_ROOT/data/diagram" --arg infra "$infrastructure" --arg env "$environment" \
    --arg root_domain "$root_domain" '
    include "v1_config";
    {clusters: v1_clusters($infra; $env),
     services: v1_services($infra; $env),
     shared: [.shared_loadbalancer[]?.name | select(. != null)],
     wafs: [.waf[]?.name | select(. != null)],
     rds: [.rds[]?.identifier | select(. != null)],
     aurora: [.aurora[]?.identifier | select(. != null)],
     elasticache: [.elasticache_cluster[]? | select(.identifier != null) | {identifier, engine: (.engine // "redis")}],
     opensearch: [.opensearch_cluster[]?.identifier | select(. != null)],
     s3: [.s3[]?.name | select(. != null)],
     efs: v1_efs_enabled($env),
     workspace: v1_ecs_workspace($infra; $env),
     hosted_zone: (if $root_domain == "" then null else v1_hosted_zone($infra; $env; $root_domain) end),
     cognito: v1_cognito_enabled($env)}' <<< "$config")"

  local name key engine id
  local hash_prefix
  hash_prefix="id-$(printf '%s' "$infrastructure" | sha1sum | head -c 5)-$(printf '%s' "$environment" | sha1sum | head -c 5)"
  rm -f "$raw_dir/missing.tsv"

  # --- ECS: the environment's clusters, then the services on each live one.
  # describe-clusters and describe-services report what they cannot find in
  # "failures" rather than failing, so missing ones are worked out here.
  local cluster_names=() cluster logical services_json batch_no live_clusters live_services
  local -a batch
  mapfile -t cluster_names < <(jq -r '.clusters[].name' <<< "$plan")
  diagram_v1_fetch_save -o "$raw_dir/ecs-clusters.json" -- ecs describe-clusters --clusters "${cluster_names[@]}" \
    || return 1
  live_clusters="$(jq -r '.clusters[]? | select(.status == "ACTIVE") | .clusterName' "$raw_dir/ecs-clusters.json")"

  while IFS=$'\t' read -r cluster logical
  do
    if ! grep -qxF -- "$cluster" <<< "$live_clusters"
    then
      printf 'ecs_cluster\t%s\n' "$cluster" >> "$raw_dir/missing.tsv"
      continue
    fi

    mapfile -t services_json < <(jq -r --arg c "$cluster" '.services[] | select(.cluster == $c) | .name' <<< "$plan")
    batch_no=0
    while [ "${#services_json[@]}" -gt 0 ]
    do
      batch=("${services_json[@]:0:10}")
      services_json=("${services_json[@]:10}")
      batch_no=$((batch_no + 1))
      key="$raw_dir/ecs-services-$logical-$batch_no.json"
      diagram_v1_fetch_save -o "$key" -- ecs describe-services --cluster "$cluster" --services "${batch[@]}" \
        || return 1
      live_services="$(jq -r '.services[]? | select(.status == "ACTIVE") | .serviceName' "$key")"
      for name in "${batch[@]}"
      do
        grep -qxF -- "$name" <<< "$live_services" || printf 'ecs_service\t%s\n' "$name" >> "$raw_dir/missing.tsv"
      done
    done
  done < <(jq -r '.clusters[] | [.name, .logical] | @tsv' <<< "$plan")

  # --- Load balancers: each shared one, and each service's own
  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    # ALB names are at most 32 characters, so Terraform cannot have made a
    # longer one, and AWS rejects the lookup outright
    if [ $(( ${#infrastructure} + ${#environment} + ${#name} + 2 )) -gt 32 ]
    then
      printf 'shared_loadbalancer\t%s\n' "$name" >> "$raw_dir/missing.tsv"
      continue
    fi
    diagram_v1_fetch_save -o "$raw_dir/elbv2-shared-${name//[^A-Za-z0-9._-]/_}.json" -m "shared_loadbalancer"$'\t'"$name" -- \
      elbv2 describe-load-balancers --names "$infrastructure-$environment-$name" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.shared[]' <<< "$plan")

  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    if [ $(( ${#infrastructure} + ${#environment} + ${#name} + 2 )) -gt 32 ]
    then
      printf 'service_loadbalancer\t%s\n' "$name" >> "$raw_dir/missing.tsv"
      continue
    fi
    diagram_v1_fetch_save -o "$raw_dir/elbv2-service-${name//[^A-Za-z0-9._-]/_}.json" -m "service_loadbalancer"$'\t'"$name" -- \
      elbv2 describe-load-balancers --names "$infrastructure-$environment-$name" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.services[] | select(.own_lb) | .name' <<< "$plan")

  # --- CloudFront: list-distributions has no filter, so keep only the
  # distributions whose default origin is one of this environment's services
  local origins
  origins="$(jq -c --arg infra "$infrastructure" --arg env "$environment" \
    '[.services[] | select(.worker | not) | "\($infra)-\(.name)-\($env)-default-origin"]' <<< "$plan")"
  if [ "$(jq 'length' <<< "$origins")" -gt 0 ]
  then
    diagram_v1_fetch_save -o "$raw_dir/cloudfront.json" \
      -f '{Items: [.DistributionList.Items[]? | select(.DefaultCacheBehavior.TargetOriginId | IN($names[]))]}' \
      -a "$origins" -- cloudfront list-distributions \
      || return 1
    while IFS= read -r name
    do
      [ -n "$name" ] || continue
      if [ "$(jq --arg o "$infrastructure-$name-$environment-default-origin" \
          '[.Items[] | select(.DefaultCacheBehavior.TargetOriginId == $o)] | length' "$raw_dir/cloudfront.json")" -eq 0 ]
      then
        printf 'cloudfront\t%s\n' "$name" >> "$raw_dir/missing.tsv"
      fi
    done < <(jq -r '.services[] | select(.cloudfront) | .name' <<< "$plan")
  fi

  # --- WAF: each configured WAF is a regional Web ACL; the CloudFront one is
  # looked up only when a distribution names a Web ACL. list-web-acls is not
  # paginated by the CLI, so -P follows NextMarker.
  local acl_names
  acl_names="$(jq -c --arg infra "$infrastructure" --arg env "$environment" \
    '[.wafs[] | "\($infra)-\(.)-waf-\($env)-\(.)-acl"]' <<< "$plan")"
  if [ "$(jq '.wafs | length' <<< "$plan")" -gt 0 ]
  then
    diagram_v1_fetch_save -o "$raw_dir/wafv2-regional.json" -P \
      -f '{WebACLs: [.WebACLs[]? | select(.Name | IN($names[]))]}' -a "$acl_names" -- \
      wafv2 list-web-acls --scope REGIONAL \
      || return 1
    while IFS= read -r name
    do
      [ -n "$name" ] || continue
      if [ "$(jq --arg n "$infrastructure-$name-waf-$environment-$name-acl" \
          '[.WebACLs[] | select(.Name == $n)] | length' "$raw_dir/wafv2-regional.json")" -eq 0 ]
      then
        printf 'waf\t%s\n' "$name" >> "$raw_dir/missing.tsv"
      fi
    done < <(jq -r '.wafs[]' <<< "$plan")
  fi

  if [ -f "$raw_dir/cloudfront.json" ] \
    && [ "$(jq '[.Items[] | select((.WebACLId // "") != "")] | length' "$raw_dir/cloudfront.json")" -gt 0 ]
  then
    diagram_v1_fetch_save -o "$raw_dir/wafv2-cloudfront.json" -P \
      -f '{WebACLs: [.WebACLs[]? | select(.Name | IN($names[]))]}' \
      -a "$(jq -cn --arg n "$infrastructure-$environment-cf-web-acl" '[$n]')" -- \
      wafv2 list-web-acls --scope CLOUDFRONT --region us-east-1 \
      || return 1
  fi

  # --- CodePipeline: "<infra>-<service>-<env>-build-and-deploy", for
  # services built from a GitHub repo
  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    diagram_v1_fetch_save -o "$raw_dir/codepipeline-${name//[^A-Za-z0-9._-]/_}.json" -m "codepipeline"$'\t'"$name" -- \
      codepipeline get-pipeline --name "$infrastructure-$name-$environment-build-and-deploy" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.services[] | select(.pipeline) | .name' <<< "$plan")

  # --- Data stores, by the identifiers the v1 Terraform computes
  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    diagram_v1_fetch_save -o "$raw_dir/rds-${name//[^A-Za-z0-9._-]/_}.json" -m "rds"$'\t'"$name" -- \
      rds describe-db-instances --db-instance-identifier "${infrastructure//-/}$name$environment" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.rds[]' <<< "$plan")

  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    diagram_v1_fetch_save -o "$raw_dir/aurora-${name//[^A-Za-z0-9._-]/_}.json" -m "aurora"$'\t'"$name" -- \
      rds describe-db-clusters --db-cluster-identifier "${infrastructure//-/}$name$environment" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.aurora[]' <<< "$plan")

  while IFS=$'\t' read -r name engine
  do
    [ -n "$name" ] || continue
    id="$hash_prefix-$(printf '%s' "$name" | sha1sum | head -c 5)"
    if [ "$engine" == "valkey" ]
    then
      id="$id-$engine"
    fi
    diagram_v1_fetch_save -o "$raw_dir/elasticache-${name//[^A-Za-z0-9._-]/_}.json" -m "elasticache"$'\t'"$name" -- \
      elasticache describe-replication-groups --replication-group-id "$id" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.elasticache[] | [.identifier, .engine] | @tsv' <<< "$plan")

  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    diagram_v1_fetch_save -o "$raw_dir/opensearch-${name//[^A-Za-z0-9._-]/_}.json" -m "opensearch"$'\t'"$name" -- \
      opensearch describe-domain --domain-name "$hash_prefix-$(printf '%s' "$name" | sha1sum | head -c 5)" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.opensearch[]' <<< "$plan")

  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    diagram_v1_fetch_save -o "$raw_dir/s3-${name//[^A-Za-z0-9._-]/_}.json" -m "s3"$'\t'"$name" -- \
      s3api get-bucket-location --bucket "$name" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.s3[]' <<< "$plan")

  # --- EFS: the cluster's shared storage when the environment enables it,
  # tagged Name "<infra>-<env>-shared-storage-efs" by its label module.
  # describe-file-systems has no name filter, so filter before saving.
  if [ "$(jq '.efs' <<< "$plan")" == "true" ]
  then
    diagram_v1_fetch_save -o "$raw_dir/efs.json" \
      -f '{FileSystems: [.FileSystems[]? | select(.Name | IN($names[]))]}' \
      -a "$(jq -cn --arg n "$infrastructure-$environment-shared-storage-efs" '[$n]')" -- \
      efs describe-file-systems \
      || return 1
    if [ "$(jq '.FileSystems | length' "$raw_dir/efs.json")" -eq 0 ]
    then
      printf 'efs\t%s\n' "$infrastructure-$environment-shared-storage-efs" >> "$raw_dir/missing.tsv"
    fi
  fi

  # --- Build chain: each pipeline's CodeBuild project
  # "<infra>-<service>-<env>-codebuild" and the service's ECR repository
  # "<infra>-<service>-<env>". batch-get-projects reports what it cannot
  # find in projectsNotFound rather than failing.
  while IFS= read -r name
  do
    [ -n "$name" ] || continue
    key="${name//[^A-Za-z0-9._-]/_}"
    diagram_v1_fetch_save -o "$raw_dir/codebuild-$key.json" -- \
      codebuild batch-get-projects --names "$infrastructure-$name-$environment-codebuild" \
      || return 1
    if [ "$(jq '.projects | length' "$raw_dir/codebuild-$key.json")" -eq 0 ]
    then
      printf 'codebuild\t%s\n' "$name" >> "$raw_dir/missing.tsv"
    fi
    diagram_v1_fetch_save -o "$raw_dir/ecr-$key.json" -m "ecr"$'\t'"$name" -- \
      ecr describe-repositories --repository-names "$infrastructure-$name-$environment" \
      || [ $? -eq 2 ] || return 1
  done < <(jq -r '.services[] | select(.pipeline) | .name' <<< "$plan")

  # --- Network: the environment's VPC, tagged Name "<workspace>-ecs-vpc",
  # then its subnets and NAT gateway
  local workspace vpc_id
  workspace="$(jq -r '.workspace' <<< "$plan")"
  diagram_v1_fetch_save -o "$raw_dir/vpc.json" -- \
    ec2 describe-vpcs --filters "Name=tag:Name,Values=$workspace-ecs-vpc" \
    || return 1
  vpc_id="$(jq -r '.Vpcs[0].VpcId // empty' "$raw_dir/vpc.json")"
  if [ -z "$vpc_id" ]
  then
    printf 'vpc\t%s\n' "$workspace-ecs-vpc" >> "$raw_dir/missing.tsv"
  else
    diagram_v1_fetch_save -o "$raw_dir/subnets.json" -- \
      ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc_id" \
      || return 1
    diagram_v1_fetch_save -o "$raw_dir/nat.json" -- \
      ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$vpc_id" "Name=state,Values=available" \
      || return 1
  fi

  # --- Security groups, for data stores whose config names no services:
  # each live cluster's "ecs-sg-<cluster>", and the RDS and Aurora groups,
  # which allow the cluster groups in. ElastiCache and OpenSearch allow
  # subnet ranges instead, so theirs are not needed.
  local cluster_sg_names store_sg_ids="" file store_files=()
  cluster_sg_names="$(jq -r '.clusters[]? | select(.status == "ACTIVE") | "ecs-sg-\(.clusterName)"' "$raw_dir/ecs-clusters.json" \
    | paste -sd, -)"
  for file in "$raw_dir"/rds-*.json "$raw_dir"/aurora-*.json
  do
    [ -e "$file" ] && store_files+=("$file")
  done
  if [ "${#store_files[@]}" -gt 0 ]
  then
    store_sg_ids="$(jq -r -s '[.[] | (.DBInstances, .DBClusters)[]? | .VpcSecurityGroups[]?.VpcSecurityGroupId]
      | unique | join(",")' "${store_files[@]}")"
  fi
  if [ -n "$cluster_sg_names" ] && [ -n "$store_sg_ids" ]
  then
    diagram_v1_fetch_save -o "$raw_dir/security-groups-clusters.json" -- \
      ec2 describe-security-groups --filters "Name=group-name,Values=$cluster_sg_names" \
      || return 1
    diagram_v1_fetch_save -o "$raw_dir/security-groups-stores.json" -- \
      ec2 describe-security-groups --filters "Name=group-id,Values=$store_sg_ids" \
      || return 1
  fi

  # --- DNS: the environment's public hosted zone. list-hosted-zones-by-name
  # lists from the name onwards, so keep the exact match only.
  local zone
  zone="$(jq -r '.hosted_zone // empty' <<< "$plan")"
  if [ -n "$zone" ]
  then
    diagram_v1_fetch_save -o "$raw_dir/route53.json" \
      -f '{HostedZones: [.HostedZones[]? | select(.Name | IN($names[]))]}' \
      -a "$(jq -cn --arg n "$zone." '[$n]')" -- \
      route53 list-hosted-zones-by-name --dns-name "$zone" --max-items 1 \
      || return 1
    if [ "$(jq '.HostedZones | length' "$raw_dir/route53.json")" -eq 0 ]
    then
      printf 'hosted_zone\t%s\n' "$zone" >> "$raw_dir/missing.tsv"
    fi
  fi

  # --- Cognito: "<workspace>-ecs-auth" when the environment enables it.
  # list-user-pools is account-wide, so filter before saving.
  if [ "$(jq '.cognito' <<< "$plan")" == "true" ]
  then
    diagram_v1_fetch_save -o "$raw_dir/cognito.json" \
      -f '{UserPools: [.UserPools[]? | select(.Name | IN($names[]))]}' \
      -a "$(jq -cn --arg n "$workspace-ecs-auth" '[$n]')" -- \
      cognito-idp list-user-pools --max-results 60 \
      || return 1
    if [ "$(jq '.UserPools | length' "$raw_dir/cognito.json")" -eq 0 ]
    then
      printf 'cognito\t%s\n' "$workspace-ecs-auth" >> "$raw_dir/missing.tsv"
    fi
  fi

  tmp="$(mktemp "$raw_dir/missing.json.XXXXXX")"
  if [ -f "$raw_dir/missing.tsv" ]
  then
    cat "$raw_dir/missing.tsv"
  fi | jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {kind: .[0], name: .[1]})
    | unique | sort_by(.kind, .name)' > "$tmp"
  mv "$tmp" "$raw_dir/missing.json"
  rm -f "$raw_dir/missing.tsv"
}
