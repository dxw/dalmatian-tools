#!/usr/bin/env bash
set -e
set -o pipefail

# The jq programs below are single-quoted on purpose: $s, $t and $arns are jq
# variables, not shell ones
# shellcheck disable=SC2016

# Fetch the raw AWS responses diagram_v2_graph builds a v2 infrastructure
# diagram from, one <name>.json per call, into an existing directory
#
# Everything starts from the resources tagged with the infrastructure and
# environment, in the account's region and in us-east-1 (CloudFront, its WAF
# and hosted zones). Each describe then covers only what that inventory
# found. Calls are read-only, and IAM is read by attached policy name only,
# never by policy document.
#
# The AWS profile is resolved once and every call made with it.
#
# A failed profile lookup or inventory is fatal, as there is nothing to draw
# without it. A failed describe is warned about and its file left out, so the
# diagram is drawn without that part. The tagging API can go on listing a
# resource for a while after it is deleted, so batched describes that fail
# are retried one ARN at a time, and security groups are looked up by filter,
# which ignores ids that no longer exist.
#
# @usage  diagram_v2_fetch -i <infrastructure> -e <environment> -d <raw_dir>
function diagram_v2_fetch {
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
    err "Usage: diagram_v2_fetch -i <infrastructure> -e <environment> -d <raw_dir>"
    return 1
  fi
  if [ ! -d "$raw_dir" ]
  then
    err "Raw response directory '$raw_dir' does not exist"
    return 1
  fi

  local profile
  if ! profile="$(resolve_aws_profile -i "$infrastructure" -e "$environment")"
  then
    err "Could not resolve the AWS profile for $infrastructure $environment"
    return 1
  fi

  local save=(diagram_v2_fetch_save -p "$profile")
  local tag_filters=("Key=Infrastructure,Values=$infrastructure" "Key=Environment,Values=$environment")
  local ec2_filters=("Name=tag:Infrastructure,Values=$infrastructure" "Name=tag:Environment,Values=$environment")
  local skipped="; it is left out of the diagram"

  log_info -l "Listing resources tagged $infrastructure $environment..." -q "$QUIET_MODE" >&2
  if ! "${save[@]}" -o "$raw_dir/tagged-regional.json" -- \
    resourcegroupstaggingapi get-resources --tag-filters "${tag_filters[@]}"
  then
    err "Could not list the resources tagged for $infrastructure $environment"
    return 1
  fi
  if ! "${save[@]}" -r us-east-1 -o "$raw_dir/tagged-us-east-1.json" -- \
    resourcegroupstaggingapi get-resources --tag-filters "${tag_filters[@]}"
  then
    err "Could not list the resources tagged for $infrastructure $environment in us-east-1"
    return 1
  fi

  local inventory
  inventory="$(jq -n '[inputs.ResourceTagMappingList[]?.ResourceARN] | unique' \
    "$raw_dir/tagged-regional.json" "$raw_dir/tagged-us-east-1.json")"
  if [ "$inventory" == "[]" ]
  then
    warning "No resources carry the tags Infrastructure=$infrastructure and Environment=$environment; the diagram will be empty"
  fi

  # tagged($s; $t): the tagged ARNs for AWS service $s whose resource part
  # starts with type $t, as {arn, name} with name the resource part after $t
  local tagged='def tagged($s; $t):
    .[] | select(split(":")[2] == $s)
    | {arn: ., name: (split(":")[5:] | join(":"))}
    | select(.name | startswith($t)) | .name |= ltrimstr($t);'

  local arn name id names=() arns_json i

  log_info -l "Describing CloudFront and WAF..." -q "$QUIET_MODE" >&2
  while IFS= read -r id
  do
    "${save[@]}" -o "$raw_dir/cloudfront-$id.json" -- cloudfront get-distribution-config --id "$id" \
      || warning "cloudfront get-distribution-config failed for $id$skipped"
  done < <(jq -r "$tagged"' tagged("cloudfront"; "distribution/").name' <<< "$inventory")

  # The infrastructure Terraform's Web ACLs are CLOUDFRONT scoped, which the
  # WAF API serves only from us-east-1
  while IFS= read -r name
  do
    "${save[@]}" -r us-east-1 -o "$raw_dir/wafv2-${name%/*}.json" -- \
      wafv2 get-web-acl --name "${name%/*}" --id "${name##*/}" --scope CLOUDFRONT \
      || warning "wafv2 get-web-acl failed for ${name%/*}$skipped"
  done < <(jq -r "$tagged"' tagged("wafv2"; "global/webacl/").name' <<< "$inventory")

  log_info -l "Describing load balancers..." -q "$QUIET_MODE" >&2
  mapfile -t names < <(jq -r "$tagged"' tagged("elasticloadbalancing"; "loadbalancer/").arn' <<< "$inventory")
  for ((i = 0; i < ${#names[@]}; i += 20))
  do
    "${save[@]}" -m -o "$raw_dir/elbv2-load-balancers.json" -- \
      elbv2 describe-load-balancers --load-balancer-arns "${names[@]:i:20}" \
      && continue
    for arn in "${names[@]:i:20}"
    do
      "${save[@]}" -m -o "$raw_dir/elbv2-load-balancers.json" -- \
        elbv2 describe-load-balancers --load-balancer-arns "$arn" \
        || warning "elbv2 describe-load-balancers failed for $arn$skipped"
    done
  done
  if [ -f "$raw_dir/elbv2-load-balancers.json" ]
  then
    while IFS=$'\t' read -r arn name
    do
      if "${save[@]}" -o "$raw_dir/elbv2-listeners-$name.json" -- \
        elbv2 describe-listeners --load-balancer-arn "$arn"
      then
        while IFS= read -r arn
        do
          "${save[@]}" -o "$raw_dir/elbv2-rules-${arn##*/}.json" -- elbv2 describe-rules --listener-arn "$arn" \
            || warning "elbv2 describe-rules failed for listener ${arn##*/}$skipped"
        done < <(jq -r '.Listeners[]?.ListenerArn' "$raw_dir/elbv2-listeners-$name.json")
      else
        warning "elbv2 describe-listeners failed for $name$skipped"
      fi
    done < <(jq -r '.LoadBalancers[]? | [.LoadBalancerArn, .LoadBalancerName] | @tsv' "$raw_dir/elbv2-load-balancers.json")
  fi
  mapfile -t names < <(jq -r "$tagged"' tagged("elasticloadbalancing"; "targetgroup/").arn' <<< "$inventory")
  for ((i = 0; i < ${#names[@]}; i += 20))
  do
    "${save[@]}" -m -o "$raw_dir/elbv2-target-groups.json" -- \
      elbv2 describe-target-groups --target-group-arns "${names[@]:i:20}" \
      && continue
    for arn in "${names[@]:i:20}"
    do
      "${save[@]}" -m -o "$raw_dir/elbv2-target-groups.json" -- \
        elbv2 describe-target-groups --target-group-arns "$arn" \
        || warning "elbv2 describe-target-groups failed for $arn$skipped"
    done
  done

  log_info -l "Describing ECS clusters and services..." -q "$QUIET_MODE" >&2
  mapfile -t names < <(jq -r "$tagged"' tagged("ecs"; "cluster/").arn' <<< "$inventory")
  for ((i = 0; i < ${#names[@]}; i += 100))
  do
    "${save[@]}" -m -o "$raw_dir/ecs-clusters.json" -- ecs describe-clusters --clusters "${names[@]:i:100}" \
      || warning "ecs describe-clusters failed$skipped"
  done

  local cluster services_file task_definition role
  local -A described=()
  while IFS= read -r cluster
  do
    services_file="$raw_dir/ecs-services-$cluster.json"
    mapfile -t names < <(jq -r --arg c "$cluster" "$tagged"' tagged("ecs"; "service/\($c)/").name' <<< "$inventory" | sort)
    for ((i = 0; i < ${#names[@]}; i += 10))
    do
      "${save[@]}" -m -o "$services_file" -- \
        ecs describe-services --cluster "$cluster" --services "${names[@]:i:10}" \
        || warning "ecs describe-services failed for $cluster$skipped"
    done
    [ -f "$services_file" ] || continue

    # Only the services the graph draws: daemons and draining services are not
    while IFS= read -r task_definition
    do
      name="${task_definition##*/}"
      name="${name%:*}"
      [ -z "${described[taskdef-$name]:-}" ] || continue
      described[taskdef-$name]=1
      if ! "${save[@]}" -o "$raw_dir/ecs-taskdef-$name.json" -- \
        ecs describe-task-definition --task-definition "$task_definition" --include TAGS
      then
        warning "ecs describe-task-definition failed for $name$skipped"
        continue
      fi

      role="$(jq -r '.taskDefinition.taskRoleArn // empty | split("/")[-1]' "$raw_dir/ecs-taskdef-$name.json")"
      if [ -z "$role" ] || [ -n "${described[role-$role]:-}" ]
      then
        continue
      fi
      described[role-$role]=1
      "${save[@]}" -o "$raw_dir/iam-attached-$role.json" -- iam list-attached-role-policies --role-name "$role" \
        || warning "iam list-attached-role-policies failed for $role$skipped"
    done < <(jq -r '.services[]?
      | select(.status == "ACTIVE" and .schedulingStrategy != "DAEMON")
      | .taskDefinition // empty' "$services_file")
  done < <(jq -r "$tagged"' tagged("ecs"; "cluster/").name' <<< "$inventory")

  mapfile -t names < <(jq -r "$tagged"' tagged("autoscaling"; "autoScalingGroup:").name
    | sub(".*:autoScalingGroupName/"; "")' <<< "$inventory")
  for ((i = 0; i < ${#names[@]}; i += 50))
  do
    "${save[@]}" -m -o "$raw_dir/asg.json" -- \
      autoscaling describe-auto-scaling-groups --auto-scaling-group-names "${names[@]:i:50}" \
      || warning "autoscaling describe-auto-scaling-groups failed$skipped"
  done

  log_info -l "Describing data stores..." -q "$QUIET_MODE" >&2
  arns_json="$(jq -r "$tagged"' [tagged("rds"; "db:").arn] | join(",")' <<< "$inventory")"
  if [ -n "$arns_json" ]
  then
    "${save[@]}" -o "$raw_dir/rds-instances.json" -- \
      rds describe-db-instances --filters "Name=db-instance-id,Values=$arns_json" \
      || warning "rds describe-db-instances failed$skipped"
  fi
  arns_json="$(jq -r "$tagged"' [tagged("rds"; "cluster:").arn] | join(",")' <<< "$inventory")"
  if [ -n "$arns_json" ]
  then
    "${save[@]}" -o "$raw_dir/rds-clusters.json" -- \
      rds describe-db-clusters --filters "Name=db-cluster-id,Values=$arns_json" \
      || warning "rds describe-db-clusters failed$skipped"
  fi

  # Neither ElastiCache nor EFS list calls take ARNs, so their responses are
  # narrowed to what is tagged
  arns_json="$(jq -c "$tagged"' [tagged("elasticache"; "replicationgroup:").arn,
    tagged("elasticache"; "serverlesscache:").arn]' <<< "$inventory")"
  if [ "$arns_json" != "[]" ]
  then
    "${save[@]}" -m -o "$raw_dir/elasticache.json" -a "$arns_json" \
      -f '{ReplicationGroups: [.ReplicationGroups[]? | select(.ARN | IN($arns[]))]}' -- \
      elasticache describe-replication-groups \
      || warning "elasticache describe-replication-groups failed$skipped"
    "${save[@]}" -m -o "$raw_dir/elasticache.json" -a "$arns_json" \
      -f '{ServerlessCaches: [.ServerlessCaches[]? | select(.ARN | IN($arns[]))]}' -- \
      elasticache describe-serverless-caches \
      || warning "elasticache describe-serverless-caches failed$skipped"
  fi

  arns_json="$(jq -c "$tagged"' [tagged("elasticfilesystem"; "file-system/").arn]' <<< "$inventory")"
  if [ "$arns_json" != "[]" ]
  then
    "${save[@]}" -o "$raw_dir/efs.json" -a "$arns_json" \
      -f '{FileSystems: [.FileSystems[]? | select(.FileSystemArn | IN($arns[]))]}' -- \
      efs describe-file-systems \
      || warning "efs describe-file-systems failed$skipped"
  fi

  log_info -l "Describing the network..." -q "$QUIET_MODE" >&2
  mapfile -t names < <(jq -r "$tagged"' tagged("ec2"; "security-group/").name' <<< "$inventory")
  for ((i = 0; i < ${#names[@]}; i += 200))
  do
    id="$(IFS=,; printf '%s' "${names[*]:i:200}")"
    "${save[@]}" -m -o "$raw_dir/security-groups.json" -- \
      ec2 describe-security-groups --filters "Name=group-id,Values=$id" \
      || warning "ec2 describe-security-groups failed$skipped"
  done
  "${save[@]}" -o "$raw_dir/vpc.json" -- ec2 describe-vpcs --filters "${ec2_filters[@]}" \
    || warning "ec2 describe-vpcs failed$skipped"
  "${save[@]}" -o "$raw_dir/subnets.json" -- ec2 describe-subnets --filters "${ec2_filters[@]}" \
    || warning "ec2 describe-subnets failed$skipped"
  "${save[@]}" -o "$raw_dir/nat.json" -- ec2 describe-nat-gateways --filter "${ec2_filters[@]}" \
    || warning "ec2 describe-nat-gateways failed$skipped"

  log_info -l "Describing build pipelines..." -q "$QUIET_MODE" >&2
  while IFS= read -r name
  do
    "${save[@]}" -o "$raw_dir/codepipeline-$name.json" -- codepipeline get-pipeline --name "$name" \
      || warning "codepipeline get-pipeline failed for $name$skipped"
  done < <(jq -r "$tagged"' tagged("codepipeline"; "").name' <<< "$inventory")

  log_info -l "Describing scheduled tasks and Cognito..." -q "$QUIET_MODE" >&2
  arns_json="$(jq -c "$tagged"' [tagged("events"; "rule/").arn]' <<< "$inventory")"
  if [ "$arns_json" != "[]" ]
  then
    if "${save[@]}" -o "$raw_dir/events-rules.json" -a "$arns_json" \
      -f '{Rules: [.Rules[]? | select(.Arn | IN($arns[]))]}' -- events list-rules
    then
      while IFS= read -r name
      do
        "${save[@]}" -o "$raw_dir/events-targets-$name.json" -- events list-targets-by-rule --rule "$name" \
          || warning "events list-targets-by-rule failed for $name$skipped"
      done < <(jq -r '.Rules[].Name' "$raw_dir/events-rules.json")
    else
      warning "events list-rules failed$skipped"
    fi
  fi

  arns_json="$(jq -c "$tagged"' [tagged("cognito-idp"; "userpool/").name]' <<< "$inventory")"
  if [ "$arns_json" != "[]" ]
  then
    "${save[@]}" -o "$raw_dir/cognito.json" -a "$arns_json" \
      -f '{UserPools: [.UserPools[]? | select(.Id | IN($arns[]))]}' -- \
      cognito-idp list-user-pools --max-results 60 \
      || warning "cognito-idp list-user-pools failed$skipped"
  fi
}
