<!--
SPDX-License-Identifier: GPL-3.0-or-later
SPDX-FileCopyrightText: 2026 Martin J. Gallagher
-->

# Contributing

Thank you for helping. Bug reports and ideas are welcome as
[issues](https://github.com/MartinGallagher-code/testing-orchestrator/issues).

## The contributor licence agreement

testing-orchestrator is GPL-3.0-or-later, and may also be offered under
commercial licences. So that a contribution can be offered both ways,
every pull request needs its author's agreement to the
[contributor licence agreement](https://github.com/MartinGallagher-code/testing-orchestrator/blob/main/CLA.md).
You keep the copyright in your work. Agree by leaving this line in the
pull request's description (the template has it):

> I have read CLA.md and agree to it for this contribution and my later ones.

Once is enough: it covers your later pull requests too. A pull request
without it is not merged. If you contribute for an employer, check first
that they allow it.

## Making a change

`CLAUDE.md` sets out the checks, and CI runs them all:

- Every pull request raises the version in `pyproject.toml`,
  `testing_orchestrator/__init__.py` and `testing_orchestrator/tx.py`, and
  opens `CHANGELOG.md` with that version's own dated section;
  `bash tests/check_version.sh origin/main` checks it.
  [PUBLISHING.md](https://github.com/MartinGallagher-code/testing-orchestrator/blob/main/PUBLISHING.md)
  says which kind of bump a change is.
- Standard library only, and Python 3.6 is the floor, on the orchestrator
  and on every host.
- A change in behaviour comes with the tests that cover it
  (`./tests/run_tests.sh -j 4`).
- The exit codes, the `tag~host~path` file names and the `tx export`
  format are an interface: changing one is a major version.
