#!/usr/bin/env bash
set -e
set -o pipefail

# Write a diagram graph (JSON on stdin) as Graphviz DOT on stdout
#
# Group-kind nodes become nested cluster subgraphs following each node's
# group chain; every other node becomes a node statement styled from
# data/diagram/styles.json (unknown or missing kinds fall back to a plain
# box). Each cluster holds an invisible anchor node, and an edge to or from a
# group node is drawn to or from that anchor with lhead/ltail, so it appears
# to touch the cluster boundary. Edges naming ids that do not exist are
# dropped, as DOT would otherwise invent an unstyled node for them. Each kept
# edge carries id "edge_<n>", its position among the kept edges, which is how
# the draw.io writer finds the route Graphviz chose for it. The diagram flows
# top to bottom. Top-level nodes with no edges (platform Lambdas and buckets,
# say) would otherwise all share the first rank and stretch the diagram
# sideways, so each kind of them is stacked in columns of up to six with
# invisible edges, which carry no id and never reach draw.io.
#
# With -d the DOT is laid out for draw.io rather than drawn: draw.io puts an
# AWS icon's label beneath the icon, so each icon kind is sized as a square
# of the given size with its text below, in draw.io's Helvetica 12, and the
# draw.io writer places the icon at the top of that box.
#
# @usage  diagram_to_dot [-d <icon size>]
function diagram_to_dot {
  local drawio=false icon=0 opt
  local OPTIND=1

  while getopts "d:" opt
  do
    case $opt in
      d) drawio=true; icon=$OPTARG ;;
      *) return 1 ;;
    esac
  done

  jq -r --slurpfile styles "$APP_ROOT/data/diagram/styles.json" \
    --argjson drawio "$drawio" --argjson icon "$icon" '
    def esc: gsub("\\\\"; "\\\\") | gsub("\""; "\\\"") | gsub("\n"; "\\n");
    def q: "\"" + esc + "\"";
    def text: .label + (if (.detail // "") != "" then "\n" + .detail else "" end);
    def style: ($styles[0][.kind // ""].dot // {shape: "box", fillcolor: "#FFFFFF"});
    def groupkind: IN("vpc", "subnet_tier", "ecs_cluster");
    def iconkind:
      ($styles[0][.kind // ""].drawio // "") | contains("verticalLabelPosition=bottom");
    def iconlabel:
      "<<TABLE BORDER=\"0\" CELLSPACING=\"0\" CELLPADDING=\"2\">"
      + "<TR><TD FIXEDSIZE=\"TRUE\" WIDTH=\"\($icon)\" HEIGHT=\"\($icon)\"></TD></TR>"
      + "<TR><TD>" + ([.label, (.detail // "" | select(. != ""))] | map(@html) | join("<BR/>"))
      + "</TD></TR></TABLE>>";

    .nodes as $nodes
    | ($nodes | map(select((.kind // "") | groupkind) | .id)) as $groups
    | ($nodes | map(.id)) as $ids
    | ([.edges[] | select((.from | IN($ids[])) and (.to | IN($ids[]))) | .from, .to]
       | unique) as $linked

    | def render($parent; $pad):
        $nodes[]
        | select((.group // null) == $parent
            or ($parent == null and (.group | . != null and (IN($ids[]) | not))))
        | if ((.kind // "") | groupkind) then
            $pad + "subgraph " + ("cluster_" + .id) + " {",
            $pad + "  label=" + (text | q) + ";",
            $pad + "  style=filled; fillcolor=" + (style.fillcolor | q) + ";",
            (if ((.attrs // {}) | length) > 0
              then $pad + "  tooltip=" + (.attrs | tojson | q) + ";" else empty end),
            $pad + "  " + ((.id + "__anchor") | q)
              + " [shape=point, style=invis, width=0, height=0, label=\"\"];",
            render(.id; $pad + "  "),
            $pad + "}"
          elif $drawio and iconkind then
            $pad + (.id | q) + " [label=" + iconlabel + ", shape=plain];"
          else
            $pad + (.id | q) + " [label=" + (text | q)
              + ", shape=" + (style.shape | q)
              + ", style=filled, fillcolor=" + (style.fillcolor | q)
              + (if ((.attrs // {}) | length) > 0
                  then ", tooltip=" + (.attrs | tojson | q) else "" end)
              + "];"
          end;

    "digraph G {",
    "  rankdir=TB;",
    "  compound=true;",
    # draw.io connectors cross icon labels; extra room keeps them apart
    (if $drawio then "  ranksep=0.9; nodesep=0.5;", "  node [fontname=\"Helvetica\", fontsize=12];" else empty end),
    render(null; "  "),
    ([.edges[] | select((.from | IN($ids[])) and (.to | IN($ids[])))]
      | to_entries[]
      | .key as $n
      | .value
      | (.from | IN($groups[])) as $fg
      | (.to | IN($groups[])) as $tg
      | "  " + ((if $fg then .from + "__anchor" else .from end) | q)
        + " -> " + ((if $tg then .to + "__anchor" else .to end) | q)
        + (["id=" + ("edge_\($n)" | q),
            (if (.label // "") != "" then "label=" + (.label | q) else empty end),
            (if $fg then "ltail=" + (("cluster_" + .from) | q) else empty end),
            (if $tg then "lhead=" + (("cluster_" + .to) | q) else empty end)]
           | " [" + join(", ") + "]")
        + ";"),
    ([$nodes[]
       | select(((.kind // "") | groupkind | not)
           and ((.group // null) | . == null or (IN($ids[]) | not))
           and (.id | IN($linked[]) | not))]
      | group_by(.kind // "")[]
      | [range(0; length; 6) as $i | .[$i:$i + 6] | map(.id)][]
      | . as $column
      | range(0; length - 1)
      | "  " + ($column[.] | q) + " -> " + ($column[. + 1] | q) + " [style=invis];"),
    "}"
  '
}
