"""CPython extension entrypoint for `mojn._mojn`."""

from std.os import abort
from std.python import PythonObject
from std.python.bindings import PythonModuleBuilder
from interop.core import _export_qualified_type, _register_bindings


@export
def PyInit__mojn() abi("C") -> PythonObject:
    """Initialize the CPython extension module `_mojn`."""
    try:
        var mb = PythonModuleBuilder("_mojn")
        _register_bindings(mb)
        var mod = mb.finalize()
        _export_qualified_type(mod, "_mojn.NativeDocument", "NativeDocument")
        return mod
    except e:
        abort(String("failed to create _mojn module: ", e))
