# Grafana's PostgreSQL data source, for the DNS query log (#164). From
# Grafana 13 (NixOS 26.11) the core data sources are separate plugins, and
# nixpkgs packages Prometheus's (`grafanaPlugins.prometheus`) but not this
# one (#221). Built with nixpkgs' own helper, from grafana.com's archive at a
# fixed hash. Pinned to 13.0.7 (2026-11-04) rather than 14.0.0, which was
# three days old when this was written. Delete this file and use
# `pkgs.grafanaPlugins.grafana-postgresql-datasource` once nixpkgs has it.
{ grafanaPlugins, lib }:

grafanaPlugins.grafanaPlugin {
  pname = "grafana-postgresql-datasource";
  version = "13.0.7";
  packages.any = {
    url = "https://grafana.com/api/plugins/grafana-postgresql-datasource/versions/13.0.7/download";
    hash = "sha256-YL/BALS521Wx4FWusuGrKogB481e5ZyEkLvHzw62DNQ=";
  };
  meta = {
    description = "Grafana's PostgreSQL data source";
    license = lib.licenses.agpl3Only;
  };
}
