import argparse
import io
import os
import sys
from dataclasses import replace

from benchmark import cpuset, offloads, orchestrator, report, seeding
from benchmark.protocols import PROTOCOLS
from benchmark.test_loader import SUITES


class _TeeStream(io.TextIOBase):
    def __init__(self, primary: io.TextIOBase, secondary: io.TextIOBase) -> None:
        self._primary = primary
        self._secondary = secondary

    def write(self, s: str) -> int:
        self._primary.write(s)
        self._secondary.write(s)
        return len(s)

    def flush(self) -> None:
        self._primary.flush()
        self._secondary.flush()


# MEDIA_DUMP=all saves every test case's video.h264 and audio.ogg, as the
# suites with `dump: true` do, so a round can keep the received media of any
# suite (an AU-integrity check needs it). Unset keeps each suite's own choice.
MEDIA_DUMP_ALL = "all"


def media_dump_override(environ=os.environ) -> bool:
    value = environ.get("MEDIA_DUMP", "")
    if value not in ("", MEDIA_DUMP_ALL):
        raise ValueError(f"MEDIA_DUMP must be '{MEDIA_DUMP_ALL}' or unset, not {value!r}")
    return value == MEDIA_DUMP_ALL


def _suite_label(suite_id: int, cases: list) -> str:
    if len(cases) == 1:
        return f"{suite_id} ({cases[0].name})"
    return f"{suite_id} ({cases[0].name.rsplit(':', 1)[0].strip()}, {len(cases)} tests)"


def main() -> None:
    suite_list = ", ".join(_suite_label(sid, cases) for sid, cases in SUITES.items())

    parser = argparse.ArgumentParser(description="moq-benchmark test runner")
    parser.add_argument(
        "--test", type=str, default=None,
        help=f"test suite ID to run, or omit to run all in order: {suite_list}",
    )
    parser.add_argument(
        "--protocols", type=str, default=None,
        help="comma-separated protocol keys to run (default: all)",
    )
    parser.add_argument(
        "--duration", type=int, default=None,
        help="override duration in seconds for every phase",
    )
    parser.add_argument(
        "--seed", type=int, default=None,
        help="seed for netem's randomness (loss, jitter); default: the suite's, else random."
             " The report records it, so a run can be repeated with it",
    )
    args = parser.parse_args()
    if args.seed is not None and not 0 <= args.seed < seeding.SEED_LIMIT:
        print(f"--seed must be between 0 and {seeding.SEED_LIMIT - 1}", file=sys.stderr)
        sys.exit(1)
    drawn_seed = seeding.draw()

    if args.test is not None:
        try:
            suite_id = int(args.test)
        except ValueError:
            print(f"Invalid test ID: {args.test}", file=sys.stderr)
            print(f"Available: {suite_list}", file=sys.stderr)
            sys.exit(1)
        selected_suites = [(suite_id, SUITES.get(suite_id))]
        if selected_suites[0][1] is None:
            print(f"Unknown test ID: {args.test}", file=sys.stderr)
            print(f"Available: {suite_list}", file=sys.stderr)
            sys.exit(1)
    else:
        selected_suites = list(SUITES.items())

    protocol_keys = None
    if args.protocols:
        protocol_keys = [k.strip() for k in args.protocols.split(",")]
        for k in protocol_keys:
            if k not in PROTOCOLS:
                print(f"Unknown protocol: {k}", file=sys.stderr)
                print(f"Available: {list(PROTOCOLS.keys())}", file=sys.stderr)
                sys.exit(1)

    try:
        pinning_warnings = cpuset.check(orchestrator.PROJECT_ROOT)
    except cpuset.InvalidCpuset as error:
        print(f"cpu pinning: {error}", file=sys.stderr)
        sys.exit(1)
    for warning in pinning_warnings:
        print(f"cpu pinning warning: {warning}", file=sys.stderr)
    print(f"CPU pinning: {cpuset.describe()}")
    try:
        offloads_mode = offloads.requested_mode()
    except offloads.OffloadsError as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    print(f"Network offloads: {offloads_mode}"
          f"{' (turned off on every interface of each lane, see its offloads.json)' if offloads_mode == offloads.MODE_OFF else ''}")

    try:
        dump_all = media_dump_override()
    except ValueError as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
    if dump_all:
        print("Media dump: every test case (MEDIA_DUMP=all)")

    total_suites = len(selected_suites)
    for suite_idx, (_, test_cases) in enumerate(selected_suites, start=1):
        if total_suites > 1:
            first = test_cases[0]
            print(f"\n{'#' * 60}")
            print(f"  Suite {suite_idx}/{total_suites}: {first.name.rsplit(':', 1)[0].strip()}")
            print(f"{'#' * 60}")

        for test_case in test_cases:
            if protocol_keys is not None:
                test_case = replace(test_case, protocols=protocol_keys)

            if dump_all:
                test_case = replace(test_case, dump=True)

            seed, seed_source = seeding.resolve(args.seed, test_case.seed, drawn_seed)
            test_case = replace(test_case, seed=seed, seed_source=seed_source)

            if args.duration is not None:
                test_case = replace(test_case, phases=[
                    replace(p, duration_seconds=args.duration) for p in test_case.phases
                ])

            print(f"\nTest {test_case.id}: {test_case.name}")
            print(f"Protocols: {', '.join(test_case.protocols)}")
            print(f"Phases: {len(test_case.phases)} ({test_case.total_duration}s total)")

            run_dir = orchestrator.make_run_dir(test_case)
            log_path = run_dir / "run.log"

            with open(log_path, "w") as log_file:
                orig_stdout, orig_stderr = sys.stdout, sys.stderr
                sys.stdout = _TeeStream(orig_stdout, log_file)
                sys.stderr = _TeeStream(orig_stderr, log_file)
                try:
                    print(f"Seed: {seeding.describe(test_case.seed, test_case.seed_source)}")
                    results, _, phase_windows_by_protocol = orchestrator.run_test(test_case, run_dir)
                    md_path, json_path = report.generate(
                        test_case, results, run_dir, phase_windows_by_protocol
                    )
                    print(f"\nResults saved:")
                    print(f"  Markdown: {md_path}")
                    print(f"  JSON:     {json_path}")
                    print(f"  Log:      {log_path}")
                    print(f"\n{report.to_markdown(test_case, results)}")
                finally:
                    sys.stdout = orig_stdout
                    sys.stderr = orig_stderr


if __name__ == "__main__":
    main()