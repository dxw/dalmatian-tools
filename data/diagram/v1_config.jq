include "common";

# What a v1 infrastructure's dalmatian.yml entry (as JSON) declares for one
# environment, shared by diagram_v1_fetch (to know what to look up) and
# v1_graph.jq (to know what it found). Names follow the v1 Terraform.

def v1_env_config($env):
  (.environments // {}) | if type == "object" then .[$env] else null end;

# ECS clusters take the infrastructure's cluster.name when it sets one
# (Dalmatian::Cluster#name); everything else is named after the
# infrastructure key
def v1_cluster_base($infra; $env): "\(.cluster.name // $infra)-\($env)";

# The environment's ECS cluster is "<cluster name>-<env>"; each extra
# cluster is "<cluster name>-<env>-<name>". The logical key names the raw
# files each cluster's services are saved to, so it is made unique: an extra
# cluster called "main", or two whose names slug alike, would otherwise
# overwrite another's.
def v1_clusters($infra; $env):
  v1_cluster_base($infra; $env) as $base
  | [{key: "", id: "main", name: $base}]
    + [(v1_env_config($env) // {}).extra_ecs_clusters[]? | select(.name != null)
       | {key: .name, id: (.name | slug), name: "\($base)-\(.name)"}]
  | uniquify
  | map(.logical = .id | del(.id));

# Services behind one of the infrastructure's shared load balancers have no
# load balancer of their own
def v1_shared_lb_services: [.shared_loadbalancer[]?.in_use_by[]?];

# ECS services launched on the environment (launch_on defaults to every
# environment), each service's workers ("<service>-<worker>-worker", on the
# same cluster) among them. Daemon services are platform plumbing and are
# not drawn (see v1_daemon_services). A service gets its own load balancer
# when it has a container port and is not behind a shared one, and a
# CodePipeline when it is built from a GitHub repo.
def v1_services($infra; $env):
  v1_cluster_base($infra; $env) as $base
  | v1_shared_lb_services as $behind_shared
  | [.services[]? | select(.name != null and .daemon != true)
     | select(.launch_on == null or any(.launch_on[]?; . == $env))
     | (if (.launch_on_cluster // "") == "" then $base else "\($base)-\(.launch_on_cluster)" end) as $cluster
     | {name, parent: .name, worker: false, cluster: $cluster,
        cloudfront: (.cloudfront.create == true),
        own_lb: (((.container_port // 0) | tostring) != "0" and (.name | IN($behind_shared[]) | not)),
        pipeline: (.image_source == "build_from_github_repo")},
       (.name as $parent | .workers[]? | select(.name != null)
        | {name: "\($parent)-\(.name)-worker", parent: $parent, worker: true, cluster: $cluster,
           cloudfront: false, own_lb: false, pipeline: false})]
  | sort_by(.name);

# Daemon services launched on the environment: declared but never drawn, so
# the command warns about each one
def v1_daemon_services($env):
  [.services[]? | select(.name != null and .daemon == true)
   | select(.launch_on == null or any(.launch_on[]?; . == $env)) | .name]
  | sort;

# The ecs Terraform workspace, "<cluster name>-ecs-<env>", which names the
# VPC, its subnets and the Cognito user pool
def v1_ecs_workspace($infra; $env): "\(.cluster.name // $infra)-ecs-\($env)";

# The environment's public hosted zone, "<env>.<cluster name>.<root domain>"
def v1_hosted_zone($infra; $env; $root_domain): "\($env).\(.cluster.name // $infra).\($root_domain)";

def v1_cognito_enabled($env): ((v1_env_config($env) // {}).enable_cognito_auth | tostring) == "true";

def v1_efs_enabled($env): ((v1_env_config($env) // {}).enable_efs | tostring) == "true";

# Raw response file names are built from config names, which are free text
def v1_file_key: gsub("[^A-Za-z0-9._-]"; "_");
