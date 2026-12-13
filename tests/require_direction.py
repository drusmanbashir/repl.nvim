"""Check product dependencies, including lazy loads and command callbacks."""
from pathlib import Path
import re
import unittest

LUA = Path(__file__).resolve().parents[1] / "lua"
LITERAL = r"""['"](repl(?:\.[\w.]+)?)['"]"""
REQUIRES = re.compile(r"(?:\brequire\s*\(?\s*|\bpcall\s*\(\s*require\s*,\s*)" + LITERAL)
DIRECT_KEYS = re.compile(r"\bbind_key\([^\n]*?(?:\n\s*)?" + LITERAL + r"\s*,")
SELF_CALLBACKS = {"repl.dap_sidecar_backend", "repl.slime"}


class RequireDirection(unittest.TestCase):
    def test_dependencies(self):
        graph = {}
        for file in (LUA / "repl").rglob("*.lua"):
            module = ".".join(file.relative_to(LUA).with_suffix("").parts)
            if module.endswith(".init"):
                module = module.removesuffix(".init")
            source = file.read_text()
            children = set(REQUIRES.findall(source)) | set(DIRECT_KEYS.findall(source))
            if module in SELF_CALLBACKS:
                # Vimscript functions and operatorfunc enter their loaded owner.
                children.discard(module)
            graph[module] = children

        self.assertFalse({"repl", "repl.backend", "repl.actions", "repl.router"} & graph["repl.slime"])
        self.assertEqual(graph["repl.backend"], {"repl.registry"})
        self.assertEqual(graph["repl.actions"], {"repl.backend", "repl.router"})
        self.assertEqual(graph["repl.router"], {"repl.backend", "repl.instances"})
        self.assertTrue({"repl.slime", "repl.peek", "repl.focus"} <= graph["repl"])

        visited = set()

        def walk(module, path):
            self.assertNotIn(module, path, "dependency cycle: " + " -> ".join((*path, module)))
            if module not in visited:
                for child in graph[module]:
                    self.assertIn(child, graph, f"{module} loads an unknown product module")
                    walk(child, (*path, module))
                visited.add(module)

        for module in graph:
            walk(module, ())
        print(f"Verified {len(graph)} product modules")


if __name__ == "__main__":
    unittest.main()
