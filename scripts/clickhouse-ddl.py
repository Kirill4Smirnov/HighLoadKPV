#!/usr/bin/env python3
"""Build a DDL for the managed topology from the logical schema in DZ2."""
import argparse
import re
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cluster", help="Name reported by system.clusters, omitted in dev")
    args = parser.parse_args()
    if args.cluster and not re.fullmatch(r"[a-zA-Z0-9_-]+", args.cluster):
        parser.error("Use a cluster name made of letters, digits, underscores or hyphens.")

    root = Path(__file__).resolve().parents[1]
    sql = (root / "db/analytics-db.sql").read_text()
    table_ddls = re.findall(r"^CREATE TABLE\b[^;]+;", sql, re.M)
    if len(table_ddls) != 2:
        parser.error("Expected the two analytics table definitions.")
    for ddl in table_ddls:
        if args.cluster:
            ddl = re.sub(
                r"^CREATE TABLE (\w+)",
                lambda match: f"CREATE TABLE IF NOT EXISTS cdn.{match[1]} ON CLUSTER '{args.cluster}'",
                ddl,
            )
            ddl = ddl.replace(
                "ENGINE = ReplacingMergeTree",
                "ENGINE = ReplicatedReplacingMergeTree('/clickhouse/tables/{shard}/cdn/{table}', '{replica}')",
            )
        else:
            ddl = ddl.replace("CREATE TABLE ", "CREATE TABLE IF NOT EXISTS cdn.", 1)
        print(ddl, end="\n\n")


if __name__ == "__main__":
    main()
