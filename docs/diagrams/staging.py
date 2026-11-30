"""
DEP DLM Deployment View — Staging

Rucio, FTS, OPA and the usage reporter run in-cluster; secrets, IdP, DB,
storage RSEs, the ODRL policy source, ARGO accounting and the telemetry
backend are external, with thin collectors (Alloy, SQL exporters) in-cluster.
The usage reporter (daily CronJob) reads transfer history from Rucio and
reports it to ARGO (dry-run in the testbed). Structurally identical to
production.

Edges carry no labels (Graphviz misplaces edge labels):
  solid = request/control, dashed = config (GitOps, secrets, policy),
  dotted = telemetry, bold = data (bytes).

Regenerate: python3 staging.py  (writes generated/staging.png)
"""

from diagrams import Diagram, Cluster, Edge
from diagrams.k8s.compute import Cronjob, Deployment
from diagrams.k8s.network import Ingress
from diagrams.onprem.compute import Server
from diagrams.onprem.database import PostgreSQL
from diagrams.onprem.security import Vault
from diagrams.onprem.gitops import Argocd
from diagrams.onprem.identity import Dex  # closest available generic OIDC IdP icon
from diagrams.onprem.monitoring import Grafana
from diagrams.generic.storage import Storage
from diagrams.programming.flowchart import Document

graph_attr = {"fontsize": "22", "bgcolor": "white", "pad": "0.6", "splines": "polyline"}
node_attr = {"fontsize": "11"}

with Diagram(
    "DEP DLM — Staging (external secrets, IdP, DB, storage, policies, telemetry)",
    filename="generated/staging",
    outformat="png",
    show=False,
    direction="LR",
    graph_attr=graph_attr,
    node_attr=node_attr,
):
    gitops = Argocd("GitOps engine\n(Argo CD or Flux)")

    with Cluster("External services"):
        ext_vault = Vault("Partner Vault\n(K8s auth)")
        ext_idp = Dex("External IdP\n(EGI Check-In /\nLS AAI / partner)")
        ext_db = PostgreSQL("Managed\nPostgreSQL")
        ext_policies = Document("ODRL policy\nrepository (WP4)")
        ext_obs = Grafana("Observability backend\n(central or managed)")
        ext_argo = Server("ARGO usage\naccounting\n(dry-run in testbed)")
        source_rses = Storage("Source RSEs")
        dest_rses = Storage("Destination RSEs")

    with Cluster("k8s: dep-dlm-staging"):
        ingress = Ingress("Ingress\n(DNS/TLS)")
        eso = Deployment("External Secrets\nOperator")
        opa = Deployment("OPA")
        rucio_server = Deployment("Rucio Server")
        rucio_daemons = Deployment("Rucio Daemons")
        fts = Deployment("FTS3")
        usage_reporter = Cronjob("Usage Reporter\n(daily)")
        collectors = Deployment("Telemetry collectors\n(Alloy, SQL exporters)")

        gitops >> Edge(style="dashed") >> rucio_server
        ingress >> rucio_server

        eso >> Edge(style="dashed") >> ext_vault
        rucio_server >> ext_db
        rucio_server >> ext_idp
        rucio_server >> opa
        rucio_daemons >> ext_db
        rucio_daemons >> fts
        usage_reporter >> rucio_server
        collectors >> Edge(style="dotted") >> [rucio_server, rucio_daemons, fts]

    opa >> Edge(style="dashed") >> ext_policies
    usage_reporter >> ext_idp
    usage_reporter >> ext_argo
    collectors >> Edge(style="dotted") >> ext_obs
    fts >> source_rses
    fts >> dest_rses
    source_rses >> Edge(style="bold") >> dest_rses
