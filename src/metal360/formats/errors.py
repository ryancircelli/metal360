# SPDX-License-Identifier: 0BSD
"""One error type for malformed container data; callers turn it into a refusal."""


class FormatError(Exception):
    """The bytes are not a valid instance of the format (one sentence, no path)."""
