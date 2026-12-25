const sleepArr = new Int32Array(new SharedArrayBuffer(4));

export const getPid = () => (typeof process !== "undefined" && process.pid) ? process.pid : 0;

export const sleepMs = (ms) => () => {
  if (ms > 0) {
    Atomics.wait(sleepArr, 0, 0, ms);
  }
};

export const sleepUs = (us) => () => {
  if (us > 0) {
    const ms = Math.max(1, Math.floor(us / 1000));
    Atomics.wait(sleepArr, 0, 0, ms);
  }
};
