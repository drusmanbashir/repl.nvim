def select_study(series: list, prof: dict) -> list:
    """One study's candidates -> picks: selection.contrast, axial only, then per study or per z-group region:
    regions keep rule, selection.kernels, selection.phase, lowest SeriesNumber."""
    sel = prof["selection"]
    regions = prof["regions"]
    date = series[0].header.get("StudyDate", "")
    wants_contrast = sel["contrast"] == "required"
    if sel["contrast"] != "any" and series[0].contrast_given != wants_contrast:
        logging.info("Study %s skipped: profile contrast=%s", date, sel["contrast"])
        return []
    axial = [s for s in series if s.is_axial]
    if not axial:
        descs = [s.header.get("SeriesDescription", "") for s in series]
        raise ValueError(f"No axial CT series in study {date}; series: {descs}")
    kernels = {s.kernel_class(prof["kernel_map"]) for s in axial}
    unknown = sorted(k for k in kernels if k.startswith("unknown:"))
    if unknown:
        logging.warning("Study %s: kernels not in kernels.yaml: %s", date, unknown)
    if regions:
        groups = region_groups(axial, sel["region_overlap"])
        segments = group_segments(groups)
    else:
        groups = [axial]
        segments = [()]
    picks = []
    for group, segs in zip(groups, segments):
        if segs:
            wanted = [seg for seg in segs if seg in regions]
            rules = [regions[seg]["contrast"] for seg in wanted]
            passes = all(not rule or group[0].contrast_given in rule for rule in rules)
            if not wanted or not passes:
                continue
        kept = [s for s in group if sel["kernels"] == "any" or s.kernel_class(prof["kernel_map"]) in sel["kernels"]]
        routine = [s for s in kept if s.phase == "routine"]
        routine_or_kept = routine or kept
        pools = {"prefer_routine": routine_or_kept, "routine_only": routine, "any": kept}
        pool = pools[sel["phase"]]
        if not pool:
            continue
        pick = min(pool, key=lambda s: int(s.header.SeriesNumber))
        pick.region = segs
        picks.append(pick)
    return picks


def select_series(series: list, sel: dict, kernel_map: dict) -> list:
    """Axial series of one study -> the series to convert, ordered by region then variant (profile selection block)."""
    picks = []
    for region in region_groups(series, sel["region_overlap"]):
        kept = [s for s in region
                if (sel["kernels"] == "any" or kernel_class(s.header, kernel_map) in sel["kernels"])
                and ("mar" if is_mar(s.header) else "plain") in sel["mar"]]
        routine = [s for s in kept if contrast_phase(s.header) == "routine"]
        pool = {"prefer_routine": routine or kept, "routine_only": routine, "any": kept}[sel["phase"]]
        variants = defaultdict(list)
        for s in pool:
            variants[(contrast_phase(s.header), kernel_class(s.header, kernel_map), is_mar(s.header))].append(s)
        picks += [pick_by_thickness(variants[key], sel["min_mm"]) for key in sorted(variants)]
    return picks
