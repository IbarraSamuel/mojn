"""CPython extension entrypoint for `mojson._mojson`."""

from std.os import abort
from std.python import PythonObject
from std.python.bindings import PythonModuleBuilder
from interop.core import _export_qualified_type, _register_bindings


@export
def PyInit__mojson() abi("C") -> PythonObject:
    """Initialize the CPython extension module `_mojson`."""
    try:
        var mb = PythonModuleBuilder("_mojson")
        _register_bindings(mb)
        var mod = mb.finalize()
        _export_qualified_type(mod, "_mojson.NativeDocument", "NativeDocument")
        return mod
    except e:
        abort(String("failed to create _mojson module: ", e))
