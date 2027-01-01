class SchemaError(Exception):
    """An invalid schema: unknown type, unknown or bad option, duplicate column."""


class CellError(Exception):
    """One bad cell. ``line`` is the line number in the CSV text (the header
    is line 1), ``column`` the column name."""

    def __init__(self, line, column, message):
        super().__init__("line %d, column %r: %s" % (line, column, message))
        self.line = line
        self.column = column
        self.message = message


class Invalid(ValueError):
    """Raised by a parser or checker in types.py; the pipeline turns it into
    a CellError with the line and column."""
