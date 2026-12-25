"""The six configurations: name -> (plugin server or None for a native plugin, engine, plugin)."""
import os
HERE = os.path.dirname(os.path.abspath(__file__)); WORK = HERE + '/.work'
SERVER, MAIN = WORK + '/server/release/swift-plugin-server', WORK + '/server-main/release/swift-plugin-server'
CONFIGS = {
    'native-unmodified': (None, None, WORK + '/unmodified/native/release/{}Macros'),
    'wasmkit-main-unmodified': (MAIN, 'interpreter', WORK + '/unmodified/wasm/release/{}Macros.wasm'),
    'native': (None, None, WORK + '/optimized/native/release/{}Macros'),
    'jsc': (SERVER, 'jsc', WORK + '/optimized/wasm-opt/{}Macros.wasm'),
    'wasmkit': (SERVER, 'interpreter', WORK + '/optimized/wasm-opt/{}Macros.wasm'),
    'wasmkit-aot': (SERVER, 'aot', WORK + '/optimized/wasm-opt/{}Macros.wasm'),
}


def environment(engine):
    """Expects $SERVER_LIBS (the Swift runtime the server was built with) and, for jsc, $WASM_MACRO_JSC."""
    e = {'WASM_MACRO_ENGINE': engine, 'WASM_MACRO_AOT_LIBRARY': WORK + '/aot.so', 'WASM_MACRO_JSC': os.environ.get('WASM_MACRO_JSC', '')}
    if os.environ.get('SERVER_LIBS'):
        e['LD_LIBRARY_PATH'] = os.environ['SERVER_LIBS']
    return e
