// Safari lists every uncaught error thrown from an extension's file under the extension's errors, even
// if the page cancels the error event. Aborting a page script is such a throw. Accessors that abort are
// proxies whose `apply` lookup returns this native function, so the throw belongs to the page's script.
const abortNatively = (() => {
    const { AbortSignal, ReferenceError } = self;
    const throwIfAborted = AbortSignal?.prototype.throwIfAborted;
    const bind = Function.prototype.call.bind(Function.prototype.bind);
    const abort = AbortSignal?.abort?.bind(AbortSignal);
    return message => {
        const error = new ReferenceError(message);
        if ( !throwIfAborted || !abort ) { return () => { throw error; }; }
        return bind(throwIfAborted, abort(error));
    };
})();
