include "common";

# Build the diagram graph model from raw v2 AWS CLI responses.
#
# Input: one object keyed by raw file basename (see diagram_v2_graph).
# Args:  $infrastructure, $environment, $project, $prefix_hash,
#        $cognito_policies ({service name: Cognito task policy name}).
#
# Node ids are "<kind>_<logical name>", where the logical name is the
# Terraform key recovered from the resource name, so ids never carry AWS
# identifiers. Client labels and details are fixed strings or come from
# engine names, versions and public aliases; identifiers only go in attrs.

. as $raw
| "\($project)-\($infrastructure)-\($environment)" as $prefix

# --- helpers (slug, uniquify, logical, node, edge, pretty_engine,
# major_version, tag_map and sg_ports come from common.jq) -----------------

| def arn_resource: split(":")[5:] | join(":");

# --- tag inventory ---------------------------------------------------------

  [($raw["tagged-regional"], $raw["tagged-us-east-1"]) | .ResourceTagMappingList[]?
   | {arn: .ResourceARN, tags: (.Tags | tag_map)}] as $inventory

| def inventory($service; $type):
    $inventory[]
    | select((.arn | split(":")[2]) == $service)
    | (.arn | arn_resource) as $r
    | select($r | startswith($type))
    | . + {name: ($r | ltrimstr($type))};

  def tags_for($arn): ([$inventory[] | select(.arn == $arn) | .tags] | first) // {};

# --- network ---------------------------------------------------------------

  [$raw.vpc.Vpcs[]?
   | node("vpc"; (.Tags | tag_map | .Name | logical("\($prefix)-infrastructure"));
       "VPC"; .CidrBlock; "engineer"; null; {vpc_id: .VpcId, cidr: .CidrBlock})
   + {vpc_id: .VpcId}] as $vpcs

| def vpc_node_id($vpc_id): ([$vpcs[] | select(.vpc_id == $vpc_id) | .id] | first);

  # Subnet tier from the Name tag "<prefix>-infrastructure-<tier>-<az>"
  def subnet_tier:
    .Tags | tag_map | .Name // ""
    | ltrimstr("\($prefix)-infrastructure-") | split("-")[0]
    | select(IN("public", "private"));

  [$raw.subnets.Subnets[]? | {id: .SubnetId, vpc: .VpcId, az: .AvailabilityZone, tier: (subnet_tier // null)}
   | select(.tier != null)] as $subnets

| def tier_of_subnet($subnet_id): ([$subnets[] | select(.id == $subnet_id) | .tier] | first);

  def subnet_tier_nodes:
    $subnets | group_by(.tier)[]
    | (.[0].tier) as $tier
    | (map(.az) | unique | length) as $azs
    | node("subnet_tier"; $tier; "\($tier[0:1] | ascii_upcase)\($tier[1:]) subnets";
        "\($azs) AZs"; "engineer"; vpc_node_id(.[0].vpc); {subnet_ids: map(.id)});

  def nat_nodes:
    $raw.nat.NatGateways[]?
    | node("nat"; (.Tags | tag_map | .Name | logical("\($prefix)-infrastructure-nat"));
        "NAT gateway"; "Outbound internet"; "engineer";
        "subnet_tier_\(tier_of_subnet(.SubnetId) // "public")";
        {nat_gateway_id: .NatGatewayId, public_ips: [.NatGatewayAddresses[]?.PublicIp]});

  def bastion_nodes:
    inventory("ec2"; "instance/")
    | select(.tags.Name == "\($prefix)-infrastructure-bastion")
    | node("bastion"; (.tags.Name | logical("\($prefix)-infrastructure-bastion"));
        "Bastion"; .tags.Name; "engineer"; "subnet_tier_public"; {instance_id: .name, arn: .arn});

# --- ECS -------------------------------------------------------------------

  ([inventory("ecs"; "cluster/") | select(.name != "\($prefix)-infrastructure-utilities")
   | {name, arn, id: "ecs_cluster_\(.name | logical("\($prefix)-infrastructure"))"}]
  | sort_by(.name) | uniquify) as $clusters

| def cluster_id_by_arn($arn): ([$clusters[] | select(.arn == $arn) | .id] | first);

  # Services come from describe-services on each tagged cluster. Daemon
  # services (Datadog agent, logspout) are platform plumbing and are not
  # drawn, nor are services that are draining or gone.
  ([$clusters[] as $c
   | $raw["ecs-services-\($c.name)"].services[]?
   | select(.status == "ACTIVE" and .schedulingStrategy != "DAEMON")
   | {name: .serviceName, arn: .serviceArn, cluster: $c, desired: .desiredCount,
      id: "ecs_service_\(.serviceName | slug)",
      target_groups: [.loadBalancers[]?.targetGroupArn],
      family: (.taskDefinition | split("/")[-1] | split(":")[0])}
   | . + {task_role: ($raw["ecs-taskdef-\(.family)"].taskDefinition.taskRoleArn // "" | split("/")[-1])}
  ] | sort_by(.cluster.name, .name) | uniquify) as $services

| def cluster_nodes:
    $clusters[]
    | node("ecs_cluster"; ""; "ECS cluster"; .name; "engineer"; "subnet_tier_private"; {arn: .arn})
      + {id};

  def utilities_cluster_nodes:
    inventory("ecs"; "cluster/")
    | select(.name == "\($prefix)-infrastructure-utilities")
    | node("utilities_cluster"; (.name | logical("\($prefix)-infrastructure-utilities"));
        "Utilities cluster"; .name; "engineer"; null; {arn: .arn});

  def service_nodes:
    $services[]
    | node("ecs_service"; ""; .name; "Container service"; "client"; .cluster.id;
        {arn: .arn, desired_count: .desired, task_definition_family: .family})
      + {id};

  def capacity_nodes:
    ([$clusters[] | select(.name == "\($prefix)-infrastructure") | .id] | first) as $cluster
    | $raw.asg.AutoScalingGroups[]?
    | ([.Instances[]?.InstanceType] | unique | join(", ") | if . == "" then "EC2" else . end) as $types
    | node("ecs_capacity"; (.AutoScalingGroupName | logical("\($prefix)-infrastructure-ecs-cluster"));
        "EC2 capacity"; "\($types), min \(.MinSize) / desired \(.DesiredCapacity) / max \(.MaxSize)";
        "engineer"; $cluster; {asg_name: .AutoScalingGroupName, arn: .AutoScalingGroupARN});

# --- load balancers --------------------------------------------------------

  ([$raw["elbv2-load-balancers"].LoadBalancers[]?
   | (.Scheme == "internal") as $internal
   | (if $internal then "alb_internal" else "alb" end) as $kind
   | (tags_for(.LoadBalancerArn).Name // ""
      | ltrimstr("\($prefix)-infrastructure-ecs-cluster-service") | ltrimstr("-internal")
      | logical("")) as $logical
   | {id: "\($kind)_\($logical)", kind: $kind, logical: $logical, internal: $internal,
      arn: .LoadBalancerArn, name: .LoadBalancerName, dns_name: .DNSName,
      security_groups: .SecurityGroups}
   | . + {target_groups: [
       $raw["elbv2-listeners-\(.name)"].Listeners[]? as $listener
       | $raw["elbv2-rules-\($listener.ListenerArn | split("/")[-1])"].Rules[]?.Actions[]?
       | (.TargetGroupArn, .ForwardConfig.TargetGroups[]?.TargetGroupArn)
       | select(. != null)
       | {arn: ., protocol: $listener.Protocol}] | unique}
  ] | sort_by(.arn) | uniquify) as $lbs

| [$lbs[] | select(.internal | not)] as $public_lbs

| ([inventory("s3"; "") | {name, arn, id: "s3_\(.name | slug)"}] | sort_by(.name) | uniquify) as $buckets

| def bucket_id($name): ([$buckets[] | select(.name == $name) | .id] | first);

  def lb_nodes:
    $lbs[]
    | if .internal
      then node(.kind; .logical; "Internal load balancer"; "Private service routing"; "engineer";
          "subnet_tier_private"; {arn, name, dns_name, security_groups})
      else node(.kind; .logical; "Load balancer"; "Public HTTPS"; "client";
          "subnet_tier_public"; {arn, name, dns_name, security_groups})
      end
    + {id};

  # ALB -> service when a listener rule forwards to one of the service's target groups
  def lb_service_edges:
    $lbs[] as $lb
    | $services[] as $s
    | $lb.target_groups[]
    | select(.arn | IN($s.target_groups[]))
    | edge($lb.id; $s.id; .protocol; (if $lb.internal then "engineer" else "client" end));

# --- edge: WAF, CloudFront, DNS ---------------------------------------------

  ([$raw | to_entries[] | select(.key | startswith("wafv2-")) | .value.WebACL
   | select(. != null)
   | {id: "waf_\(.Name | logical($prefix))", arn: .ARN, web_acl_id: .Id, name: .Name}]
   | sort_by(.arn) | uniquify) as $wafs

| ([inventory("cloudfront"; "distribution/") as $d
   | $raw["cloudfront-\($d.name)"].DistributionConfig
   | select(. != null)
   | ($d.tags.Name // "") as $name
   | (if ($name | startswith("\($prefix)-infrastructure-ecs-cluster-service-"))
      then $name | ltrimstr("\($prefix)-infrastructure-ecs-cluster-service-")
      else .DefaultCacheBehavior.TargetOriginId | rtrimstr("-default")
      end | slug) as $logical
   | {id: "cloudfront_\($logical)", logical: $logical, arn: $d.arn, distribution_id: $d.name,
      aliases: (.Aliases.Items // []), web_acl: (.WebACLId // ""),
      origins: [.Origins.Items[]?.DomainName]}
  ] | sort_by(.arn) | uniquify) as $distributions

| def waf_for($distribution):
    [$wafs[] | select($distribution.web_acl != "" and
      (.arn == $distribution.web_acl or .web_acl_id == $distribution.web_acl))] | first;

  # An origin is the ALB when it is the ALB's DNS name, or the infrastructure's
  # "alb.<domain>" Route 53 alias when there is only one public ALB to mean.
  def origin_lbs($origin):
    $public_lbs[]
    | select(($origin | ascii_downcase) == (.dns_name | ascii_downcase)
        or (($origin | startswith("alb.")) and ($public_lbs | length) == 1));

  def cloudfront_nodes:
    $distributions[]
    | (if (.aliases | length) > 1 then "Also \(.aliases[1:] | join(", "))" else "Content delivery network" end) as $detail
    | node("cloudfront"; .logical; (.aliases[0] // .logical); $detail; "client"; null;
        {arn, distribution_id, aliases, origins})
      + {id};

  def cloudfront_edges:
    $distributions[] as $d
    | ($d.origins[] as $origin | origin_lbs($origin) | edge($d.id; .id; "HTTPS"; "client")),
      ($d.origins[] | capture("^(?<bucket>.+)\\.s3[.-]") | bucket_id(.bucket) | select(. != null)
       | edge($d.id; .; "origin"; "client")),
      (waf_for($d) | select(. != null) | edge(.id; $d.id; "filters"; "client"));

  def waf_nodes:
    $wafs[]
    | node("waf"; ""; "Web application firewall"; "AWS WAF"; "client"; null; {arn, name})
      + {id};

  # Where users first arrive: a distribution's WAF, else the distribution,
  # plus any public ALB no distribution fronts.
  def entry_points:
    ([$distributions[] as $d | (waf_for($d).id // $d.id)]
     + [$public_lbs[] | .id as $lb
        | select([$distributions[] | .origins[] as $o | origin_lbs($o) | .id] | index($lb) | not)
        | $lb])
    | unique;

  def users_nodes:
    if (entry_points | length) > 0
    then node("users"; "internet"; "Users"; "Public internet"; "client"; null; {})
    else empty end;

  def users_edges: entry_points[] | edge("users_internet"; .; ""; "client");

  ([inventory("route53"; "hostedzone/")] | sort_by(.arn)) as $zones

| def dns_nodes:
    $zones | to_entries[]
    | node("dns"; "zone_\(.key + 1)"; "DNS"; "Route 53 hosted zone"; "client"; null;
        {zone_id: .value.name, arn: .value.arn});

  def dns_edges:
    ($zones | to_entries[] | "dns_zone_\(.key + 1)") as $dns
    | (if ($distributions | length) > 0 then $distributions[].id else $public_lbs[].id end)
    | edge($dns; .; ""; "client");

# --- data stores -------------------------------------------------------------

  ($raw["security-groups"].SecurityGroups // []) as $sgs

| def sg_ids_named($names): [$sgs[] | select(.GroupName | IN($names[])) | .GroupId];

  def rds_key: ltrimstr("h\($prefix_hash)-") | ltrimstr("\($prefix_hash)-");

  ([($raw["rds-instances"].DBInstances[]? | select(.DBClusterIdentifier == null)
    | (.DBInstanceIdentifier | rds_key) as $key
    | {kind: "rds", key: $key, label: "Database",
       detail: "\(.Engine | pretty_engine) \(.Engine as $engine | .EngineVersion | major_version($engine))",
       sg_ids: ([.VpcSecurityGroups[]?.VpcSecurityGroupId] + sg_ids_named(["\($prefix)-infrastructure-rds-\($key)"])),
       attrs: {identifier: .DBInstanceIdentifier, arn: .DBInstanceArn, endpoint: .Endpoint.Address, class: .DBInstanceClass}}),
   ($raw["rds-clusters"].DBClusters[]?
    | (.DBClusterIdentifier | rds_key) as $key
    | {kind: "aurora", key: $key, label: "Database",
       detail: "\(.Engine | pretty_engine) \(.Engine as $engine | .EngineVersion | major_version($engine))",
       sg_ids: ([.VpcSecurityGroups[]?.VpcSecurityGroupId] + sg_ids_named(["\($prefix)-infrastructure-rds-\($key)"])),
       attrs: {identifier: .DBClusterIdentifier, arn: .DBClusterArn, endpoint: .Endpoint}}),
   ($raw.elasticache.ReplicationGroups[]?
    | (tags_for(.ARN).Name // (.Description // "" | ltrimstr("ElastiCache replication group for \($prefix) "))
       | ltrimstr("\($prefix)-")) as $key
    | {kind: "elasticache", key: $key, label: "Cache", detail: (.Engine // "redis" | pretty_engine),
       sg_ids: sg_ids_named(["\($prefix)-infrastructure-elasticache-\($key)"]),
       attrs: {replication_group_id: .ReplicationGroupId, arn: .ARN, node_type: .CacheNodeType}}),
   ($raw.elasticache.ServerlessCaches[]?
    | (tags_for(.ARN).Name // .ServerlessCacheName | ltrimstr("\($prefix)-")) as $key
    | {kind: "elasticache", key: $key, label: "Cache", detail: (.Engine | pretty_engine),
       sg_ids: ((.SecurityGroupIds // []) + sg_ids_named(["\($prefix)-infrastructure-elasticache-\($key)"])),
       attrs: {serverless_cache_name: .ServerlessCacheName, arn: .ARN}}),
   ($raw.efs.FileSystems[]?
    | {kind: "efs", key: (.Name // "" | ltrimstr($prefix)), label: "Shared file storage", detail: "Network file system",
       sg_ids: sg_ids_named(["\($prefix)-infrastructure-ecs-cluster-efs"]),
       attrs: {file_system_id: .FileSystemId, arn: .FileSystemArn}})
  ] | map(. + {id: "\(.kind)_\(.key | logical(""))"})
    | sort_by(.kind, .key, (.attrs | tojson)) | uniquify) as $stores

| def store_nodes:
    $stores[]
    | {id, kind, label, detail, audience: "client", group: "subnet_tier_private", attrs};

  # Ports a store's security groups open to a source security group
  def ports($store_sg_ids; $source_sg): sg_ports($sgs; $store_sg_ids; $source_sg);

  # Services share their cluster's container-instance security group, so the
  # honest edge is cluster -> store; the client view draws it from each service.
  def store_edges:
    $clusters[] as $c
    | ([$sgs[] | select(.GroupName == "\($c.name)-ecs-cluster-container-instances") | .GroupId] | first) as $cluster_sg
    | select($cluster_sg != null)
    | $stores[] as $s
    | ports($s.sg_ids; $cluster_sg) as $ports
    | select($ports != "")
    | edge($c.id; $s.id; $ports; "engineer"),
      ($services[] | select(.cluster.id == $c.id) | edge(.id; $s.id; $ports; "client"));

# --- S3 --------------------------------------------------------------------

  # Platform buckets start with the resource prefix hash; custom buckets are
  # named by their tfvars key and are the client's.
  def s3_nodes:
    $buckets[]
    | if (.name | startswith($prefix_hash))
      then node("s3"; ""; .name; "Platform bucket"; "engineer"; null; {bucket: .name, arn: .arn})
      else node("s3"; ""; "File storage"; "S3 bucket"; "client"; null; {bucket: .name, arn: .arn})
      end
    + {id};

# --- Cognito ---------------------------------------------------------------

  ([$raw.cognito.UserPools[]?
   | {id: "cognito_\(.Name | logical($prefix))", name: .Name, pool_id: .Id}]
   | sort_by(.name, .pool_id) | uniquify) as $pools

| def cognito_nodes:
    $pools[]
    | {id, kind: "cognito", label: "User sign-in", detail: "Cognito user pool",
       audience: "client", group: null, attrs: {user_pool_id: .pool_id, name: .name}};

  # Drawn when the Dalmatian Cognito task policy (an exact, hashed name) is
  # attached to the service's task role. Policy names only, never documents.
  def cognito_edges:
    $services[] as $s
    | select($cognito_policies[$s.name] != null)
    | select([$raw["iam-attached-\($s.task_role)"].AttachedPolicies[]?.PolicyName]
        | index($cognito_policies[$s.name]))
    | $pools[]
    | edge($s.id; .id; ""; "client");

# --- build chain -----------------------------------------------------------

  def build_nodes_and_edges:
    $services[] as $s
    | ([inventory("codepipeline"; "") | select(.name | endswith("ecs-service-\($s.name)"))] | first) as $pipeline
    | ([inventory("codebuild"; "project/") | select(.name | endswith("ecs-service-\($s.name)"))] | first) as $build
    | ([inventory("ecr"; "repository/") | select(.name == "\($prefix)-\($s.name)")] | first) as $ecr
    | ($s.id | ltrimstr("ecs_service_")) as $logical
    | ($pipeline | select(. != null)
        | node("pipeline"; $logical; "\($s.name) pipeline"; "CodePipeline"; "client"; null;
            {name, arn} + ($raw["codepipeline-\(.name)"].pipeline | pipeline_source // {}))),
      ($build | select(. != null)
        | node("codebuild"; $logical; .name; "CodeBuild project"; "engineer"; null; {arn})),
      ($ecr | select(. != null)
        | node("ecr"; $logical; .name; "ECR repository"; "engineer"; null; {arn})),
      edge("pipeline_\($logical)"; "codebuild_\($logical)"; "builds"; "engineer"),
      edge("codebuild_\($logical)"; "ecr_\($logical)"; "pushes"; "engineer"),
      edge("ecr_\($logical)"; $s.id; "image"; "engineer"),
      edge("pipeline_\($logical)"; $s.id; "deploys"; "client");

  # The repositories the pipelines build from (common.jq), keyed like the
  # pipeline nodes above
  def repository_nodes_and_edges:
    [$services[] as $s
     | ([inventory("codepipeline"; "") | select(.name | endswith("ecs-service-\($s.name)"))] | first)
     | select(. != null)
     | {id: "pipeline_\($s.id | ltrimstr("ecs_service_"))",
        source: ($raw["codepipeline-\(.name)"].pipeline | pipeline_source // null)}] as $pipelines
    | repository_nodes($pipelines), repository_edges($pipelines);

# --- scheduled tasks -------------------------------------------------------

  # Scheduled task definitions are "<prefix>-<service>_<task>"
  def service_for_family($family):
    [$services[] | "\($prefix)-\(.name)" as $service_family
     | select($family == $service_family or ($family | startswith("\($service_family)_")))]
    | max_by(.name | length);

  ([$raw["events-rules"].Rules[]? as $rule
    | $raw["events-targets-\($rule.Name)"].Targets[]?
    | select(.EcsParameters != null)
    | (.EcsParameters.TaskDefinitionArn | split("/")[-1] | split(":")[0]) as $family
    | service_for_family($family) as $s
    | ($rule.Name | ltrimstr("\($prefix)-")) as $name
    | {id: "scheduled_task_\($name | slug)", name: $name, rule: $rule, target_id: .Id,
       family: $family, service_id: $s.id, cluster_id: (cluster_id_by_arn(.Arn) // $s.cluster.id)}]
   | sort_by(.rule.Arn, .target_id) | uniquify) as $scheduled

| def scheduled_nodes_and_edges:
    $scheduled[]
    | node("scheduled_task"; ""; .name; (.rule.ScheduleExpression // ""); "engineer"; .cluster_id;
        {rule_arn: .rule.Arn, task_definition_family: .family}) + {id},
      (select(.service_id != null) | edge(.id; .service_id; "runs"; "engineer"));

# --- engineer-only inventory -----------------------------------------------

  ([inventory("lambda"; "function:")
    | {name, arn, id: "lambda_\(.name | ltrimstr("\($prefix)-") | ltrimstr("\($prefix_hash)-") | slug)"}]
   | sort_by(.arn) | uniquify) as $lambdas

| def lambda_nodes:
    $lambdas[]
    | node("lambda"; ""; .name; "Lambda function"; "engineer"; null; {arn}) + {id};

# --- assemble --------------------------------------------------------------

  ([users_nodes, dns_nodes, waf_nodes, cloudfront_nodes, lb_nodes,
   ($vpcs[] | del(.vpc_id)), subnet_tier_nodes, nat_nodes, bastion_nodes,
   cluster_nodes, utilities_cluster_nodes, capacity_nodes, service_nodes,
   store_nodes, s3_nodes, cognito_nodes, lambda_nodes,
   (build_nodes_and_edges, repository_nodes_and_edges, scheduled_nodes_and_edges | select(has("id")))]
  # Collisions across collections (rare): keep every node, suffixing later ones
  | unique | sort_by(.id, tojson) | uniquify) as $nodes

| [$nodes[].id] as $ids

| {
    infrastructure: $infrastructure,
    environment: $environment,
    nodes: ($nodes | map(.group = (if .group != null and (.group | IN($ids[])) then .group else null end))),
    edges: ([users_edges, dns_edges, cloudfront_edges, lb_service_edges, store_edges,
             cognito_edges,
             (build_nodes_and_edges, repository_nodes_and_edges, scheduled_nodes_and_edges | select(has("from")))]
            | map(select((.from | IN($ids[])) and (.to | IN($ids[]))))
            | unique_by([.from, .to, .label])
            | sort_by(.from, .to, .label))
  }
