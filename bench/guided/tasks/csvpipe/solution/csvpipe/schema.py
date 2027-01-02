"""Schemas.

    {"columns": [
        {"name": "id", "type": "int", "required": true, "min": 1},
        {"name": "price", "type": "decimal", "places": 2},
        {"name": "status", "type": "enum", "values": ["new", "done"]}
    ]}

Every option a column sets must be one its type defines in TYPE_OPTIONS,
with a value of the right kind; anything else is a SchemaError.
"""
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
from typing import List

from .errors import SchemaError

COMMON = {"name", "type", "required"}

TYPE_OPTIONS = {
    "string": {"max_len", "pattern"},
    "int": {"min", "max"},
    "float": {"min", "max", "places"},
    "decimal": {"min", "max", "places"},
    "percent": {"min", "max", "places"},
    "bool": {"true", "false"},
    "date": {"format", "min", "max"},
    "datetime": {"min", "max"},
    "enum": {"values", "case_sensitive"},
    "email": set(),
    "list": {"sep", "max_items"},
    "time": {"min", "max"},
    "uuid": set(),
    "url": {"hosts"},
    "phone": {"international"},
    "year": {"min", "max"},
}


def _number(v):
    return not isinstance(v, bool) and isinstance(v, (int, float, str))


def _check_option(ctype, key, value, where):
    """The kind of value each option takes."""
    ok = True
    if key in ("min", "max"):
        if ctype in ("date", "datetime", "time"):
            ok = isinstance(value, str)
        else:
            ok = _number(value)
            if ok and ctype == "year":
                ok = isinstance(value, int)
            if ok and isinstance(value, str):
                try:
                    Decimal(value)
                except InvalidOperation:
                    ok = False
    elif key in ("places", "max_len", "max_items"):
        ok = isinstance(value, int) and not isinstance(value, bool) and value >= 0
    elif key in ("pattern", "format", "sep"):
        ok = isinstance(value, str) and value != ""
    elif key in ("true", "false", "values", "hosts"):
        ok = isinstance(value, list) and value and all(isinstance(x, str) for x in value)
    elif key in ("case_sensitive", "international"):
        ok = isinstance(value, bool)
    if not ok:
        raise SchemaError("%s: bad value for %r: %r" % (where, key, value))


@dataclass
class Column:
    name: str
    type: str
    required: bool = False
    options: dict = field(default_factory=dict)


@dataclass
class Schema:
    columns: List[Column]

    def names(self):
        return [c.name for c in self.columns]

    def column(self, name):
        for c in self.columns:
            if c.name == name:
                return c
        raise KeyError(name)


def load_schema(doc):
    if not isinstance(doc, dict) or not isinstance(doc.get("columns"), list) or not doc["columns"]:
        raise SchemaError("a schema is {\"columns\": [...]} with at least one column")
    cols, seen = [], set()
    for i, c in enumerate(doc["columns"]):
        where = "columns[%d]" % i
        if not isinstance(c, dict):
            raise SchemaError("%s: not an object" % where)
        name, ctype = c.get("name"), c.get("type")
        if not isinstance(name, str) or not name:
            raise SchemaError("%s: needs a name" % where)
        if name in seen:
            raise SchemaError("%s: duplicate column %r" % (where, name))
        seen.add(name)
        if ctype not in TYPE_OPTIONS:
            raise SchemaError("%s: unknown type %r" % (where, ctype))
        required = c.get("required", False)
        if not isinstance(required, bool):
            raise SchemaError("%s: required is true or false" % where)
        opts = {}
        for k, v in c.items():
            if k in COMMON:
                continue
            if k not in TYPE_OPTIONS[ctype]:
                raise SchemaError("%s: type %s has no option %r" % (where, ctype, k))
            _check_option(ctype, k, v, where)
            opts[k] = v
        if "min" in opts and "max" in opts and ctype not in ("date", "datetime", "time"):
            if Decimal(str(opts["min"])) > Decimal(str(opts["max"])):
                raise SchemaError("%s: min is above max" % where)
        cols.append(Column(name, ctype, required, opts))
    return Schema(cols)
