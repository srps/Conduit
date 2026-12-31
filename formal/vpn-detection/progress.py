# SPDX-License-Identifier: Apache-2.0
"""Supplementary TLC checks for the full tier. See decision 0071 and the two Progress modules."""
import argparse
import re
import sys

import check


def validate(spec, text, proof):
    """Keep the proof tied to the original weak fairness and the same state predicates."""
    fair = set(re.findall(r"WF_vars\((\w+)\)", text.split("Fairness ==")[-1].split("Spec ==")[0]))
    if spec is check.DETECTION:
        actions = proof.split("FairStep ==")[-1].split("\n\n")[0]
        used = set(re.findall(r"\w+", actions))
        valid = used == fair and len(used) == 15
        goals = {"NoStuckUnknown": "[]<>GateSettled", "FilesFollowVPN": "<>[]FilesMatch",
                 "VPNReconnects": "[]<>TunnelUp"}
    else:
        actions = proof.split("Owed ==")[-1].split("CanProgress ==")[0]
        used = set(re.findall(r"->\s*(\w+)", actions))
        valid = used <= fair and len(used) == 6
        goals = {"EventuallyWithdrawn": "[]<>WithdrawalOK", "KeyReturns": "[]<>ReturnOK"}
    lines = text.splitlines()
    valid = valid and r"Spec == Init /\ [][Next]_vars /\ Fairness" in lines
    if not valid or not all(f"{name} == {goal}" in lines for name, goal in goals.items()):
        sys.exit(f"{spec.module}Progress: review the fair actions and temporal goals against {spec.module}.tla "
                 "and update the progress argument and controls. The proof must imply the direct properties "
                 "under their actual fairness assumptions (decision 0071).")
    return set(goals)


def searches(spec):
    """Prove every shared temporal search and challenge the lemmas with each historical fault."""
    module = spec.module + "Progress"
    proof = (check.HERE / f"{module}.tla").read_text()
    original = spec.text()
    goals = validate(spec, original, proof)
    detection = spec is check.DETECTION
    invariant, action = ("SuffixOK", "Settles") if detection else ("CanProgress", "ProgressProof")

    def build(name, bounds, text, target="all", invariants=(), expect="pass", next_action="Next"):
        model = check.Check(name, dict(bounds, Target=f'"{target}"'), [*invariants, invariant], spec=spec)
        cfg = model.config(next_action) + f"PROPERTY {action}\n"
        return check.Search(f"progress-{name}", module,
                            {f"{spec.module}.tla": text, f"{module}.tla": proof, f"{module}.cfg": cfg},
                            expect, engines=("tlc",))

    checks, mutants = check.select(spec=spec.name, full_specs={spec.name}, mutants=True)
    for case, bounds in checks:
        if not case.properties or "tlc" not in case.engines:
            continue
        if set(case.properties) != goals:
            sys.exit(f"{case.name}: update {module} and its controls before trying a different set of temporal "
                     "goals. Every property needs a proof at these bounds (decision 0071).")
        yield build(case.name, bounds, original, invariants=case.invariants)

    if detection:
        yield build("cycle", check.CHECK_NAMED["liveness-helper-outage"].full, original,
                    expect="action:Settles", next_action="CycleNext")
    for mutant, bounds in mutants:
        if mutant.expect in check.TEMPORAL:
            # The two transport regressions can take the selected step without progress.
            # All other historical faults leave a bad state without the required step.
            bad_step = mutant.name in ("ov-real-query-failure-per-interval", "ov-recheck-over-udp")
            yield build(f"mutant-{mutant.name}", bounds, mutant.text(), target=mutant.expect,
                        expect="action:ProgressProof" if bad_step else invariant)


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spec", choices=check.SPECS)
    args = parser.parse_args()
    check.validate()
    check.run_searches(searches(check.SPECS[args.spec]), ["tlc"], timeout=0)
