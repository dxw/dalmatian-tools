#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
  FIXTURES="$DALMATIAN_ROOT/test/fixtures/diagram"
}

@test "one node statement per non-group node" {
  run diagram_to_dot < "$FIXTURES/graph-full.json"
  assert_success
  expected="$(jq '[.nodes[] | select(.kind | IN("vpc", "subnet_tier", "ecs_cluster") | not)] | length' "$FIXTURES/graph-full.json")"
  [ "$(grep -c ' \[label=.*shape=' <<< "$output")" -eq "$expected" ]
  [ "$(grep -c "^ *\"ecs_service_web\" \\[" <<< "$output")" -eq 1 ]
}

@test "nests grouped nodes in cluster subgraphs" {
  run diagram_to_dot < "$FIXTURES/graph-full.json"
  assert_success
  [[ "$output" == *"subgraph cluster_vpc_main"* ]]
  # vpc_main > subnet_tier_private > ecs_cluster_main > ecs_service_web
  awk '
    /subgraph cluster_vpc_main/ { a = 1 }
    a && /subgraph cluster_subnet_tier_private/ { b = 1 }
    b && /subgraph cluster_ecs_cluster_main/ { c = 1 }
    c && /^ *"ecs_service_web" \[/ { found = 1 }
    END { exit !found }
  ' <<< "$output"
}

@test "escaped labels parse" {
  diagram_to_dot < "$FIXTURES/graph-escaping.json" | dot -Tsvg > /dev/null
}

@test "escaping uses backslash sequences" {
  run diagram_to_dot < "$FIXTURES/graph-escaping.json"
  assert_success
  [[ "$output" == *'web \"quoted\" \\ back <tag> & amp\nline one\nline two'* ]]
}

@test "minimal graph renders" {
  diagram_to_dot < "$FIXTURES/graph-minimal.json" | dot -Tsvg > /dev/null
}

@test "full graph renders" {
  diagram_to_dot < "$FIXTURES/graph-full.json" | dot -Tsvg > /dev/null
}

@test "unknown kind falls back to box" {
  run bash -c 'source "$DALMATIAN_ROOT/lib/bash-functions/diagram_to_dot.sh"; jq ".nodes[0].kind = \"mystery\"" "$1" | diagram_to_dot' _ "$FIXTURES/graph-minimal.json"
  assert_success
  [[ "$output" == *'shape="box"'* ]]
}

@test "engineer output carries tooltips" {
  run diagram_to_dot < "$FIXTURES/graph-full.json"
  assert_success
  [[ "$output" == *"tooltip="* ]]
}

@test "group nodes carry their attrs as a tooltip too" {
  run diagram_to_dot < "$FIXTURES/graph-full.json"
  assert_success
  # The VPC id is on the cluster subgraph, not on any node
  sed -n '/subgraph "*cluster_vpc_main"* {/,/^  }/p' <<< "$output" | grep -q 'tooltip=.*vpc-0abc123def4567890'
  run bash -c 'source "$DALMATIAN_ROOT/lib/bash-functions/diagram_to_dot.sh"; diagram_to_dot < "$1" | dot -Tsvg' _ "$FIXTURES/graph-full.json"
  assert_success
  # Graphviz writes the cluster's tooltip as its link title, escaping "-"
  [[ "$output" == *'<g id="a_clust'*'xlink:title="{&quot;vpc_id&quot;:&quot;vpc&#45;0abc123def4567890'* ]]
}

@test "client output has no tooltip" {
  run bash -c 'source "$DALMATIAN_ROOT/lib/bash-functions/diagram_filter_audience.sh"; source "$DALMATIAN_ROOT/lib/bash-functions/diagram_to_dot.sh"; diagram_filter_audience client < "$1" | diagram_to_dot' _ "$FIXTURES/graph-full.json"
  assert_success
  [[ "$output" != *"tooltip="* ]]
  run grep -Eq -f "$DALMATIAN_ROOT/data/diagram/client-forbidden.regex" <<< "$output"
  assert_failure 1
}

@test "node edges are emitted with escaped labels" {
  run diagram_to_dot < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" == *'"alb_main" -> "ecs_service_web" [id="edge_0", label="say \"hi\""];'* ]]
}

@test "group edges use cluster anchors with ltail and lhead" {
  run diagram_to_dot < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" == *'compound=true;'* ]]
  [[ "$output" == *'"ecs_cluster_main__anchor" [shape=point, style=invis, width=0, height=0, label=""];'* ]]
  [[ "$output" == *'"ecs_cluster_main__anchor" -> "rds_main" [id="edge_1", ltail="cluster_ecs_cluster_main"];'* ]]
  [[ "$output" == *'"alb_main" -> "ecs_cluster_main__anchor" [id="edge_2", lhead="cluster_ecs_cluster_main"];'* ]]
}

@test "edges to missing ids are dropped" {
  run diagram_to_dot < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" != *missing_node* ]]
  # ids count the kept edges only, so the draw.io writer can match them
  [ "$(grep -c 'id="edge_' <<< "$output")" -eq 3 ]
  [[ "$output" != *'"edge_3"'* ]]
}

@test "the diagram flows top to bottom" {
  run diagram_to_dot < "$FIXTURES/graph-minimal.json"
  assert_success
  [[ "$output" == *'rankdir=TB;'* ]]
}

@test "edge graph renders" {
  diagram_to_dot < "$FIXTURES/graph-edges.json" | dot -Tsvg > /dev/null
}

@test "null kind falls back to box" {
  run diagram_to_dot < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" == *'"mystery_thing" [label="No kind", shape="box"'* ]]
}

@test "unconnected top-level nodes stack by kind in columns of six" {
  jq -n '{nodes: ([range(0; 7) | {id: "fn_\(.)", kind: "lambda", label: "fn", audience: "engineer"}]
      + [{id: "bucket_0", kind: "s3", label: "b", audience: "engineer"},
         {id: "alb_main", kind: "alb", label: "lb", audience: "client"},
         {id: "svc", kind: "ecs_service", label: "s", audience: "client"}]),
    edges: [{from: "alb_main", to: "svc", audience: "client"}]}' > "$SANDBOX/orphans.json"
  run diagram_to_dot < "$SANDBOX/orphans.json"
  assert_success
  [ "$(grep -c 'style=invis];' <<< "$output")" -eq 5 ]
  [[ "$output" == *'"fn_0" -> "fn_1" [style=invis];'* ]]
  [[ "$output" == *'"fn_4" -> "fn_5" [style=invis];'* ]]
  [[ "$output" != *'"fn_5" -> "fn_6"'* ]]
  [[ "$output" != *'"bucket_0" ->'* ]]
  [[ "$output" != *'"alb_main" -> "svc" [style=invis]'* ]]
}

@test "-d sizes icon kinds as an icon with the label beneath, escaped" {
  jq -n '{nodes: [{id: "fn", kind: "lambda", label: "a<b>&c", detail: "Lambda function", audience: "engineer"},
                  {id: "ext", kind: "external", label: "Partner", audience: "client"}], edges: []}' \
    > "$SANDBOX/icons.json"
  run diagram_to_dot -d 56 < "$SANDBOX/icons.json"
  assert_success
  [[ "$output" == *'"fn" [label=<<TABLE'*'WIDTH="56" HEIGHT="56"'*'a&lt;b&gt;&amp;c<BR/>Lambda function</TD>'*'shape=plain];'* ]]
  [[ "$output" == *'"ext" [label="Partner", shape='* ]]
  [[ "$output" == *'fontname="Helvetica", fontsize=12'* ]]
  dot -Tjson <<< "$output" > /dev/null
}

@test "without -d icon kinds keep their label inside the box" {
  run diagram_to_dot < "$FIXTURES/graph-full.json"
  assert_success
  [[ "$output" != *'<TABLE'* ]]
  [[ "$output" != *'Helvetica'* ]]
}
