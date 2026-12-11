"""One seed per execution, so a run can be repeated exactly.

The execution's seed comes from `--seed`, else from the suite's `seed:`, else
it is drawn at random; whichever it is, the report records it. Each phase seeds
netem's random sequence (loss, jitter) with a seed derived from it, the test
and the phase's position, so phases do not repeat one another's pattern and
every lane of the run gets the same one.
"""
import hashlib
import secrets

SEED_LIMIT = 2**31
CLI = "--seed"
SUITE = "suite"
RANDOM = "random"


def draw() -> int:
    return secrets.randbelow(SEED_LIMIT)


def resolve(cli_seed: int | None, suite_seed: int | None, drawn_seed: int) -> tuple[int, str]:
    """The seed a test runs with and where it came from."""
    if cli_seed is not None:
        return cli_seed, CLI
    if suite_seed is not None:
        return suite_seed, SUITE
    return drawn_seed, RANDOM


def phase_seed(run_seed: int, test_id: str, phase_index: int) -> int:
    digest = hashlib.sha256(f"{run_seed}:{test_id}:{phase_index}".encode()).digest()
    return int.from_bytes(digest[:8], "big") % SEED_LIMIT


def describe(seed: int, source: str) -> str:
    origin = {CLI: "set with --seed", SUITE: "set by the suite", RANDOM: "drawn at random"}[source]
    return f"{seed} ({origin}; repeat this run with --seed {seed})"
