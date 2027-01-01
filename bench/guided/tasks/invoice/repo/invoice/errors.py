class InvoiceError(Exception):
    """Any invalid invoice input. Messages start with the field's path,
    e.g. ``lines[2].quantity: must be an int >= 1``."""


class MoneyError(InvoiceError):
    """An amount or currency that cannot be represented."""


def field_error(path, msg):
    return InvoiceError("%s: %s" % (path, msg))
