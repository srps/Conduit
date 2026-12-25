#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fixtures for check-event-catalogue.py: a copy of the repository's Sources/
and docs/events.md passes, then one mutation per failure the check exists to
catch, each with the failure it must report, and a few changes it must accept."""
import contextlib
import importlib.util
import io
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

script = Path(__file__).with_name('check-event-catalogue.py')
repository = script.resolve().parent.parent
spec = importlib.util.spec_from_file_location('check_event_catalogue', script)
catalogue_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(catalogue_check)
PRODUCT = 'Sources/ProxyKernel/Proxy/ProxyOrchestrator.swift'
PM_SIM = 'Sources/pm-sim/VPNFlapScenarios.swift'
LOCATION = 'Sources/PlatformMac/LocationSettingsRecovery.swift'
MENU_BAR = 'Sources/Conduit/App/MenuBarPresentation.swift'
APP = 'Sources/Conduit/App/AppState.swift'
TYPED = 'Sources/RuntimeEvents/LifecycleEvents.swift'
CONFIG_WORKFLOW = 'Sources/RuntimeEvents/ConfigurationWorkflowEvents.swift'
RUNTIME_SERVICE = 'Sources/RuntimeEvents/RuntimeServiceEvents.swift'
WIRE_RUNTIME_SERVICE = 'Sources/ConduitShared/ControlRuntimeServiceEvent.swift'
PROXY_RECOVERY = 'Sources/RuntimeEvents/ProxyRecoveryEvents.swift'
WIRE_PROXY_RECOVERY = 'Sources/ConduitShared/ControlProxyRecoveryEvent.swift'
RECOVERY_SIM = 'Sources/pm-sim/RecoveryLadderScenarios.swift'
PAYLOAD = 'Sources/RuntimeEvents/RuntimeEventPayload.swift'
WIRE = 'Sources/ConduitShared/ControlRuntimeEventTyped.swift'
KERNEL = 'Sources/ProxyKernel/Models/RuntimeEvent.swift'
UPDATES = 'Sources/PlatformMac/AppUpdates.swift'
EVENTS = 'docs/events.md'
MUTATED = (PRODUCT, PM_SIM, LOCATION, MENU_BAR, APP, TYPED, CONFIG_WORKFLOW, RUNTIME_SERVICE, WIRE_RUNTIME_SERVICE,
           PROXY_RECOVERY, WIRE_PROXY_RECOVERY, RECOVERY_SIM, PAYLOAD, WIRE, KERNEL, UPDATES, EVENTS)  # restored after each case


def append(path, text):
    return lambda root: (root / path).write_text((root / path).read_text() + '\n' + text + '\n')


def replace(path, old, new):
    def mutate(root):
        source = (root / path).read_text()
        assert old in source, (path, old)
        (root / path).write_text(source.replace(old, new, 1))
    return mutate


def drop_catalogue_row(name):
    def mutate(root):
        lines = (root / EVENTS).read_text().splitlines()
        kept = [line for line in lines if not line.startswith(f'| `{name}` |')]
        assert len(kept) == len(lines) - 1, name
        (root / EVENTS).write_text('\n'.join(kept) + '\n')
    return mutate


def add_catalogue_row(row):
    return replace(EVENTS, '| `vpn.connected` |', f'{row}\n| `vpn.connected` |')


def both(*mutations):
    def mutate(root):
        for mutation in mutations:
            mutation(root)
    return mutate


# (label, mutation, text the failure must contain)
rejected = [
    ('runtime service literal bypasses typed producer',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "runtime_service.fault")'),
     'is a typed name'),
    ('future runtime service name bypasses closed namespace',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "runtime_service.future")'),
     'in the closed runtime_service namespace'),
    ('runtime service domain inventory drifts',
     replace(RUNTIME_SERVICE, 'case fault = "runtime_service.fault"', 'case fault = "runtime_service.renamed"'),
     'typed inventory'),
    ('runtime service wire inventory drifts',
     replace(WIRE_RUNTIME_SERVICE, 'case fault = "runtime_service.fault"', 'case fault = "runtime_service.renamed"'),
     'wire spells'),
    ('runtime service namespace gate removed',
     replace(PAYLOAD, 'name.hasPrefix(runtimeServicePrefix)', 'false'),
     'requiresTypedPayload no longer closes the runtime_service namespace'),
    ('proxy recovery literal bypasses typed producer',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "proxy_recovery.failed", detail: summary)'),
     'is a typed name'),
    ('future proxy recovery name bypasses closed namespace',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "proxy_recovery.partial")'),
     'in the closed proxy_recovery namespace'),
    ('proxy recovery name built at run time',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "proxy_recovery" + "." + outcome)'),
     'in the closed proxy_recovery namespace'),
    ('pm-sim matches a proxy recovery name as a literal',
     append(RECOVERY_SIM, 'let probe = events.filter { $0.event == "proxy_recovery.recovered" }'),
     '`proxy_recovery.recovered` is a typed name'),
    ('proxy recovery domain inventory drifts',
     replace(PROXY_RECOVERY, 'case failed = "proxy_recovery.failed"', 'case failed = "proxy_recovery.renamed"'),
     'ProxyRecoveryEventName lists'),
    ('proxy recovery inventory widened without a wire case',
     replace(PROXY_RECOVERY, 'case failed = "proxy_recovery.failed"',
             'case failed = "proxy_recovery.failed"\n    case partial = "proxy_recovery.partial"'),
     'ProxyRecoveryEventName lists'),
    ('proxy recovery wire inventory drifts',
     replace(WIRE_PROXY_RECOVERY, 'case recovered = "proxy_recovery.recovered"', 'case recovered = "proxy_recovery.renamed"'),
     'wire spells'),
    ('proxy recovery namespace gate removed',
     replace(PAYLOAD, 'name.hasPrefix(proxyRecoveryPrefix)', 'false'),
     'requiresTypedPayload no longer closes the proxy_recovery namespace'),

    ('catalogue entry removed', drop_catalogue_row('auth.upstream_not_trusted'),
     '`auth.upstream_not_trusted` is emitted but not catalogued'),
    ('undocumented literal at an event label',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .auth, event: "auth.brand_new")'),
     '`auth.brand_new` is emitted but not catalogued'),
    ('undocumented literal passed through a helper', append(PRODUCT, 'emitEvent(.health, "upstream.brand_new")'),
     '`upstream.brand_new` is emitted'),
    ('undocumented rawValue in a known family', append(PRODUCT, 'enum Probe: String { case a = "vpn.brand_new" }'),
     '`vpn.brand_new` is emitted'),
    ('undocumented literal in a new family at an event label',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "brandnew.thing")'),
     '`brandnew.thing` is emitted'),
    ('undocumented raw string', append(PRODUCT, 'let probe = #"pac.brand_new"#'), '`pac.brand_new` is emitted'),
    ('unlisted interpolated name', append(PRODUCT, 'let probe = "pac.\\(stage)_done"'), 'built at run time'),
    ('unlisted concatenated name', append(PRODUCT, 'let probe = "routing." + suffix'), 'built at run time'),
    ('catalogued name nothing emits', add_catalogue_row('| `pac.ghost` | Never emitted. |'),
     '`pac.ghost` is catalogued but no product source emits it'),
    ('shorthand catalogue token',
     replace(EVENTS, '`vpn.flap.start` / `vpn.flap.recovered`', '`vpn.flap.start` / `recovered`'),
     '`recovered` is not a full event name'),
    ('built name removed from its file', replace(LOCATION, '"platform.location_" + event', 'prefix + event'),
     'no longer appears in'),
    ('new location report suffix', append(LOCATION, 'report("brand_new", detail)'),
     '`platform.location_brand_new` is built by'),
    ('location suffix in a ternary with a call', append(LOCATION, 'report(check() ? "brand_new" : "failed", detail)'),
     '`platform.location_brand_new` is built by'),
    ('location report fed a variable', append(LOCATION, 'report(name, detail)'), 'is not given a string literal'),
    ('location suffix no longer reported',
     replace(LOCATION, 'report("legacy_retired",', 'report("legacy_cleanup",'),
     '`platform.location_legacy_retired` is listed'),
    ('helper operation renamed', replace(APP, 'changeHelper(\n            "install",', 'changeHelper(\n            "repair",'),
     '`helper.repair_failed` is built by'),
    ('multi-line literal', append(PRODUCT, 'let probe = """\n    auth.brand_new\n    """'),
     '`auth.brand_new` is emitted'),
    ('raw multi-line literal', append(PRODUCT, 'let probe = #"""\n    auth.brand_new\n    """#'),
     '`auth.brand_new` is emitted'),
    ('unicode escape', append(PRODUCT, 'let probe = RuntimeEvent(kind: .auth, event: "auth.\\u{62}rand_new")'),
     '`auth.brand_new` is emitted'),
    ('concatenation across spaces', append(PRODUCT, 'let probe = "auth."    + "brand_new"'), 'built at run time'),
    ('concatenation across a comment', append(PRODUCT, 'let probe = "auth." /* suffix */ + "brand_new"'),
     'built at run time'),
    ('event label with a space', append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event : "brandnew.thing")'),
     '`brandnew.thing` is emitted'),
    ('event label then a long comment',
     append(PRODUCT, 'RuntimeEvent(kind: .health, event: /* a comment longer than forty characters */ "brandnew.thing")'),
     '`brandnew.thing` is emitted'),
    ('line continuation after trailing spaces',
     append(PRODUCT, 'let probe = """\n    auth.\\  \n    brand_new\n    """'), '`auth.brand_new` is emitted'),
    ('helper name assembled differently',
     replace(APP, '"helper.\\(operation)_failed"', '"helper.\\(operation + "_extra")_failed"'),
     'is no longer built as'),
    ('location name assembled differently',
     replace(LOCATION, '"platform.location_" + event, detail', '"platform.location_" + event + "_extra", detail'),
     'is no longer built as'),
    ('multi-line line continuation',
     append(PRODUCT, 'let probe = """\n    auth.\\\n    brand_new\n    """'), '`auth.brand_new` is emitted'),
    ('feeding call inside an interpolation', append(LOCATION, 'let probe = "\\(report("brand_new", detail))"'),
     '`platform.location_brand_new` is built by'),
    ('concatenation inside an interpolation', append(PRODUCT, 'let probe = "\\("auth." + suffix)"'),
     'built at run time'),
    ('event label inside an interpolation',
     append(PRODUCT, 'let probe = "\\(RuntimeEvent(kind: .health, event: "brandnew.thing"))"'),
     '`brandnew.thing` is emitted'),
    ('comment opener inside a regex literal',
     append(PRODUCT, 'let r = #/a/*/#\nlet probe = RuntimeEvent(kind: .auth, event: "auth.brand_new")'),
     '`auth.brand_new` is emitted'),
    ('parenthesised concatenation', append(PRODUCT, 'RuntimeEvent(kind: .auth, event: ("auth.") + suffix)'),
     'built at run time'),
    ('parenthesised event argument', append(PRODUCT, 'RuntimeEvent(kind: .auth, event: ("brandnew.one"))'),
     '`brandnew.one` is emitted'),
    ('ternary event argument',
     append(PRODUCT, 'RuntimeEvent(kind: .auth, event: flag ? "brandnew.one" : "brandnew.two")'),
     '`brandnew.two` is emitted'),
    ('raw string with a long delimiter',
     append(PRODUCT, 'let probe = ########"auth.\\########u{62}rand_new"########'), '`auth.brand_new` is emitted'),
    ('indented catalogue row with no emitter', add_catalogue_row('  | `pac.ghost` | Never emitted. |'),
     '`pac.ghost` is catalogued but no product source emits it'),
    ('pm-sim asserts on an undocumented name',
     append(PM_SIM, 'let probe = events.filter { $0.event == "vpn.brand_new" }'),
     'pm-sim refers to `vpn.brand_new`'),
    ('NOT_EVENTS entry no longer used', replace(MENU_BAR, '"network.slash"', '"wifi.slash"'),
     '"network.slash" is listed'),
    ('typed name emitted through the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle.superseded", detail: "x")'),
     '`lifecycle.superseded` is a typed name'),
    ('version_changed emitted through the legacy envelope by a producer',
     append(UPDATES, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle.version_changed", detail: "from=1 to=2")'),
     '`lifecycle.version_changed` is a typed name'),
    ('planned crash_restart emitted through the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle.crash_restart", detail: "x")'),
     '`lifecycle.crash_restart` is in the closed lifecycle namespace'),
    ('typed name read as a literal by a consumer',
     append(PM_SIM, 'let probe = events.filter { $0.event == "lifecycle.coalesced" }'),
     '`lifecycle.coalesced` is a typed name'),
    ('typed inventory widened without a typed case',
     replace(TYPED, 'case terminationDrainExpired = "lifecycle.termination_drain_expired"',
             'case terminationDrainExpired = "lifecycle.termination_drain_expired"\n    case brandNew = "lifecycle.brand_new"'),
     'LifecycleEventName lists'),
    ('config.workflow name emitted through the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .config, event: "config.workflow.observed", detail: "x")'),
     '`config.workflow.observed` is a typed name'),
    ('unpinned config.workflow name in the closed namespace',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .config, event: "config.workflow.future", detail: "x")'),
     '`config.workflow.future` is in the closed config.workflow namespace'),
    ('config.workflow inventory widened without a typed case',
     replace(CONFIG_WORKFLOW, 'case superseded = "config.workflow.superseded"',
             'case superseded = "config.workflow.superseded"\n    case brandNew = "config.workflow.brand_new"'),
     'ConfigurationWorkflowEventName lists'),
    ('legacy envelope stops refusing typed names',
     replace(KERNEL, '!RuntimeEventPayload.requiresTypedPayload(event)', 'true'),
     'no longer refuses the typed namespaces'),
    ('unreviewed lifecycle name in the closed namespace',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle.future", detail: "x")'),
     '`lifecycle.future` is in the closed lifecycle namespace'),
    ('lifecycle namespace name built at run time',
     append(PRODUCT, 'let probe = "lifecycle." + suffix'),
     'built at run time'),
    ('wire spells a typed name the inventory does not pin',
     replace(WIRE, '"lifecycle.coalesced"', '"lifecycle.brand_new"'),
     'the wire spells'),
    ('untyped exception reintroduced for version_changed',
     append(PAYLOAD, 'extension RuntimeEventPayload { static let legacyLifecycleNames: Set<String> = ["lifecycle.version_changed"] }'),
     'legacyLifecycleNames reintroduces'),
    ('untyped exception reintroduced for a future name',
     append(PAYLOAD, 'extension RuntimeEventPayload { static let legacyLifecycleNames: Set<String> = ["lifecycle.future"] }'),
     'legacyLifecycleNames reintroduces'),
    ('namespace gate narrowed to the typed names',
     replace(PAYLOAD, 'name.hasPrefix(lifecyclePrefix)', 'typedNames.contains(name)'),
     'requiresTypedPayload no longer closes'),
    ('version_changed case dropped from the typed inventory',
     replace(TYPED, 'case versionChanged = "lifecycle.version_changed"\n', ''),
     'LifecycleEventName lists'),
    ('typed name split across literals in the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle" + "." + "superseded", detail: "x")'),
     '`lifecycle.superseded` is a typed name'),
    ('typed name split across raw literals in the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: #"lifecycle"# + "." + #"superseded"#, detail: "x")'),
     '`lifecycle.superseded` is a typed name'),
    ('typed name split with an escaped piece in the legacy envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle" + "\\u{2E}superseded", detail: "x")'),
     '`lifecycle.superseded` is a typed name'),
    ('closed lifecycle prefix split across literals, suffix from a variable',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .lifecycle, event: "lifecycle" + "." + suffix, detail: "x")'),
     '`lifecycle.\\(…)` is in the closed lifecycle namespace'),
]

accepted = [
    ('literal inside a line comment', append(PRODUCT, '// emits "auth.in_comment" one day')),
    ('literal inside a nested block comment',
     append(PRODUCT, '/* outer /* "auth.in_block" */ still "auth.in_block" */')),
    ('planned entry with no emitter', add_catalogue_row('| `pac.future` *(planned)* | Reserved. |')),
    ('planned marker in the description', add_catalogue_row('| `pac.future` | Reserved. *(planned)* |')),
    ('literal in a comment inside an interpolation',
     append(PRODUCT, 'let probe = "count=\\( /* "auth.in_comment" */ count)"')),
    ('string inside a regex literal', append(PRODUCT, 'let r = #/"auth.brand_new"/#')),
    ('a declaration named event',
     append(PRODUCT, 'let event: String = "proxy.starting"\nlet host = "somewhere.example.test"')),
    ('unicode identifier', append(PRODUCT, 'let café = 1')),
    ('commented-out location report', append(LOCATION, '// report("brand_new", detail)')),
    ('newly emitted and catalogued', both(
        append(PRODUCT, 'let probe = RuntimeEvent(kind: .auth, event: "auth.brand_new")'),
        add_catalogue_row('| `auth.brand_new` | Documented. |'))),
    ('message text in an event family', append(PRODUCT, 'let probe = "pac.refreshed \\(count) times"')),
    ('typed name in a comment', append(PRODUCT, '// lifecycle.superseded is emitted through its typed value')),
    ('typed name in a comment of a producer', append(UPDATES, '// lifecycle.version_changed is emitted through its typed value')),
    ('human text split across literals', append(PRODUCT, 'let note = "Proxy started. " + "Retry in 5s."')),
    ('lifecycle kind rawValue', append(PRODUCT, 'enum Probe: String { case lifecycle = "lifecycle" }')),
    ('lifecycle words split across literals as human text', append(PRODUCT, 'let note = "lifecycle " + "is idle"')),
    ('legacy recovery step name keeps its envelope',
     append(PRODUCT, 'let probe = RuntimeEvent(kind: .health, event: "recovery.exhausted", detail: "x")')),
]


def run(root):
    """The check's own `main`, in this process, so a fixture rescans only the file it mutates. The last run, on the
    repository, is the command line CI uses."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = catalogue_check.main(root)
    return subprocess.CompletedProcess([], code, out.getvalue(), err.getvalue())


with tempfile.TemporaryDirectory(prefix='conduit-events-') as directory:
    base = Path(directory)
    shutil.copytree(repository / 'Sources', base / 'Sources')
    (base / 'docs').mkdir()
    shutil.copy(repository / EVENTS, base / EVENTS)
    result = run(base)
    assert result.returncode == 0, ('copy of the repository failed', result.stderr)
    originals = {path: (base / path).read_text() for path in MUTATED}
    cases = rejected + [(label, mutate, None) for label, mutate in accepted]
    for label, mutate, expected in cases:
        mutate(base)
        result = run(base)
        for path, text in originals.items():
            (base / path).write_text(text)
        if expected is None:
            assert result.returncode == 0, (label, 'was rejected', result.stderr)
        else:
            assert result.returncode != 0, (label, 'was accepted', result.stdout)
            assert expected in result.stderr, (label, 'failed for another reason', result.stderr)
            # The failure that names the mutation also says how to fix it, why the rule exists and where that is recorded.
            failure = next(block for block in result.stderr.split('FAIL ') if expected in block)
            for line in ('\n  fix: ', '\n  why: ', '\n  see: '):
                assert line in failure, (label, 'failure does not explain itself', line, failure)
            assert 'retire it then' in result.stderr, (label, 'no closing paragraph on changing the rule', result.stderr)

result = subprocess.run([sys.executable, str(script)], capture_output=True, text=True)
assert result.returncode == 0, ('repository', result.stderr)
print(f'PASS: event catalogue check accepts the repository and {len(accepted)} benign changes, '
      f'rejects {len(rejected)} mutations')
