/** Serialize helper lifecycles while bounding each caller's time in the queue. */
export function createHelperQueue(launch) {
  const pending = new Set();
  let active = false;
  function drain() {
    if (active || pending.size === 0) return;
    const entry = pending.values().next().value;
    pending.delete(entry);
    clearTimeout(entry.timer);
    active = true;
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      active = false;
      queueMicrotask(drain);
    };
    try {
      Promise.resolve(launch(...entry.parameters, { onIdle: release })).then(entry.complete, entry.fail);
    } catch (error) {
      release();
      entry.fail(error);
    }
  }
  return (cli, args, env, timeoutMs, binDir) => {
    const entry = { parameters: [cli, args, env, timeoutMs, binDir] };
    const result = new Promise((resolve, reject) => { entry.complete = resolve; entry.fail = reject; });
    entry.timer = setTimeout(() => {
      pending.delete(entry);
      entry.fail(new Error("Helper queue timed out; this command was not started. An earlier operation may still be running. Resolve any permission dialog or inspect scripts/doctor.sh before another write."));
    }, timeoutMs);
    pending.add(entry);
    drain();
    return result;
  };
}
