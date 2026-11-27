#!/usr/bin/env bash
set -e
set -o pipefail

# Write a diagram graph (JSON on stdin) as a draw.io (mxfile) document on stdout
#
# Layout comes from `diagram_to_dot | dot -Tjson`. Graphviz reports points with
# the origin at the bottom left and a node's pos as its centre, so y is flipped
# against the graph height. Cells nested in a container use coordinates
# relative to it, which is what draw.io expects of a child with a parent.
# Anchor nodes exist only to steer Graphviz edges to cluster borders and never
# become cells: an edge to a group connects to the container cell itself.
# Labels are escaped twice (as HTML content, then as an XML attribute) because
# the styles set html=1 and a label must not be able to inject markup.
# Edges follow the route Graphviz chose (matched by the DOT writer's edge_<n>
# ids): its Bezier curve is sampled into waypoints, so parallel edges stay
# apart instead of being re-routed by draw.io onto the same paths. An edge
# label is moved from draw.io's default, the middle of the path, to where
# Graphviz placed it clear of other labels. Edges come
# before the vertices so boxes and their labels sit on top of the lines, and
# labels get a white background to stay readable where a line passes.
#
# AWS icons carry their label beneath them. The layout reserves that space
# (diagram_to_dot -d), and each icon is drawn at the top of its laid-out box
# at a fixed size rather than stretched to the width of its text.
function diagram_to_drawio {
  local graph layout icon=56

  if ! command -v dot > /dev/null 2>&1
  then
    err "graphviz 'dot' is required to lay out the diagram"
    return 1
  fi

  graph="$(cat)"
  layout="$(diagram_to_dot -d "$icon" <<< "$graph" | dot -Tjson)"

  jq -r --slurpfile styles "$APP_ROOT/data/diagram/styles.json" \
    --argjson layout "$layout" --argjson icon "$icon" '
    def groupkind: IN("vpc", "subnet_tier", "ecs_cluster");
    def iconkind:
      ($styles[0][.kind // ""].drawio // "") | contains("verticalLabelPosition=bottom");
    def num: (. * 100 | round / 100) | tostring;
    def text: (.label // "" | @html)
      + (if (.detail // "") != "" then "<br>" + (.detail | @html) else "" end);
    def style: ($styles[0][.kind // ""].drawio
      // "rounded=1;whiteSpace=wrap;html=1;")
      + (if iconkind then "labelBackgroundColor=#ffffff;" else "" end);
    def attrname:
      gsub("[^A-Za-z0-9_]"; "_")
      | if test("^[0-9]") or IN("id", "label", "placeholders", "link", "tooltip")
        then "attr_" + . else . end;
    def cubic($a; $b; $c; $d; $t):
      (1 - $t) as $u
      | $u * $u * $u * $a + 3 * $u * $u * $t * $b + 3 * $u * $t * $t * $c
        + $t * $t * $t * $d;
    # Interior points of a Graphviz Bezier spline (3n+1 control points),
    # sampled at thirds of each segment; draw.io adds the two ends itself
    def waypoints($p):
      [range(0; (($p | length) - 1) / 3) as $k
        | (1 / 3, 2 / 3, 1) as $t
        | [cubic($p[3 * $k][0]; $p[3 * $k + 1][0]; $p[3 * $k + 2][0]; $p[3 * $k + 3][0]; $t),
           cubic($p[3 * $k][1]; $p[3 * $k + 1][1]; $p[3 * $k + 2][1]; $p[3 * $k + 3][1]; $t)]]
      | .[:-1];
    def dist($a; $b):
      (($a[0] - $b[0]) * ($a[0] - $b[0]) + ($a[1] - $b[1]) * ($a[1] - $b[1])) | sqrt;
    # The point halfway along a polyline, where draw.io puts an edge label
    def midpoint($pts):
      [range(1; $pts | length) as $i | dist($pts[$i - 1]; $pts[$i])] as $len
      | reduce range(0; $len | length) as $i
          ({left: (($len | add // 0) / 2), at: null};
           if .at != null then .
           elif $len[$i] >= .left then
             (if $len[$i] > 0 then .left / $len[$i] else 0 end) as $f
             | .at = [$pts[$i][0] + ($pts[$i + 1][0] - $pts[$i][0]) * $f,
                      $pts[$i][1] + ($pts[$i + 1][1] - $pts[$i][1]) * $f]
           else .left -= $len[$i] end)
      | .at // $pts[0];
    def attrs:
      (.attrs // {} | to_entries
        | map(" " + (.key | attrname) + "=\""
          + (.value | if type == "string" then . else tojson end | @html) + "\"")
        | join(""));

    ($layout.bb | split(",") | map(tonumber)) as $gbb
    | ($layout.objects | map({key: .name, value: .}) | from_entries) as $objs
    | ([$layout.edges[]? | select(.id != null)
        | {key: .id,
           value: {points: ([._draw_[]? | select(.op == "b") | .points][0] // []),
                   lp: (.lp // null | if . then split(",") | map(tonumber) else null end)}}]
       | from_entries) as $routes
    | .nodes as $nodes
    | ($nodes | map(.id)) as $ids
    | ($nodes | map(select((.kind // "") | groupkind) | .id)) as $groups

    | def geom($x; $y; $w; $h):
        "<mxGeometry x=\"" + ($x | num) + "\" y=\"" + ($y | num)
        + "\" width=\"" + ($w | num) + "\" height=\"" + ($h | num)
        + "\" as=\"geometry\" />";
      def cell($n; $parent; $g; $container):
        "<mxCell id=\"" + ($n.id | @html) + "\" value=\"" + ($n | text | @html)
        + "\" style=\"" + ($n | style | @html) + "\" vertex=\"1\" parent=\""
        + ($parent | @html) + "\">" + $g + "</mxCell>";
      def wrap($n; $cellxml):
        if ($n.attrs // {} | length) > 0 then
          "<object id=\"" + ($n.id | @html) + "\" label=\""
          + ($n | text | @html) + "\"" + ($n | attrs) + ">"
          + ($cellxml | sub(" id=\"[^\"]*\" value=\"[^\"]*\""; "")) + "</object>"
        else $cellxml end;

      def render($parent; $px; $py):
        $nodes[]
        | select((.group // null) == $parent
            or ($parent == null and (.group | . != null and (IN($ids[]) | not))))
        | . as $n
        | (if ($n.kind // "") | groupkind then
            ($objs["cluster_" + $n.id].bb | split(",") | map(tonumber)) as $b
            | {x: $b[0], y: ($gbb[3] - $b[3]), w: ($b[2] - $b[0]), h: ($b[3] - $b[1])}
          else
            $objs[$n.id] as $o
            | ($o.pos | split(",") | map(tonumber)) as $p
            | ($o.width | tonumber * 72) as $w
            | ($o.height | tonumber * 72) as $h
            | if $n | iconkind then
                # the icon cell of the DOT HTML label, inside its 2pt padding
                {x: ($p[0] - $icon / 2), y: ($gbb[3] - $p[1] - $h / 2 + 2), w: $icon, h: $icon}
              else
                {x: ($p[0] - $w / 2), y: ($gbb[3] - $p[1] - $h / 2), w: $w, h: $h}
              end
          end) as $a
        | (geom($a.x - $px; $a.y - $py; $a.w; $a.h)) as $g
        | wrap($n; cell($n; ($parent // "1"); $g; false)),
          (if ($n.kind // "") | groupkind then render($n.id; $a.x; $a.y) else empty end);

    "<mxfile><diagram name=\""
      + ((.infrastructure // "") + "-" + (.environment // "") | @html)
      + "\" id=\"diagram\"><mxGraphModel><root>",
    "<mxCell id=\"0\" />",
    "<mxCell id=\"1\" parent=\"0\" />",
    ([.edges[] | select((.from | IN($ids[])) and (.to | IN($ids[])))]
      | to_entries[]
      | ("edge_" + (.key | num)) as $eid
      | ($routes[$eid] // {points: [], lp: null}) as $route
      | (if $route.lp != null and ($route.points | length) > 1 then
          ([$route.points[0]] + waypoints($route.points) + [$route.points[-1]]
            | midpoint(.)) as $mid
          | "<mxPoint x=\"" + (($route.lp[0] - $mid[0]) | num) + "\" y=\""
            + (($mid[1] - $route.lp[1]) | num) + "\" as=\"offset\" />"
        else "" end) as $offset
      | (waypoints($route.points)
          | map("<mxPoint x=\"" + ((.[0] - $gbb[0]) | num) + "\" y=\""
              + (($gbb[3] - .[1]) | num) + "\" />")
          | join("")) as $points
      | "<mxCell id=\"" + $eid + "\" value=\""
        + (.value.label // "" | @html | @html)
        + "\" style=\"edgeStyle=none;curved=1;html=1;labelBackgroundColor=#ffffff;\" edge=\"1\" parent=\"1\" source=\""
        + (.value.from | @html) + "\" target=\"" + (.value.to | @html)
        + "\"><mxGeometry relative=\"1\" as=\"geometry\">"
        + (if $points != "" then "<Array as=\"points\">" + $points + "</Array>" else "" end)
        + $offset
        + "</mxGeometry></mxCell>"),
    render(null; $gbb[0]; 0),
    "</root></mxGraphModel></diagram></mxfile>"
  ' <<< "$graph"
}
