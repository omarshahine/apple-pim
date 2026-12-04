/** Serialize helper lifecycles while bounding each caller's time in the queue. */
export function createHelperQueue(launch) {
  let chain = Promise.resolve();
  return (cli, args, env, timeoutMs, binDir) => {
    let complete, fail, expired = false;
    const result = new Promise((resolve, reject) => { complete = resolve; fail = reject; });
    const queuedTimeout = setTimeout(() => {
      expired = true;
      fail(new Error("Helper queue timed out; this command was not started. An earlier operation may still be running. Resolve any permission dialog or inspect scripts/doctor.sh before another write."));
    }, timeoutMs);
    const invoke = async () => {
      clearTimeout(queuedTimeout);
      if (expired) return; // Never execute a request after its caller has timed out.
      let release;
      const idle = new Promise((resolve) => { release = resolve; });
      try {
        Promise.resolve(launch(cli, args, env, timeoutMs, binDir, { onIdle: release })).then(complete, fail);
      } catch (error) {
        release();
        fail(error);
      }
      await idle;
    };
    chain = chain.then(invoke, invoke);
    return result;
  };
}
