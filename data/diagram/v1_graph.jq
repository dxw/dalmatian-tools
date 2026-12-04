include "common";
include "v1_config";

# Build the diagram graph model from raw v1 AWS CLI responses.
#
# Input: one object keyed by raw file basename (see diagram_v1_graph), with
#        "config" holding the infrastructure's dalmatian.yml entry.
# Args:  $infrastructure, $environment.
#
# v1 resources carry no inventory tags, so the config is the index: every
# node is something the config declares and a response confirms is live,
# matched on the name the v1 Terraform gives it. Nothing in a response that
# the config does not name is drawn, so another infrastructure sharing the
# account never appears. Node ids come from config names; client labels and
# details are fixed strings or come from engines, versions and public
# aliases; identifiers only go in attrs.

. as $raw
| ($raw.config // {}) as $cfg
| "\($infrastructure)-\($environment)" as $ie
| ($cfg | v1_services($infrastructure; $environment)) as $declared

| def response($kind; $name): $raw["\($kind)-\($name | v1_file_key)"];

# --- ECS -------------------------------------------------------------------

  ([$cfg | v1_clusters($infrastructure; $environment)[] as $c
    | ([$raw["ecs-clusters"].clusters[]? | select(.clusterName == $c.name and .status == "ACTIVE")] | first) as $live
    | select($live != null)
    | $c + {id: "ecs_cluster_\($c.logical)", arn: $live.clusterArn}]
   | uniquify) as $clusters

| [$raw | to_entries[] | select(.key | startswith("ecs-services-")) | .value.services[]?
   | select(.status == "ACTIVE" and .schedulingStrategy != "DAEMON")] as $live_services

| ([$declared[] as $d
    | ([$clusters[] | select(.name == $d.cluster)] | first) as $c
    | select($c != null)
    | ([$live_services[] | select(.serviceName == $d.name
        and ((.clusterArn // "" | split("/")[-1]) == $c.name))] | first) as $s
    | select($s != null)
    | {name: $d.name, parent: $d.parent, id: "ecs_service_\($d.name | slug)",
       cluster_id: $c.id, cluster_logical: $c.logical,
       arn: $s.serviceArn, desired: $s.desiredCount,
       task_definition: ($s.taskDefinition // "" | split("/")[-1])}]
   | sort_by(.name) | uniquify) as $services

| def service_id($name): [$services[] | select(.name == $name) | .id] | first;

  # A service and its workers, which run the same application
  def service_family_ids($name): $services[] | select(.parent == $name) | .id;

  def cluster_nodes:
    $clusters[]
    | node("ecs_cluster"; ""; "ECS cluster"; .name; "engineer"; "subnet_tier_private"; {arn}) + {id};

  def service_nodes:
    $services[]
    | node("ecs_service"; ""; .name; "Container service"; "client"; .cluster_id;
        {arn, desired_count: .desired, task_definition}) + {id};

# --- load balancers --------------------------------------------------------

  # Shared load balancers are "<infra>-<env>-<name>", one infrastructure's
  # own; a service with a port and not behind one has its own,
  # "<infra>-<env>-<service>"
  ([($cfg.shared_loadbalancer[]? | select(.name != null) as $l
     | (response("elbv2-shared"; $l.name).LoadBalancers[0]? // empty)
     | {shared: true, logical: "shared_\($l.name | slug)", key: $l.name,
        services: ($l.in_use_by // []), lb: .}),
    ($declared[] | select(.own_lb) as $d
     | (response("elbv2-service"; $d.name).LoadBalancers[0]? // empty)
     | {shared: false, logical: ($d.name | slug), key: $d.name, services: [$d.name], lb: .})
   | (.lb.Scheme == "internal") as $internal
   | (if $internal then "alb_internal" else "alb" end) as $kind
   | . + {internal: $internal, kind: $kind, id: "\($kind)_\(.logical)",
          attrs: {arn: .lb.LoadBalancerArn, name: .lb.LoadBalancerName, dns_name: .lb.DNSName}}
   | del(.lb)]
  | sort_by(.id) | uniquify) as $lbs

| [$lbs[] | select(.internal | not)] as $public_lbs

  # A service's own load balancer, else the shared one it is behind
| def lb_for_service($name):
    [($lbs[] | select((.shared | not) and .key == $name)),
     ($lbs[] | select(.shared and any(.services[]; . == $name)))] | first;

  def lb_nodes:
    $lbs[]
    | if .internal
      then node(.kind; ""; "Internal load balancer"; "Private service routing"; "engineer"; "subnet_tier_private"; .attrs)
      elif .shared
      then node(.kind; ""; "Load balancer"; "Shared load balancer"; "client"; "subnet_tier_public"; .attrs)
      else node(.kind; ""; "Load balancer"; "Public HTTPS"; "client"; "subnet_tier_public"; .attrs)
      end
    + {id};

  def lb_service_edges:
    $lbs[] as $lb
    | $lb.services[] | service_id(.) | select(. != null)
    | edge($lb.id; .; "HTTPS"; (if $lb.internal then "engineer" else "client" end));

# --- CloudFront and WAF ----------------------------------------------------

  # A service's distribution is the one whose default origin is
  # "<infra>-<service>-<env>-default-origin"
  ([$declared[] as $d
    | ([$raw.cloudfront.Items[]?
        | select(.DefaultCacheBehavior.TargetOriginId == "\($infrastructure)-\($d.name)-\($environment)-default-origin")]
       | first) as $dist
    | select($dist != null)
    | {service: $d.name, id: "cloudfront_\($d.name | slug)",
       aliases: ($dist.Aliases.Items // []), web_acl: ($dist.WebACLId // ""),
       attrs: {arn: $dist.ARN, distribution_id: $dist.Id, aliases: ($dist.Aliases.Items // []),
               domain_name: $dist.DomainName, web_acl: ($dist.WebACLId // "")}}]
   | sort_by(.id) | uniquify) as $distributions

  # A configured WAF is the regional Web ACL
  # "<infra>-<waf>-waf-<env>-<waf>-acl", associated with load balancers.
  # CloudFront distributions are covered by "<infra>-<env>-cf-web-acl"
  # when their WebACLId names it.
| ([($cfg.waf[]? | select(.name != null) as $w
     | "\($infrastructure)-\($w.name)-waf-\($environment)-\($w.name)-acl" as $acl_name
     | ($raw["wafv2-regional"].WebACLs[]? | select(.Name == $acl_name))
     | {id: "waf_\($w.name | slug)", cloudfront: false, arn: .ARN, associations: ($w.associations // {}),
        attrs: {arn: .ARN, name: .Name}}),
    ($raw["wafv2-cloudfront"].WebACLs[]? | select(.Name == "\($ie)-cf-web-acl")
     | {id: "waf_cloudfront", cloudfront: true, arn: .ARN, associations: {},
        attrs: {arn: .ARN, name: .Name}})]
   | unique_by(.id) | sort_by(.id) | uniquify) as $wafs

| def waf_for_distribution($d):
    [$wafs[] | select(.cloudfront and $d.web_acl != "" and .arn == $d.web_acl)] | first;

  # Load balancers a regional WAF is associated with in the config
  def waf_lbs($w):
    ($w.associations.shared_loadbalancers[]? as $name | $lbs[] | select(.shared and .key == $name)),
    ($w.associations.service_loadbalancers[]? as $name | $lbs[] | select((.shared | not) and .key == $name));

  def waf_nodes:
    $wafs[]
    | node("waf"; ""; "Web application firewall"; "AWS WAF"; "client"; null; .attrs) + {id};

  def cloudfront_nodes:
    $distributions[]
    | (if (.aliases | length) > 1 then "Also \(.aliases[1:] | join(", "))" else "Content delivery network" end) as $detail
    | node("cloudfront"; ""; (.aliases[0] // .service); $detail; "client"; null; .attrs) + {id};

  def edge_layer_edges:
    ($distributions[] as $d
     | (lb_for_service($d.service) | select(. != null) | edge($d.id; .id; "HTTPS"; "client")),
       (waf_for_distribution($d) | select(. != null) | edge(.id; $d.id; "filters"; "client"))),
    ($wafs[] | select(.cloudfront | not) as $w | waf_lbs($w) | edge($w.id; .id; "filters"; "client"));

  # Where users first arrive: a distribution's WAF, else the distribution,
  # plus each public load balancer no distribution fronts (or the WAF in
  # front of it)
  def entry_points:
    ([$distributions[] as $d | lb_for_service($d.service) | select(. != null) | .id] | unique) as $fronted
    | ([$distributions[] as $d | (waf_for_distribution($d).id // $d.id)]
       + [$public_lbs[] | select(.id | IN($fronted[]) | not) as $lb
          | ([$wafs[] | select(.cloudfront | not) as $w | select([waf_lbs($w) | .id] | index($lb.id)) | .id] | first)
            // $lb.id])
    | unique;

  def users_nodes:
    if (entry_points | length) > 0
    then node("users"; "internet"; "Users"; "Public internet"; "client"; null; {})
    else empty end;

  def users_edges: entry_points[] | edge("users_internet"; .; ""; "client");

# --- data stores -------------------------------------------------------------

  ([($cfg.rds[]? | select(.identifier != null) as $c
     | (response("rds"; $c.identifier).DBInstances[0]? // empty)
     | {kind: "rds", key: $c.identifier, label: "Database",
        detail: "\(.Engine | pretty_engine) \(.Engine as $engine | .EngineVersion | major_version($engine))",
        uses: [$c.in_use_by[]? | {service: ., label: ""}],
        access: "security_group", sg_ids: [.VpcSecurityGroups[]?.VpcSecurityGroupId],
        attrs: {identifier: .DBInstanceIdentifier, arn: .DBInstanceArn, endpoint: .Endpoint.Address, class: .DBInstanceClass}}),
    ($cfg.aurora[]? | select(.identifier != null) as $c
     | (response("aurora"; $c.identifier).DBClusters[0]? // empty)
     | {kind: "aurora", key: $c.identifier, label: "Database",
        detail: "\(.Engine | pretty_engine) \(.Engine as $engine | .EngineVersion | major_version($engine))",
        uses: [$c.in_use_by[]? | {service: ., label: ""}],
        access: "security_group", sg_ids: [.VpcSecurityGroups[]?.VpcSecurityGroupId],
        attrs: {identifier: .DBClusterIdentifier, arn: .DBClusterArn, endpoint: .Endpoint}}),
    ($cfg.elasticache_cluster[]? | select(.identifier != null) as $c
     | (response("elasticache"; $c.identifier).ReplicationGroups[0]? // empty)
     | {kind: "elasticache", key: $c.identifier, label: "Cache",
        detail: (.Engine // $c.engine // "redis" | pretty_engine),
        uses: [$c.in_use_by[]? | {service: ., label: ""}],
        access: "subnets",
        port: ((.NodeGroups[0]?.PrimaryEndpoint.Port // .ConfigurationEndpoint.Port // 6379) | tostring),
        attrs: {replication_group_id: .ReplicationGroupId, arn: .ARN, node_type: .CacheNodeType}}),
    ($cfg.opensearch_cluster[]? | select(.identifier != null) as $c
     | (response("opensearch"; $c.identifier).DomainStatus // empty)
     | {kind: "opensearch", key: $c.identifier, label: "Search",
        detail: (.EngineVersion // "OpenSearch" | gsub("_"; " ")),
        uses: [$c.in_use_by[]? | {service: ., label: ""}],
        access: "subnets", port: "443",
        attrs: {domain_name: .DomainName, arn: .ARN, endpoint: (.Endpoint // .Endpoints.vpc),
                instance_type: .ClusterConfig.InstanceType, instance_count: .ClusterConfig.InstanceCount}}),
    ($cfg.s3[]? | select(.name != null) as $c
     | (response("s3"; $c.name) // empty)
     | {kind: "s3", key: $c.name, label: "File storage", detail: "S3 bucket",
        uses: [($c.policy[$environment]? // {}) | to_entries[] | .key as $access
               | .value.services[]? | {service: ., label: $access}],
        attrs: {bucket: $c.name}}),
    # EFS is mounted by the environment's main cluster
    (select($cfg | v1_efs_enabled($environment))
     | ($raw.efs.FileSystems[]? | select(.Name == "\($ie)-shared-storage-efs"))
     | {kind: "efs", key: "main", label: "Shared file storage", detail: "Network file system",
        uses: [$services[] | select(.cluster_logical == "main") | {service: .name, label: "NFS", exact: true}],
        attrs: {file_system_id: .FileSystemId, arn: .FileSystemArn, name: .Name}})]
   | map(. + {id: "\(.kind)_\(.key | slug)"})
   | sort_by(.kind, .key) | uniquify) as $stores

| def store_nodes:
    $stores[]
    | {id, kind, label, detail, audience: "client",
       group: (if .kind == "s3" then null else "subnet_tier_private" end), attrs};

  ($raw["security-groups-clusters"].SecurityGroups // []) as $cluster_sgs
| ($raw["security-groups-stores"].SecurityGroups // []) as $store_sgs

  # Each cluster's container instances are in "ecs-sg-<cluster>"
| def cluster_sg($c): [$cluster_sgs[] | select(.GroupName == "ecs-sg-\($c.name)") | .GroupId] | first;

  # The ports a store is reachable on from a cluster, for a store whose
  # config names no services: RDS and Aurora allow cluster security groups
  # in; ElastiCache and OpenSearch allow the subnets every cluster is in.
  def inferred_ports($s; $c):
    if $s.access == "security_group"
    then cluster_sg($c) as $sg | select($sg != null) | sg_ports($store_sgs; $s.sg_ids; $sg)
    elif $s.access == "subnets" then $s.port
    else empty end
    | select(. != "");

  # From in_use_by when the config sets it, else from what the network
  # allows: cluster -> store, and for clients each of its services -> store
  def store_edges:
    ($stores[] as $s
     | $s.uses[]
     | (if .exact then service_id(.service) else service_family_ids(.service) end | select(. != null)) as $from
     | edge($from; $s.id; .label; "client")),
    ($stores[] | select((.uses | length) == 0) as $s
     | $clusters[] as $c
     | inferred_ports($s; $c) as $ports
     | edge($c.id; $s.id; $ports; "engineer"),
       ($services[] | select(.cluster_id == $c.id) | edge(.id; $s.id; $ports; "client")));

# --- build chain -----------------------------------------------------------

  # "<infra>-<service>-<env>-build-and-deploy", for services built from a
  # GitHub repo
  ([$declared[] | select(.pipeline) as $d
    | (response("codepipeline"; $d.name).pipeline // empty)
    | {service: $d.name, id: "pipeline_\($d.name | slug)", name: .name,
       arn: (response("codepipeline"; $d.name).metadata.pipelineArn),
       source: (pipeline_source // null)}]
   | sort_by(.id) | uniquify) as $pipelines

| def pipeline_nodes:
    ($pipelines[]
     | node("pipeline"; ""; "\(.service) pipeline"; "CodePipeline"; "client"; null;
         {name, arn} + (.source // {})) + {id}),
    repository_nodes($pipelines);

  def pipeline_edges:
    ($pipelines[] as $p | service_id($p.service) | select(. != null) | edge($p.id; .; "deploys"; "client")),
    repository_edges($pipelines);

  # Each pipeline's CodeBuild project "<infra>-<service>-<env>-codebuild"
  # pushes to the service's ECR repository "<infra>-<service>-<env>"
  def build_nodes_and_edges:
    $pipelines[] as $p
    | ($p.service | slug) as $logical
    | (response("codebuild"; $p.service).projects[0]? // empty
       | node("codebuild"; $logical; .name; "CodeBuild project"; "engineer"; null; {arn})),
      (response("ecr"; $p.service).repositories[0]? // empty
       | node("ecr"; $logical; .repositoryName; "ECR repository"; "engineer"; null;
           {arn: .repositoryArn, uri: .repositoryUri})),
      edge($p.id; "codebuild_\($logical)"; "builds"; "engineer"),
      edge("codebuild_\($logical)"; "ecr_\($logical)"; "pushes"; "engineer"),
      (service_id($p.service) | select(. != null) | edge("ecr_\($logical)"; .; "image"; "engineer"));

# --- network ---------------------------------------------------------------

  ($cfg | v1_ecs_workspace($infrastructure; $environment)) as $workspace
| ([$raw.vpc.Vpcs[]? | select((.Tags | tag_map | .Name) == "\($workspace)-ecs-vpc")] | first) as $vpc

  # Subnets are "<workspace>-(ecs|extra)-(private|public)-<n>-<az>"
| ([$raw.subnets.Subnets[]? | select($vpc != null and .VpcId == $vpc.VpcId)
    | (.Tags | tag_map | .Name // "") as $name
    | ($name | ltrimstr("\($workspace)-")) as $rest
    | select($rest != $name)
    | ($rest | capture("^(ecs|extra)-(?<tier>private|public)-")?.tier) as $tier
    | select($tier != null)
    | {id: .SubnetId, az: .AvailabilityZone, tier: $tier}]) as $subnets

| def network_nodes:
    ($vpc // empty
     | node("vpc"; "main"; "VPC"; .CidrBlock; "engineer"; null; {vpc_id: .VpcId, cidr: .CidrBlock})),
    ($subnets | group_by(.tier)[]
     | (.[0].tier) as $tier
     | node("subnet_tier"; $tier; "\($tier[0:1] | ascii_upcase)\($tier[1:]) subnets";
         "\(map(.az) | unique | length) AZs"; "engineer"; "vpc_main"; {subnet_ids: map(.id)})),
    ([$raw.nat.NatGateways[]? | select($vpc != null and .VpcId == $vpc.VpcId)] | sort_by(.NatGatewayId)
     | (if length == 1 then ["main"] else [range(1; length + 1) | tostring] end) as $logicals
     | to_entries[] | .value as $n
     | ([$subnets[] | select(.id == $n.SubnetId) | .tier] | first // "public") as $tier
     | node("nat"; $logicals[.key]; "NAT gateway"; "Outbound internet"; "engineer";
         "subnet_tier_\($tier)"; {nat_gateway_id: $n.NatGatewayId, public_ips: [$n.NatGatewayAddresses[]?.PublicIp]}));

# --- DNS and Cognito -------------------------------------------------------

  ([$raw.route53.HostedZones[]?] | sort_by(.Id)) as $zones

| def dns_nodes:
    $zones | to_entries[]
    | node("dns"; "zone_\(.key + 1)"; "DNS"; "Route 53 hosted zone"; "client"; null;
        {zone_id: (.value.Id | split("/")[-1]), name: .value.Name});

  # The zone resolves the distributions, else the public load balancers
  def dns_edges:
    ($zones | to_entries[] | "dns_zone_\(.key + 1)") as $dns
    | (if ($distributions | length) > 0 then $distributions[].id else $public_lbs[].id end)
    | edge($dns; .; ""; "client");

  # "<workspace>-ecs-auth"; nothing in the v1 Terraform wires it to a
  # service, so it is drawn on its own
  def cognito_nodes:
    $raw.cognito.UserPools[]? | select(.Name == "\($workspace)-ecs-auth")
    | node("cognito"; "main"; "User sign-in"; "Cognito user pool"; "client"; null; {user_pool_id: .Id, name: .Name});

# --- assemble --------------------------------------------------------------

  ([users_nodes, dns_nodes, waf_nodes, cloudfront_nodes, lb_nodes, network_nodes, cluster_nodes, service_nodes,
    store_nodes, pipeline_nodes, cognito_nodes, (build_nodes_and_edges | select(has("id")))]
  # Collisions across collections (rare): keep every node, suffixing later ones
  | unique | sort_by(.id, tojson) | uniquify) as $nodes

| [$nodes[].id] as $ids

| {
    infrastructure: $infrastructure,
    environment: $environment,
    nodes: ($nodes | map(.group = (if .group != null and (.group | IN($ids[])) then .group else null end))),
    edges: ([users_edges, dns_edges, edge_layer_edges, lb_service_edges, store_edges, pipeline_edges,
             (build_nodes_and_edges | select(has("from")))]
            | map(select((.from | IN($ids[])) and (.to | IN($ids[]))))
            | unique_by([.from, .to, .label])
            | sort_by(.from, .to, .label))
  }
