import JavaScriptCore

/// The smaller terminal fixtures list their windows as ordinary JS arrays.
/// Supply the Apple Event collection queries used to resolve a tab by window ID.
let terminalFixtureAddresses = """
(() => {
  const makeApp = Application;
  if (makeApp.usesFixtureAddresses) return;
  Application = function (...args) {
    const app = makeApp(...args);
    const windows = app.windows;
    if (typeof windows.id === 'function' || args[0] !== 'com.apple.Terminal') return app;
    function openRows(read) {
      try { return read(); }
      catch (e) {
        if (Number(e.errorNumber) === -1728 || String(e).includes('closed')) return [];
        throw e;
      }
    }
    const members = () => windows().map(w => openRows(() => w.tabs()).filter(t => openRows(() => [t.tty()]).length));
    windows.id = () => windows().map((_,i) => i+1);
    windows.tabs = {tty: () => members().map(tabs => tabs.map(t => t.tty()))};
    windows.byId = id => ({tabs:{whose: query => () => members()[id-1].filter(t => t.tty()===query.tty)}});
    return app;
  };
  Application.usesFixtureAddresses = true;
})();
"""

extension JSContext {
    @discardableResult
    func evaluateTerminalFixture(_ script: String) -> JSValue? {
        evaluateScript(terminalFixtureAddresses + "\n" + script)
    }
}
