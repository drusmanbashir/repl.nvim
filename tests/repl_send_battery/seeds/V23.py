import types
axial = ["a1"]
sel = {"region_overlap": 0.5, "kernels": "any", "mar": ["mar"]}
regions = {"chest": {"contrast": []}}
region_groups = lambda series, overlap: [series]
group_segments = lambda groups: [("chest",) for _ in groups]
s = types.SimpleNamespace(header="HDR")
is_mar = lambda header: header == "HDR"
