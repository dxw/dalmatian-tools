# Helpers shared by the v1 and v2 graph builders. Include with
# `jq -L "$APP_ROOT/data/diagram"` and `include "common";`.

# Runs of 10+ digits are dropped: ids survive the client filter, and an
# account number must never reach the client view through one.
def slug:
  ascii_downcase | gsub("[0-9]{10,}"; "_") | gsub("[^a-z0-9]+"; "_")
  | sub("^_+"; "") | sub("_+$"; "") | if . == "" then "unnamed" else . end;

# Give each element of an array (already in a deterministic order) a
# distinct .id: a later element whose id is taken gets _2, _3, ... Edges
# are built from these collections, so they follow the suffixed ids.
def uniquify:
  reduce .[] as $x ({out: [], taken: {}};
    .taken as $taken
    | (if $taken[$x.id]
       then first(range(2; infinite) | "\($x.id)_\(.)" | select($taken[.] | not))
       else $x.id end) as $id
    | .taken[$id] = true
    | .out += [$x + {id: $id}])
  | .out;

# Strip a naming prefix; what is left is the logical name, and a resource
# that exists once per infrastructure is "main".
def logical($strip): (. // "") | ltrimstr($strip) | ltrimstr("-") | if . == "" then "main" else slug end;

def node($kind; $logical; $label; $detail; $audience; $group; $attrs):
  {id: "\($kind)_\($logical)", kind: $kind, label: $label, detail: $detail,
   audience: $audience, group: $group, attrs: $attrs};

def edge($from; $to; $label; $audience):
  {from: $from, to: $to, label: $label, audience: $audience};

def pretty_engine:
  {"postgres": "PostgreSQL", "mysql": "MySQL", "mariadb": "MariaDB",
   "aurora-postgresql": "Aurora PostgreSQL", "aurora-mysql": "Aurora MySQL",
   "aurora": "Aurora MySQL", "redis": "Redis", "valkey": "Valkey",
   "memcached": "Memcached"}[.] // .;

# The release series of an engine version, given the engine: PostgreSQL 10
# and later number it by the first component alone ("16.4" is 16); older
# PostgreSQL and the MySQL family, MariaDB included, by the first two
# ("9.6.24" is 9.6, "10.11.6" is 10.11).
def major_version($engine):
  split(".") as $p
  | if ($engine | test("postgres")) and ((try ($p[0] | tonumber) catch 0) >= 10)
    then $p[0] else $p[0:2] | join(".") end;

# The git repository and branch a CodePipeline (a get-pipeline .pipeline)
# builds from: a CodeStar connection source or a GitHub version 1 source.
# Only the repository and branch are read, never the connection ARN or the
# (masked) OAuth token. Empty when the pipeline has neither.
def pipeline_source:
  first(.stages[]?.actions[]?
    | select(.actionTypeId.category == "Source") | .configuration // {}
    | if .FullRepositoryId then {repository: .FullRepositoryId, branch: (.BranchName // "")}
      elif .Owner and .Repo then {repository: "\(.Owner)/\(.Repo)", branch: (.Branch // "")}
      else empty end) // empty;

# The repositories $pipelines ({id, source}) build from, one each, with ids
# assigned once so that nodes and edges agree when two names slug alike
def repositories($pipelines):
  [$pipelines[] | .source // empty | .repository] | unique
  | map({repository: ., id: "repository_\(slug)"}) | uniquify;

# Repository nodes, and the edges into each pipeline, labelled with the
# branch it tracks
def repository_nodes($pipelines):
  repositories($pipelines)[]
  | node("repository"; ""; .repository; "Git repository"; "client"; null; {repository}) + {id};

def repository_edges($pipelines):
  repositories($pipelines) as $repositories
  | $pipelines[] | select(.source != null) as $p
  | ($repositories[] | select(.repository == $p.source.repository) | .id) as $id
  | edge($id; $p.id; $p.source.branch; "client");

# An AWS Tags list ([{Key, Value}], either case) as an object
def tag_map: (. // []) | map({key: (.Key // .key), value: (.Value // .value)}) | from_entries;

# Ports the security groups $store_sg_ids (among $sgs, describe-security-groups
# SecurityGroups) open to the source security group $source_sg
def sg_ports($sgs; $store_sg_ids; $source_sg):
  [$sgs[] | select(.GroupId | IN($store_sg_ids[])) | .IpPermissions[]?
   | select(any(.UserIdGroupPairs[]?; .GroupId == $source_sg))
   | if .IpProtocol == "-1" then "all"
     elif .FromPort == .ToPort then "\(.FromPort)"
     else "\(.FromPort)-\(.ToPort)" end]
  | unique | join(", ");
