#!/usr/bin/env bats

load ../test_helper

setup() {
  setup_sandbox
  load_all_functions
  FIXTURES="$DALMATIAN_ROOT/test/fixtures/diagram"
}

@test "is well-formed XML" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  xmllint --noout - <<< "$output"
}

@test "names the diagram after the infrastructure and environment" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  [ "$(xmllint --xpath 'string(/mxfile/diagram/@name)' - <<< "$output")" = "example-infra-staging" ]
}

@test "one vertex per node and one edge per edge" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  nodes="$(jq '.nodes | length' "$FIXTURES/graph-full.json")"
  edges="$(jq '.edges | length' "$FIXTURES/graph-full.json")"
  [ "$(xmllint --xpath 'count(//mxCell[@vertex="1"])' - <<< "$output")" -eq "$nodes" ]
  [ "$(xmllint --xpath 'count(//mxCell[@edge="1"])' - <<< "$output")" -eq "$edges" ]
}

@test "never emits anchor nodes" {
  run diagram_to_drawio < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" != *__anchor* ]]
}

@test "grouped nodes reference their container" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  [ "$(xmllint --xpath 'string(//*[@id="ecs_service_web"]/mxCell/@parent)' - <<< "$output")" = "ecs_cluster_main" ]
  [ "$(xmllint --xpath 'string(//*[@id="ecs_cluster_main"]/mxCell/@parent)' - <<< "$output")" = "subnet_tier_private" ]
  [ "$(xmllint --xpath 'string(//*[@id="vpc_main"]/mxCell/@parent)' - <<< "$output")" = "1" ]
}

@test "plain vertices without attrs are bare cells" {
  run diagram_to_drawio < "$FIXTURES/graph-edges.json"
  assert_success
  [ "$(xmllint --xpath 'string(//mxCell[@id="mystery_thing"]/@style)' - <<< "$output")" = "rounded=1;whiteSpace=wrap;html=1;" ]
  [ "$(xmllint --xpath 'string(//mxCell[@id="ecs_service_web"]/@parent)' - <<< "$output")" = "ecs_cluster_main" ]
}

@test "edges to groups connect to the container cell and dangling edges are dropped" {
  run diagram_to_drawio < "$FIXTURES/graph-edges.json"
  assert_success
  [ "$(xmllint --xpath 'count(//mxCell[@edge="1"])' - <<< "$output")" -eq 3 ]
  [ "$(xmllint --xpath 'count(//mxCell[@edge="1"][@source="ecs_cluster_main" and @target="rds_main"])' - <<< "$output")" -eq 1 ]
  [ "$(xmllint --xpath 'count(//mxCell[@edge="1"][@source="alb_main" and @target="ecs_cluster_main"])' - <<< "$output")" -eq 1 ]
  [ "$(xmllint --xpath 'count(//mxCell[@edge="1"][@target="missing_node"])' - <<< "$output")" -eq 0 ]
}

@test "escaped labels survive" {
  run diagram_to_drawio < "$FIXTURES/graph-escaping.json"
  assert_success
  xmllint --noout - <<< "$output"
  [[ "$output" == *"&amp;"* ]]
  [[ "$output" != *"<b>"* ]]
}

@test "engineer attrs become object properties" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  xmllint --noout - <<< "$output"
  [ "$(xmllint --xpath 'string(//object[@id="dns_example_com"]/@zone_id)' - <<< "$output")" = "Z0123456789EXAMPLE" ]
  [ "$(xmllint --xpath 'string(//object[@id="dns_example_com"]/mxCell/@parent)' - <<< "$output")" = "1" ]
}

@test "child geometry lies inside its container" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  for id in ecs_service_web ecs_capacity_main ecs_cluster_main subnet_tier_private subnet_tier_public; do
    parent="$(xmllint --xpath "string(//*[@id=\"$id\"]/@parent | //*[@id=\"$id\"]/mxCell/@parent)" - <<< "$output")"
    [ "$parent" != 1 ]
    x="$(xmllint --xpath "string(//*[@id=\"$id\"]/mxGeometry/@x | //*[@id=\"$id\"]/mxCell/mxGeometry/@x)" - <<< "$output")"
    y="$(xmllint --xpath "string(//*[@id=\"$id\"]/mxGeometry/@y | //*[@id=\"$id\"]/mxCell/mxGeometry/@y)" - <<< "$output")"
    w="$(xmllint --xpath "string(//*[@id=\"$id\"]/mxGeometry/@width | //*[@id=\"$id\"]/mxCell/mxGeometry/@width)" - <<< "$output")"
    h="$(xmllint --xpath "string(//*[@id=\"$id\"]/mxGeometry/@height | //*[@id=\"$id\"]/mxCell/mxGeometry/@height)" - <<< "$output")"
    pw="$(xmllint --xpath "string(//*[@id=\"$parent\"]/mxGeometry/@width | //*[@id=\"$parent\"]/mxCell/mxGeometry/@width)" - <<< "$output")"
    ph="$(xmllint --xpath "string(//*[@id=\"$parent\"]/mxGeometry/@height | //*[@id=\"$parent\"]/mxCell/mxGeometry/@height)" - <<< "$output")"
    awk -v x="$x" -v y="$y" -v w="$w" -v h="$h" -v pw="$pw" -v ph="$ph" \
      'BEGIN { exit !(x >= 0 && y >= 0 && x + w <= pw + 0.01 && y + h <= ph + 0.01) }'
  done
}

# draw.io re-routes edges that have no waypoints, stacking parallel ones on
# the same paths; every edge must carry the route Graphviz chose
@test "every edge follows its Graphviz route" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  local edges routed distinct
  edges="$(grep -o 'edge="1"' <<< "$output" | wc -l)"
  routed="$(grep -o '<Array as="points"><mxPoint ' <<< "$output" | wc -l)"
  distinct="$(grep -o '<Array as="points">.*</Array>' <<< "${output//<\/Array>/</Array>$'\n'}" | sort -u | wc -l)"
  [ "$edges" -gt 0 ]
  [ "$routed" -eq "$edges" ] || fail "$routed of $edges edges have waypoints"
  [ "$distinct" -eq "$edges" ] || fail "only $distinct distinct routes for $edges edges"
  [[ "$output" == *'style="edgeStyle=none;curved=1;html=1;labelBackgroundColor=#ffffff;"'* ]]
}

@test "waypoints lie inside the diagram" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  local width height
  read -r width height < <(diagram_to_dot -d 56 < "$FIXTURES/graph-full.json" | dot -Tjson \
    | jq -r '.bb | split(",") | map(tonumber) | "\(.[2] - .[0]) \(.[3] - .[1])"')
  grep -o '<mxPoint x="[^"]*" y="[^"]*" />' <<< "$output" \
    | sed -E 's/.*x="([^"]*)" y="([^"]*)"/\1 \2/' \
    | awk -v w="$width" -v h="$height" '$1 < 0 || $1 > w || $2 < 0 || $2 > h { bad = 1 } END { exit bad }'
}

@test "AWS icons are drawn at a fixed size, not stretched to their label" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  local icons sized
  icons="$(grep -o 'style="shape=mxgraph.aws4.resourceIcon[^"]*"[^>]*><mxGeometry [^>]*>' <<< "$output" | wc -l)"
  sized="$(grep -o 'style="shape=mxgraph.aws4.resourceIcon[^"]*"[^>]*><mxGeometry [^>]*width="56" height="56"[^>]*>' <<< "$output" | wc -l)"
  [ "$icons" -gt 0 ]
  [ "$sized" -eq "$icons" ] || fail "$sized of $icons icons are 56x56"
}

@test "edges come before vertices so boxes sit on top of lines" {
  run diagram_to_drawio < "$FIXTURES/graph-full.json"
  assert_success
  local last_edge first_vertex
  last_edge="$(grep -o '<mxCell [^>]*>' <<< "$output" | grep -n 'edge="1"' | tail -1 | cut -d: -f1)"
  first_vertex="$(grep -o '<mxCell [^>]*>' <<< "$output" | grep -n 'vertex="1"' | head -1 | cut -d: -f1)"
  [ "$last_edge" -lt "$first_vertex" ]
}

@test "labelled edges are placed where Graphviz put the label" {
  run diagram_to_drawio < "$FIXTURES/graph-edges.json"
  assert_success
  [[ "$output" == *'as="offset" />'* ]]
}
