# `dalmatian diagram`

Commands for drawing an infrastructure environment as a diagram. The same command exists under both command versions: the v2 command discovers resources from AWS by tag, the v1 command uses `dalmatian.yml` as its index.

---

## `dalmatian diagram infrastructure`

**Safety:** Read-only for `-a client`; Sensitive for `-a engineer` (the default), because engineer output carries ARNs, account IDs and other identifiers in tooltips and draw.io properties. Share engineer output only with people who may see them.

Draws one environment of an infrastructure. Makes read-only AWS calls only. Locally it writes the output file and a scratch directory that is removed on exit. Under v1, unless `DALMATIAN_CONFIG_PATH` is set, the dispatcher also refreshes the config first, as it does for every v1 infrastructure command: it deletes `bin/tmp/dalmatian-config` and clones it again, which needs Git and network access to the config repository.

### Syntax

```bash
dalmatian diagram infrastructure -i <infrastructure> -e <environment> [-a <audience>] [-f <format>] [-o <file>] [-h]
```

### Required options

- `-i <infrastructure>` — Infrastructure name.
- `-e <environment>` — Environment name.

### Optional options

- `-a <audience>` — `client` or `engineer` (default `engineer`).
- `-f <format>` — `svg`, `png`, `pdf`, `dot`, `json` or `drawio` (default `svg`).
- `-o <file>` — Output file. When omitted, the diagram goes to stdout if stdout is a pipe or a file; on a terminal it is saved in the current directory as `<infrastructure>-<environment>-<audience>-YYYY-MM-DD.<format>`, replacing any file of that name. The audience is in the name so that client and engineer diagrams never overwrite each other.
- `-h` — Show help.

### Examples

```bash
dalmatian diagram infrastructure -i <infrastructure> -e <environment> -a client
dalmatian diagram infrastructure -i <infrastructure> -e <environment> -a engineer -f drawio -o engineer.drawio
dalmatian diagram infrastructure -i <infrastructure> -e <environment> -f png -o engineer.png
```

### What each audience shows

- **`client`** — The request path (users, CloudFront, WAF, load balancer), the services, data stores (RDS, Aurora, ElastiCache, OpenSearch, EFS), S3 buckets, the CloudFront aliases (including platform-domain ones), and each service's deployment pipeline with the git repository it builds from (`owner/repo`, one node per repository, with the tracked branch on the edge). The repository and branch are read from the pipeline's source action; its connection ARN and any GitHub token are never read into the diagram. The client view drops the identifier fields (ARNs, resource IDs, tooltips and draw.io properties); its labels are built from service names, engines, public domain names and repository names, and its node ids, which the engineer view builds from resource names, are replaced with opaque ones such as `s3_1`. Before anything is written, the client view is checked against the patterns in `data/diagram/client-forbidden.regex` (account IDs, ARNs, security group, instance, VPC and subnet IDs, IPv4 addresses, and AWS endpoint hostnames). If any label would contain one, the command fails, names the matching text, and writes no diagram; it also fails if that pattern file cannot be read.
- **`engineer`** — Everything in the client view plus the VPC and subnet tiers, cluster capacity and NAT, the internal ALB, which services reach which data stores and on which port, the rest of the build chain (CodeBuild and ECR), scheduled tasks, Lambdas, the bastion and the utilities cluster. Identifiers appear in SVG tooltips and as draw.io properties.

### Output notes

- Graphviz (`dot`) is checked up front and is required for every format, including `dot` and `json`. `drawio`, `svg`, `png` and `pdf` use it to lay out the diagram, and Graphviz renders `svg`, `png` and `pdf` itself, so no other tool is needed for an image. `png` has no tooltips; the identifiers in engineer labels (CodeBuild, ECR and Lambda names, for example) are still there, so an engineer `png` is as Sensitive as the rest. The command fails with an install hint if it is missing (`brew install graphviz`).
- Progress and warnings go to stderr, so a piped or redirected stdout carries only the diagram. The command prints the path it wrote to unless `-q` is set.
- With `-o`, the diagram is written to a temporary file beside the target and moved into place only once rendering succeeds, so a failed run leaves an existing file untouched.
- Diagrams flow top to bottom. Boxes with no connections (platform Lambdas and buckets, for example) are stacked in columns by kind rather than spread along one row. In `drawio` output, AWS icons are a fixed size with their label beneath, and the layout leaves room for that label. Each connector keeps the route Graphviz chose, and its label sits where Graphviz placed it, so connectors between the same boxes do not overlap. Moving a box in draw.io leaves its connectors' waypoints where they were.
- `json` is the graph model the other formats are rendered from (nodes and edges, each tagged with its audience).

### Under the hood (v2)

Resolves the AWS profile once, then finds resources by their `Infrastructure` and `Environment` tags (including the CloudFront and WAF resources in `us-east-1`) and describes each one. ECS daemon services (such as Datadog and logspout) and services that are not `ACTIVE` are not drawn.

- A failed describe call produces a warning and the run continues, leaving that resource's detail out.
- A failed inventory call (listing the tagged resources, or resolving the profile) is an error.
- An environment with no tagged resources produces a warning and an empty diagram.

### Under the hood (v1)

Uses `dalmatian.yml` as the index: the copy the dispatcher has just re-cloned into `bin/tmp/dalmatian-config`, or `DALMATIAN_CONFIG_PATH` when set. It looks each declared resource up by its v1 name with the AWS CLI under the infrastructure role the dispatcher assumes, and draws only resources confirmed live. Beyond what the config declares, it looks up what the v1 Terraform creates for the environment by name: the VPC (`<cluster name>-ecs-<env>-ecs-vpc`) with its subnet tiers and NAT gateway, each pipeline's CodeBuild project and ECR repository, the hosted zone `<env>.<cluster name>.<root domain zone>`, and the Cognito user pool when `enable_cognito_auth` is set. A data store whose config sets `in_use_by` is linked to those services. Otherwise the link is worked out from what the network allows: RDS and Aurora from the cluster security groups (`ecs-sg-<cluster>`) their own security groups let in, on those ports; ElastiCache and OpenSearch, whose rules allow the private subnets rather than security groups, to every service. It does not draw Auto Scaling groups.

- A resource declared in the config but not found in AWS produces a warning naming it and is left out.
- ECS daemon services declared in the config are not drawn; each one produces a warning saying so.
- Any other AWS error, such as access denied or an expired session, is an error, so a diagram is never silently drawn short.
- An infrastructure or environment that is not in the config is an error.

### Exit states

Warnings, such as a failed describe call (v2) or a declared resource missing from AWS (v1), do not change the exit code: the command still exits `0` with the rest of the diagram written.
