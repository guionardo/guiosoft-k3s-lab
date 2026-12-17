import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


builder = load_module("ai_hub_build", ROOT / "scripts/ai-hub-build.py")
status = load_module("ai_hub_status", ROOT / "kubernetes/apps/ai/hub/status.py")
validator = load_module("ai_hub_validate", ROOT / "scripts/ai-hub-validate.py")


class GeneratorTests(unittest.TestCase):
    def sample_doc(self):
        return {
            "version": 1,
            "title": "Catálogo <test>",
            "description": "descrição",
            "services": [
                {
                    "id": "svc",
                    "name": "Serviço <x>",
                    "summary": "<script>alert(1)</script>",
                    "hostname": "svc.guiosoft.info",
                    "url": "https://svc.guiosoft.info/",
                    "protocol": "HTTPS",
                    "auth": {"required": False, "note": "nota"},
                    "endpoints": [{"name": "API", "url": "https://svc.guiosoft.info/", "description": "d"}],
                    "examples": [{"title": "curl", "language": "shell", "code": "curl -sS <url>\n"}],
                    "dashboard": None,
                    "probe_job": "svc-probe",
                }
            ],
        }

    def test_render_escapes_catalog_values(self):
        doc = self.sample_doc()
        doc["services"][0]["prompts"] = [
            {
                "title": "Prompt <b>",
                "prompt": "Configure <agent> com $OMNIROUTE_API_KEY\n",
            }
        ]
        catalog = builder.validate_and_normalize(doc)
        with tempfile.TemporaryDirectory() as tmp:
            builder.build_catalog(catalog, tmp)
            html = (Path(tmp) / "index.html").read_text(encoding="utf-8")
            data = json.loads((Path(tmp) / "catalog.json").read_text(encoding="utf-8"))
        self.assertIn("Catálogo &lt;test&gt;", html)
        self.assertIn("Serviço &lt;x&gt;", html)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", html)
        self.assertNotIn("<script>alert(1)</script>", html)
        self.assertIn("curl -sS &lt;url&gt;", html)
        self.assertIn("Prompts para agentes", html)
        self.assertIn("Prompt &lt;b&gt;", html)
        self.assertIn("Configure &lt;agent&gt; com $OMNIROUTE_API_KEY", html)
        self.assertEqual(data["services"][0]["probe_job"], "svc-probe")
        self.assertEqual(data["services"][0]["prompts"][0]["title"], "Prompt <b>")

    def test_validation_rejects_malformed_prompts(self):
        doc = self.sample_doc()
        doc["services"][0]["prompts"] = [{"title": "sem texto"}]
        with self.assertRaises(ValueError):
            builder.validate_and_normalize(doc)
        doc = self.sample_doc()
        doc["services"][0]["prompts"] = "not a list"
        with self.assertRaises(ValueError):
            builder.validate_and_normalize(doc)

    def test_validation_rejects_duplicate_or_bad_id(self):
        doc = self.sample_doc()
        doc["services"].append(dict(doc["services"][0]))
        with self.assertRaises(ValueError):
            builder.validate_and_normalize(doc)
        doc = self.sample_doc()
        doc["services"][0]["id"] = "Bad ID"
        with self.assertRaises(ValueError):
            builder.validate_and_normalize(doc)

    def test_repository_catalog_loads_with_memory_router_and_firecrawl(self):
        doc = builder.validate_and_normalize(
            builder.load_yaml(ROOT / "kubernetes/apps/ai/hub/catalog.yaml")
        )
        by_id = {svc["id"]: svc for svc in doc["services"]}
        self.assertIn("hub", by_id)
        self.assertIn("router", by_id)
        self.assertIn("memory", by_id)
        self.assertIn("firecrawl", by_id)
        self.assertEqual(by_id["router"]["hostname"], "router.guiosoft.info")
        self.assertEqual(by_id["router"]["probe_job"], "ai-router")
        self.assertTrue(by_id["router"]["auth"]["required"])
        self.assertEqual(by_id["memory"]["hostname"], "memory.guiosoft.info")
        self.assertEqual(by_id["memory"]["probe_job"], "ai-memory")
        self.assertTrue(by_id["memory"]["auth"]["required"])
        self.assertTrue(
            any("memory.guiosoft.info/mcp" in ep["url"] for ep in by_id["memory"]["endpoints"]),
            "memory catalog should expose the MCP endpoint",
        )
        memory_prompts = by_id["memory"].get("prompts", [])
        self.assertGreaterEqual(len(memory_prompts), 1)
        memory_prompt = "\n".join(item["prompt"] for item in memory_prompts)
        self.assertIn("https://memory.guiosoft.info/mcp", memory_prompt)
        self.assertIn("MEMORY_API_KEY", memory_prompt)
        self.assertIn("{env:MEMORY_API_KEY}", memory_prompt)
        self.assertIn("guiosoft-info.local", memory_prompt)
        self.assertIn("sops --decrypt", memory_prompt)
        self.assertFalse(
            any("<MEMORY_API_KEY>" in ex["code"] for ex in by_id["memory"]["examples"]),
            "memory examples should use env interpolation instead of a literal placeholder",
        )
        self.assertEqual(by_id["firecrawl"]["probe_job"], "ai-firecrawl")
        firecrawl_prompts = by_id["firecrawl"].get("prompts", [])
        self.assertGreaterEqual(len(firecrawl_prompts), 1)
        firecrawl_prompt = "\n".join(item["prompt"] for item in firecrawl_prompts)
        self.assertIn("FIRECRAWL_API_URL", firecrawl_prompt)
        self.assertIn("http://firecrawl.guiosoft.info", firecrawl_prompt)
        self.assertIn("firecrawl-mcp@3.43.1", firecrawl_prompt)
        self.assertNotIn("npx -y firecrawl-mcp", firecrawl_prompt)
        self.assertFalse(
            any("npx" in ex["code"] for ex in by_id["firecrawl"]["examples"]),
            "firecrawl examples should not use the old npx setup",
        )
        router_prompts = by_id["router"].get("prompts", [])
        self.assertGreaterEqual(len(router_prompts), 2)
        prompt_text = "\n".join(item["prompt"] for item in router_prompts)
        self.assertIn("https://router.guiosoft.info/v1", prompt_text)
        self.assertIn("https://router.guiosoft.info/api/mcp/stream", prompt_text)
        self.assertIn("OMNIROUTE_API_KEY", prompt_text)
        self.assertTrue(
            any("FIRECRAWL_API_URL" in ex["code"] for ex in by_id["firecrawl"]["examples"]),
            "firecrawl catalog should include an OpenCode/MCP configuration example",
        )


class ValidationTests(unittest.TestCase):
    def sample_inputs(self, probe_jobs="jobName: ai-hub\njobName: ai-router"):
        catalog = {
            "services": [
                {"hostname": "hub.guiosoft.info", "probe_job": "ai-hub"},
                {"hostname": "router.guiosoft.info", "probe_job": "ai-router"},
            ]
        }
        rendered = "\n".join(
            [
                "host: hub.guiosoft.info",
                "host: router.guiosoft.info",
                probe_jobs,
            ]
        )
        terraform = "\n".join(
            [
                'hostname = "hub.guiosoft.info"',
                'service  = "http_status:404"',
                'hostname = "router.guiosoft.info"',
                'service  = "http_status:404"',
                'hostname = "*.guiosoft.info"',
                'service  = "http://localhost:8080"',
            ]
        )
        return catalog, rendered, terraform

    def test_validate_accepts_catalog_hosts_with_ingress_blocks_and_probes(self):
        catalog, rendered, terraform = self.sample_inputs()
        validator.validate(catalog, rendered, terraform)

    def test_validate_requires_probe_for_catalog_probe_job(self):
        catalog, rendered, terraform = self.sample_inputs(probe_jobs="jobName: ai-hub")
        with self.assertRaises(SystemExit) as ctx:
            validator.validate(catalog, rendered, terraform)
        self.assertIn("ai-router", str(ctx.exception))


class ObservabilityTests(unittest.TestCase):
    def test_ai_services_dashboard_is_valid_grafana_json(self):
        path = ROOT / "kubernetes/observability/ai-services-dashboard.yaml"
        doc = builder.load_yaml(path)
        self.assertEqual(doc["metadata"]["namespace"], "monitoring")
        self.assertEqual(doc["metadata"]["labels"]["grafana_dashboard"], "1")
        dashboard = json.loads(doc["data"]["ai-services.json"])
        self.assertEqual(dashboard["title"], "AI Services - Homelab")
        self.assertGreaterEqual(len(dashboard.get("panels", [])), 6)
        exprs = [
            target.get("expr", "")
            for panel in dashboard["panels"]
            for target in panel.get("targets", [])
        ]
        self.assertTrue(any('probe_success{job=~"ai-.*"}' in expr for expr in exprs), exprs)
        self.assertTrue(any("probe_duration_seconds" in expr for expr in exprs), exprs)
        self.assertTrue(any("kubelet_volume_stats_used_bytes" in expr for expr in exprs), exprs)
        self.assertTrue(any("kube_pod_container_status_restarts_total" in expr for expr in exprs), exprs)

    def test_ai_alert_rules_cover_probes_router_restarts_and_pvc(self):
        path = ROOT / "kubernetes/apps/ai/alerts.yaml"
        doc = builder.load_yaml(path)
        self.assertEqual(doc["metadata"]["namespace"], "ai")
        self.assertEqual(doc["metadata"]["labels"]["release"], "kube-prometheus-stack")
        rules = {
            rule["alert"]: rule["expr"]
            for group in doc["spec"]["groups"]
            for rule in group["rules"]
        }
        self.assertEqual(
            set(rules),
            {
                "AIProbeDown",
                "AIRouterProbeHTTPError",
                "AIRouterProbeHighLatency",
                "AIPodRestarts",
                "AIPVCUsageHigh",
            },
        )
        self.assertIn('probe_success{job=~"ai-.*"}', rules["AIProbeDown"])
        self.assertIn('probe_http_status_code{job="ai-router"}', rules["AIRouterProbeHTTPError"])
        self.assertIn('probe_duration_seconds{job="ai-router"}', rules["AIRouterProbeHighLatency"])
        self.assertIn('namespace="ai"', rules["AIPodRestarts"])
        self.assertIn("kubelet_volume_stats_used_bytes", rules["AIPVCUsageHigh"])

    def test_dr_allowlist_and_neutralization_cover_ai_pvcs(self):
        for name in ("scripts/dr-pv-remap.sh", "scripts/dr-preflight.sh"):
            text = (ROOT / name).read_text(encoding="utf-8")
            self.assertIn("ai/memory-data", text, name)
            self.assertIn("ai/omniroute-data", text, name)
        neutralize = (ROOT / "scripts/dr-neutralize.sh").read_text(encoding="utf-8")
        self.assertIn("scale_deployments ai", neutralize)
        self.assertIn("verify_zero_replicas ai deploy", neutralize)


class StatusTests(unittest.TestCase):
    def test_probe_status_maps_prometheus_payload(self):
        def payload(value):
            return {"status": "success", "data": {"result": [{"value": [0, value]}]}}

        self.assertEqual(status.probe_status(payload("1")), "up")
        self.assertEqual(status.probe_status(payload("0")), "down")
        self.assertEqual(status.probe_status({"status": "success", "data": {"result": []}}), "unknown")
        self.assertEqual(status.probe_status({"status": "error"}), "unknown")
        self.assertEqual(status.probe_status(None), "unknown")

    def test_build_status_handles_probe_failure_and_missing_probe(self):
        catalog = {
            "services": [
                {"id": "hub", "probe_job": "ai-hub"},
                {"id": "firecrawl", "probe_job": None},
                {"id": "broken", "probe_job": "broken"},
            ]
        }

        def fake_query(job):
            if job == "broken":
                raise OSError("prometheus down")
            return "down"

        result = status.build_status(catalog, fake_query)
        self.assertEqual(result["services"]["hub"], {"status": "down", "probe_job": "ai-hub"})
        self.assertEqual(result["services"]["firecrawl"], {"status": "unknown", "probe_job": None})
        self.assertEqual(result["services"]["broken"], {"status": "unknown", "probe_job": "broken"})
        self.assertTrue(result["generated_at"].endswith("Z"))

    def test_write_status_is_atomic_and_valid_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "nested" / "status.json"
            status.write_status(path, {"services": {"hub": {"status": "up"}}})
            self.assertEqual(json.loads(path.read_text(encoding="utf-8"))["services"]["hub"]["status"], "up")
            self.assertFalse(path.with_name("status.json.tmp").exists())


if __name__ == "__main__":
    unittest.main()
