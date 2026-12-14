# SPDX-License-Identifier: 0BSD
"""Exit codes and the one error type the CLI reports.

Every failure the user can act on is a Metal360Error carrying one sentence that
says what is wrong and what to do. Anything else reaching the top level is a bug
(exit 1)."""

from enum import IntEnum


class Exit(IntEnum):
    OK = 0
    INTERNAL = 1
    USAGE = 2
    PREREQUISITES = 3
    INPUT_REFUSED = 4
    DEPENDENCY = 5
    CODEGEN = 6
    BUILD = 7
    INSTALL = 8
    ANALYSIS = 9  # a per-game input an optimisation needs could not be derived
    INTERRUPTED = 130


class Metal360Error(Exception):
    """A failure with a user-facing one-sentence message and an exit code."""

    def __init__(self, message: str, code: Exit):
        super().__init__(message)
        self.message = message
        self.code = code
