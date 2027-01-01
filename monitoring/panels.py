import json
from string import Template

import yaml

with open("dashboard.json") as dashboard:
    panels = json.load(dashboard)["panels"]
with open("test.yml") as fixture:
    suite = yaml.safe_load(fixture)

checks = suite["tests"][0]["promql_expr_test"]
for index, (app, environment) in enumerate(
    [("shop", "test"), ("shop", "dev"), ("blog", "test"), ("blog", "dev")]
):
    expected = {
        "Oban pending jobs": index,
        "Oldest pending job": index * 10,
        "VM processes": 100 + index,
        "Seconds since last collection": 0,
    }
    if index == 0:
        expected.update({
            "HTTP requests": 10 / 120,
            "HTTP 5xx fraction": 0,
            "HTTP mean": 0.19,
            "HTTP p95": 0.55,
            "LiveView callbacks / s": 105 / 120,
            "Database queries / s": 210 / 120,
            "Outgoing HTTP responses": 105 / 120,
            "Outgoing connection failures / s": 105 / 120,
        })
    for panel in panels:
        expr = Template(panel["targets"][0]["expr"]).substitute(app=app, environment=environment)
        value = expected.pop(panel["title"], None)
        checks.append({
            "expr": f"sum({expr})",
            "eval_time": "105s",
            "exp_samples": [] if value is None else [{"labels": "{}", "value": value}],
        })
        if panel["title"] == "Oban pending jobs":
            checks.append({"expr": expr, "eval_time": "165s", "exp_samples": []})
    assert not expected

print(yaml.safe_dump(suite))
