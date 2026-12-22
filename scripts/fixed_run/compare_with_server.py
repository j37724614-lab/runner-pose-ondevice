"""Compare a LocalFixedRun bundle with the case's Server session, as the backend's Compare does.

Runs on the server, where the backend and the Server session are. It takes the bundle the Mac
copied over (a folder with manifest.json), adds the CSV views the backend adds when the iPad
uploads a result (utils/local_result_csv.py `csv_views`), then calls the backend's own
`build_2d_comparison_report` on the Server session and the bundle: the same numbers the Compare
screen shows. The Server session is only read; the CSVs and comparison.json go into the bundle.

    python scripts/fixed_run/compare_with_server.py BUNDLE_DIR --case scripts/fixed_run/cases/37d03be0.json
"""

from __future__ import annotations

import argparse
import json
import sys
import uuid
from pathlib import Path

BACKEND = Path.home() / "running-analysis-backend" / "running-analysis-backend"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("--case", type=Path, required=True)
    parser.add_argument("--backend", type=Path, default=BACKEND)
    args = parser.parse_args()
    sys.path.insert(0, str(args.backend))
    from utils.comparison_v1 import build_2d_comparison_report
    from utils.local_result_csv import csv_views

    case = json.loads(args.case.read_text())
    server_root = Path(case["server"]["session_dir"])
    local_root = args.bundle.resolve()
    if local_root == server_root or server_root in local_root.parents:
        raise SystemExit("the bundle must not be inside the Server session")
    local_manifest = json.loads((local_root / "manifest.json").read_text())
    server_manifest = json.loads((server_root / "manifest.json").read_text())

    artifacts = {
        item["relative_path"]: (local_root / item["relative_path"]).read_bytes()
        for item in local_manifest["artifacts"]
        if item.get("media_type") == "application/json"
    }
    for name, content in csv_views(local_manifest, artifacts).items():
        (local_root / name).write_bytes(content)

    report = build_2d_comparison_report(
        comparison_group_id=uuid.uuid4(),
        server_run_id=uuid.uuid4(),
        local_run_id=uuid.uuid4(),
        server_manifest=server_manifest,
        local_manifest=local_manifest,
        server_root=server_root,
        local_root=local_root,
    )
    (local_root / "comparison.json").write_text(json.dumps(report, indent=2) + "\n")

    print(f"\n== Compare ({report['status']}, same video: {report['input_hashes_match']})")
    for metric in report["metric_differences"]:
        mark = "ok" if metric["within_tolerance"] else "OVER"
        print(f"  {metric['metric']:<38} {metric['absolute_difference']:>9.4f}  "
              f"tolerance {metric['tolerance']:<6} {metric['unit']:<6} {mark}")
    performance = report["performance"]
    if performance["local_duration_seconds"] is not None:
        print(f"  stage time: Local {performance['local_duration_seconds']:.2f} s, "
              f"Server {performance['server_duration_seconds'] or float('nan'):.2f} s")
    for warning in report["warnings"]:
        print(f"  note: {warning}")
    print(f"\ncomparison: {local_root / 'comparison.json'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
