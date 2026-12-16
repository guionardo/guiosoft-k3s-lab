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
        catalog = builder.validate_and_normalize(self.sample_doc())
        with tempfile.TemporaryDirectory() as tmp:
            builder.build_catalog(catalog, tmp)
            html = (Path(tmp) / "index.html").read_text(encoding="utf-8")
            data = json.loads((Path(tmp) / "catalog.json").read_text(encoding="utf-8"))
        self.assertIn("Catálogo &lt;test&gt;", html)
        self.assertIn("Serviço &lt;x&gt;", html)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", html)
        self.assertNotIn("<script>alert(1)</script>", html)
        self.assertIn("curl -sS &lt;url&gt;", html)
        self.assertEqual(data["services"][0]["probe_job"], "svc-probe")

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
        self.assertEqual(by_id["firecrawl"]["probe_job"], "ai-firecrawl")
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
