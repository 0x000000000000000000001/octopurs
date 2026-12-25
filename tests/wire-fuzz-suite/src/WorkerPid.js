export const getPid = () => (typeof process !== "undefined" && process.pid) ? process.pid : 0;
